import CryptoKit
import Foundation
import Security

struct ProxmoxVM: Identifiable, Hashable, Decodable {
    let vmid: Int
    let name: String?
    let node: String
    let status: String
    let type: String
    let template: Int?
    let maxmem: Int64?
    let maxcpu: Double?
    let uptime: Int?
    // Live usage, refreshed by Proxmox (pvestatd) roughly every 10 seconds.
    let cpu: Double?        // fraction of maxcpu, 0…1
    let mem: Int64?
    let maxdisk: Int64?
    let netin: Int64?       // cumulative bytes
    let netout: Int64?
    let diskread: Int64?
    let diskwrite: Int64?

    var id: String { "\(node)/\(vmid)" }
    var displayName: String { name ?? "VM \(vmid)" }
    var isRunning: Bool { status == "running" }
    var isTemplate: Bool { (template ?? 0) == 1 }
    var isContainer: Bool { type == "lxc" }
}

struct ProxmoxRealm: Identifiable, Hashable, Decodable {
    let realm: String
    let comment: String?
    var id: String { realm }
}

enum ProxmoxError: LocalizedError {
    case untrustedCertificate(host: String, fingerprint: String)
    case needsTOTP
    case http(Int, String)
    case badResponse
    case noSpice
    case invalidHost(String)
    /// Cloudflare Access answered instead of Proxmox; `tokenSent`: a service token was sent and refused.
    case cloudflareAccess(host: String, tokenSent: Bool)
    /// Some other login page or proxy answered with HTML or a redirect.
    case webPage(host: String, status: Int)
    /// The ticket expired and logging in again needs the user (2FA code, or no password at hand).
    case sessionExpired

    var errorDescription: String? {
        switch self {
        case .untrustedCertificate(let host, _):
            return String(format: NSLocalizedString("The certificate of %@ is not trusted.", comment: ""), host)
        case .needsTOTP:
            return NSLocalizedString("A two-factor authentication code is required.", comment: "")
        case .http(401, _):
            return NSLocalizedString("Authentication failed: check user name, realm and password.", comment: "")
        case .http(let code, let message):
            return message.isEmpty ? String(format: NSLocalizedString("Server error (HTTP %d).", comment: ""), code) : message
        case .badResponse:
            return NSLocalizedString("Unexpected response from the server.", comment: "")
        case .invalidHost(let host):
            return String(format: NSLocalizedString("“%@” is not a valid host name or IP address.", comment: ""), host)
        case .cloudflareAccess(let host, true):
            return String(format: NSLocalizedString("Cloudflare Access refused the service token for %@. Check the Client ID and Secret, and that the Access application has a Service Auth policy that includes this token.", comment: ""), host)
        case .cloudflareAccess(let host, false):
            return String(format: NSLocalizedString("%@ is protected by Cloudflare Access, which Chili can't log in to with a browser page. Create a service token in Cloudflare Zero Trust, allow it with a Service Auth policy, and enter it in the server settings, under Cloudflare Access.", comment: ""), host)
        case .webPage(let host, let status):
            return String(format: NSLocalizedString("%@ answered with a web page instead of the Proxmox API (HTTP %d). Is there a login page or a proxy in front of it?", comment: ""), host, status)
        case .sessionExpired:
            return NSLocalizedString("The session has expired: log in again.", comment: "")
        case .noSpice:
            return NSLocalizedString("This VM has no SPICE display. In Proxmox, set Hardware → Display to “SPICE (qxl)” and restart the VM.", comment: "")
        }
    }
}

/// Minimal Proxmox VE API client: just what's needed to pick a VM and get its SPICE ticket.
final class ProxmoxClient: NSObject, URLSessionTaskDelegate {
    enum Auth {
        case ticket(ticket: String, csrf: String)
        case token(id: String, secret: String)
    }

    let host: String
    let port: Int
    private(set) var auth: Auth?
    /// When the current ticket was issued (nil with an API token).
    private(set) var ticketIssued: Date?
    /// Extra headers sent with every request, e.g. a Cloudflare Access service token
    /// (CF-Access-Client-Id / CF-Access-Client-Secret).
    var extraHeaders: [String: String] = [:]
    private var session: URLSession!

    init(host: String, port: Int) {
        self.host = Self.normalizedHost(host)
        self.port = port
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func baseURL() throws -> URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.port = port
        guard !host.isEmpty, let url = c.url else { throw ProxmoxError.invalidHost(host) }
        return url
    }

    /// Accepts what people paste from the browser: "https://pve:8006/#v1:0:…" → "pve".
    /// IPv6 literals keep their brackets, as URLComponents expects.
    static func normalizedHost(_ input: String) -> String {
        var h = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        if let i = h.firstIndex(where: { "/?#".contains($0) }) { h = String(h[..<i]) }
        if h.hasPrefix("[") {
            if let close = h.firstIndex(of: "]") { h = String(h[...close]) }
        } else if h.filter({ $0 == ":" }).count == 1, let colon = h.firstIndex(of: ":") {
            h = String(h[..<colon])
        } else if h.contains(":") {
            h = "[\(h)]"     // bare IPv6 address
        }
        return h
    }

    /// The port in a pasted URL ("https://pve:8443"), if any.
    static func port(in input: String) -> Int? {
        var h = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        if let i = h.firstIndex(where: { "/?#".contains($0) }) { h = String(h[..<i]) }
        if h.hasPrefix("["), let close = h.firstIndex(of: "]") {
            let rest = h[h.index(after: close)...]
            return rest.hasPrefix(":") ? Int(rest.dropFirst()) : nil
        }
        let parts = h.split(separator: ":")
        return parts.count == 2 ? Int(parts[1]) : nil
    }

    // MARK: Authentication

    func realms() async throws -> [ProxmoxRealm] {
        try await request("GET", "/api2/json/access/domains", authenticated: false)
    }

    /// Logs in with a password. Throws `.needsTOTP` when the account has 2FA;
    /// call again with `otp` set to complete the login.
    func login(username: String, password: String, otp: String? = nil) async throws {
        struct Ticket: Decodable {
            let ticket: String
            let CSRFPreventionToken: String?
            let NeedTFA: Int?
        }
        let first: Ticket = try await request("POST", "/api2/json/access/ticket",
                                              form: ["username": username, "password": password, "new-format": "1"],
                                              authenticated: false)
        guard first.NeedTFA == 1 else {
            guard let csrf = first.CSRFPreventionToken else { throw ProxmoxError.badResponse }
            auth = .ticket(ticket: first.ticket, csrf: csrf)
            ticketIssued = Date()
            return
        }
        guard let otp, !otp.isEmpty else { throw ProxmoxError.needsTOTP }
        let code = otp.trimmingCharacters(in: .whitespaces)
        // Recovery keys contain dashes; TOTP codes are digits only.
        let answer = code.contains("-") ? "recovery:\(code)" : "totp:\(code)"
        let second: Ticket = try await request("POST", "/api2/json/access/ticket",
                                               form: ["username": username, "tfa-challenge": first.ticket,
                                                      "password": answer, "new-format": "1"],
                                               authenticated: false)
        guard let csrf = second.CSRFPreventionToken else { throw ProxmoxError.badResponse }
        auth = .ticket(ticket: second.ticket, csrf: csrf)
        ticketIssued = Date()
    }

    /// Uses an API token ("user@realm!tokenname" + secret) instead of a password.
    func useToken(id: String, secret: String) async throws {
        auth = .token(id: id, secret: secret)
        ticketIssued = nil
        struct Version: Decodable { let version: String }
        let _: Version = try await request("GET", "/api2/json/version")
    }

    // MARK: VMs

    func virtualMachines() async throws -> [ProxmoxVM] {
        let all: [ProxmoxVM] = try await request("GET", "/api2/json/cluster/resources?type=vm")
        return all.filter { ($0.type == "qemu" || $0.type == "lxc") && !$0.isTemplate }.sorted { $0.vmid < $1.vmid }
    }

    func nodes() async throws -> [String] {
        struct Node: Decodable { let node: String; let status: String? }
        let list: [Node] = try await request("GET", "/api2/json/nodes")
        return list.filter { $0.status != "offline" }.map(\.node).sorted()
    }

    func start(_ vm: ProxmoxVM) async throws {
        let _: String = try await request("POST", "/api2/json/nodes/\(vm.node)/\(vm.type)/\(vm.vmid)/status/start", form: [:])
    }

    // MARK: Inventory for the VM wizard

    struct Storage: Decodable, Hashable, Identifiable {
        let storage: String
        let type: String?
        let content: String?
        let avail: Int64?
        let total: Int64?
        var used: Int64? = nil
        let active: Int?
        var id: String { storage }
        /// Whether the storage holds `content` (iso, vztmpl, images…).
        func accepts(_ content: String) -> Bool { (self.content ?? "").split(separator: ",").contains { $0 == content } }
    }

    struct StorageItem: Decodable, Hashable, Identifiable {
        let volid: String
        let size: Int64?
        var ctime: Int64? = nil
        var id: String { volid }
        var fileName: String { volid.split(separator: "/").last.map(String.init) ?? volid }
        /// The storage part of the volid ("local" in "local:iso/x.iso").
        var storageName: String { String(volid.split(separator: ":").first ?? "") }
    }

    struct NetworkInterface: Decodable, Hashable, Identifiable {
        let iface: String
        let type: String?
        let active: Int?
        let comments: String?
        var id: String { iface }
    }

    struct NodeStatus: Decodable {
        struct CPUInfo: Decodable { let cpus: Int?; let model: String?; let flags: String? }
        struct Memory: Decodable { let total: Int64?; let free: Int64? }
        let cpuinfo: CPUInfo?
        let memory: Memory?
    }

    func nextVMID() async throws -> Int {
        // Returned as a string ("102") by most versions, as a number by some.
        let data = try await raw("GET", "/api2/json/cluster/nextid")
        if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let s = obj["data"] as? String, let n = Int(s) { return n }
            if let n = obj["data"] as? Int { return n }
        }
        throw ProxmoxError.badResponse
    }

    /// Storages of a node that accept `content` (images, iso, rootdir, vztmpl).
    func storages(node: String, content: String) async throws -> [Storage] {
        let list: [Storage] = try await request("GET", "/api2/json/nodes/\(node)/storage?content=\(content)&enabled=1")
        return list.filter { ($0.active ?? 1) == 1 }.sorted { $0.storage < $1.storage }
    }

    func isoImages(node: String, storage: String) async throws -> [StorageItem] {
        let list: [StorageItem] = try await request("GET", "/api2/json/nodes/\(node)/storage/\(storage)/content?content=iso")
        return list.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    func bridges(node: String) async throws -> [NetworkInterface] {
        let list: [NetworkInterface] = try await request("GET", "/api2/json/nodes/\(node)/network?type=any_bridge")
        return list.sorted { $0.iface < $1.iface }
    }

    func nodeStatus(node: String) async throws -> NodeStatus {
        try await request("GET", "/api2/json/nodes/\(node)/status")
    }

    // MARK: Creating and managing VMs

    /// A VM's configuration as strings (for display and checks).
    func vmConfig(_ vm: ProxmoxVM) async throws -> [String: String] {
        let data = try await raw("GET", "/api2/json/nodes/\(vm.node)/\(vm.type)/\(vm.vmid)/config")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let config = obj["data"] as? [String: Any] else { throw ProxmoxError.badResponse }
        return config.mapValues { "\($0)" }
    }

    /// Creates a QEMU VM; returns the task id (UPID).
    func createVM(node: String, parameters: [String: String]) async throws -> String {
        try await request("POST", "/api2/json/nodes/\(node)/qemu", form: parameters)
    }

    enum PowerAction: String { case start, shutdown, reboot, stop, reset, suspend, resume }

    @discardableResult
    func power(_ vm: ProxmoxVM, _ action: PowerAction) async throws -> String {
        try await request("POST", "/api2/json/nodes/\(vm.node)/\(vm.type)/\(vm.vmid)/status/\(action.rawValue)", form: [:])
    }

    /// Deletes a stopped VM or container together with its disks.
    @discardableResult
    func delete(_ vm: ProxmoxVM) async throws -> String {
        try await request("DELETE", "/api2/json/nodes/\(vm.node)/\(vm.type)/\(vm.vmid)?purge=1&destroy-unreferenced-disks=1")
    }

    // MARK: History and logs

    struct TaskEntry: Decodable, Identifiable, Hashable {
        let upid: String
        let type: String
        let status: String?        // "OK", an error, or nil while running
        let starttime: Int
        let endtime: Int?
        let user: String?
        let node: String
        var id: String { upid }
        var isRunning: Bool { endtime == nil }
        var succeeded: Bool { status == "OK" }
        var startDate: Date { Date(timeIntervalSince1970: TimeInterval(starttime)) }
        var duration: TimeInterval? { endtime.map { TimeInterval($0 - starttime) } }
    }

    /// Proxmox' task history for one VM or container, newest first.
    func tasks(for vm: ProxmoxVM, limit: Int = 100) async throws -> [TaskEntry] {
        let list: [TaskEntry] = try await request("GET", "/api2/json/nodes/\(vm.node)/tasks?vmid=\(vm.vmid)&limit=\(limit)&source=all")
        return list.sorted { $0.starttime > $1.starttime }
    }

    func taskLog(node: String, upid: String) async throws -> [String] {
        struct Line: Decodable { let t: String }
        let escaped = upid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? upid
        let lines: [Line] = try await request("GET", "/api2/json/nodes/\(node)/tasks/\(escaped)/log?limit=5000")
        return lines.map(\.t)
    }

    /// The latest entries of the node's system journal (newest last).
    /// (/syslog pages from the oldest entry; /journal?lastentries gives the tail.)
    func syslog(node: String, lines: Int = 1000) async throws -> [String] {
        let list: [String] = try await request("GET", "/api2/json/nodes/\(node)/journal?lastentries=\(lines)")
        // Drop journalctl's cursor lines ("s=…;i=…;b=…") and "-- …" markers.
        return list.filter { !$0.hasPrefix("-- ") && !($0.hasPrefix("s=") && $0.contains(";i=") && $0.contains(";b=")) }
    }

    // MARK: Containers

    /// Container templates already on a storage (volids like "local:vztmpl/debian-12-standard_….tar.zst").
    func containerTemplates(node: String, storage: String) async throws -> [StorageItem] {
        let list: [StorageItem] = try await request("GET", "/api2/json/nodes/\(node)/storage/\(storage)/content?content=vztmpl")
        return list.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    struct Appliance: Decodable, Hashable, Identifiable {
        let template: String
        let headline: String?
        let os: String?
        let section: String?
        let version: String?
        var id: String { template }
    }

    /// Proxmox' catalogue of downloadable container templates.
    func appliances(node: String) async throws -> [Appliance] {
        let list: [Appliance] = try await request("GET", "/api2/json/nodes/\(node)/aplinfo")
        return list.filter { $0.section == "system" }.sorted { $0.template < $1.template }
    }

    func downloadTemplate(node: String, storage: String, template: String) async throws -> String {
        try await request("POST", "/api2/json/nodes/\(node)/aplinfo", form: ["storage": storage, "template": template])
    }

    /// Creates an LXC container; returns the task id.
    func createContainer(node: String, parameters: [String: String]) async throws -> String {
        try await request("POST", "/api2/json/nodes/\(node)/lxc", form: parameters)
    }

    /// Log of the most recent task for a VM (for diagnostics).
    func lastTaskLog(_ vm: ProxmoxVM) async throws -> [String] {
        struct TaskEntry: Decodable { let upid: String }
        struct Line: Decodable { let t: String }
        let tasks: [TaskEntry] = try await request("GET", "/api2/json/nodes/\(vm.node)/tasks?vmid=\(vm.vmid)&limit=1")
        guard let upid = tasks.first?.upid else { return [] }
        let escaped = upid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? upid
        let lines: [Line] = try await request("GET", "/api2/json/nodes/\(vm.node)/tasks/\(escaped)/log?limit=500")
        return lines.map(\.t)
    }

    struct TaskStatus: Decodable {
        let status: String          // "running" / "stopped"
        let exitstatus: String?     // "OK" or the error
    }

    /// Waits for a Proxmox task; throws with the task's last log lines if it failed.
    func waitForTask(node: String, upid: String, timeout: TimeInterval = 600) async throws {
        let escaped = upid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: ":@"))) ?? upid
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            let st: TaskStatus = try await request("GET", "/api2/json/nodes/\(node)/tasks/\(escaped)/status")
            if st.status == "stopped" {
                if st.exitstatus == "OK" { return }
                struct Line: Decodable { let t: String }
                let log: [Line] = (try? await request("GET", "/api2/json/nodes/\(node)/tasks/\(escaped)/log?limit=500")) ?? []
                let tail = log.suffix(6).map(\.t).joined(separator: "\n")
                throw ProxmoxError.http(0, [st.exitstatus ?? "", tail].filter { !$0.isEmpty }.joined(separator: "\n\n"))
            }
            try await Task.sleep(nanoseconds: 700_000_000)
        }
        throw ProxmoxError.http(0, NSLocalizedString("The task is taking too long; check it in Proxmox.", comment: ""))
    }

    // MARK: ISO images and templates

    /// Percent-encodes one path segment or query value (volids and UPIDs contain ':' and '/').
    private static func seg(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? s
    }

    /// ISO images or container templates (`content` = iso / vztmpl) on a storage.
    func storageContent(node: String, storage: String, content: String) async throws -> [StorageItem] {
        let list: [StorageItem] = try await request("GET",
            "/api2/json/nodes/\(Self.seg(node))/storage/\(Self.seg(storage))/content?content=\(Self.seg(content))")
        return list.sorted { $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending }
    }

    /// Deletes a volume ("local:iso/x.iso"). Returns the task id on recent Proxmox versions,
    /// nil on old ones (which delete synchronously).
    func deleteVolume(node: String, volid: String) async throws -> String? {
        let storage = volid.split(separator: ":").first.map(String.init) ?? ""
        let data = try await raw("DELETE", "/api2/json/nodes/\(Self.seg(node))/storage/\(Self.seg(storage))/content/\(Self.seg(volid))")
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? String
    }

    struct URLMetadata: Decodable {
        let filename: String?
        let size: Int64?
        let mimetype: String?
    }

    /// File name and size Proxmox sees at a URL (the server fetches the headers itself).
    func urlMetadata(node: String, url: String, verifyCertificates: Bool = true) async throws -> URLMetadata {
        try await request("GET", "/api2/json/nodes/\(Self.seg(node))/query-url-metadata?url=\(Self.seg(url))&verify-certificates=\(verifyCertificates ? 1 : 0)")
    }

    /// Has Proxmox download a file from a URL straight onto a storage; returns the task id.
    /// Needs Sys.Modify on / (or Sys.AccessNetwork on the node) besides the storage permission.
    func downloadURL(node: String, storage: String, content: String, url: String, fileName: String,
                     checksum: String? = nil, algorithm: String? = nil, verifyCertificates: Bool = true) async throws -> String {
        var form = ["url": url, "content": content, "filename": fileName, "verify-certificates": verifyCertificates ? "1" : "0"]
        if let checksum, !checksum.isEmpty, let algorithm, !algorithm.isEmpty {
            form["checksum"] = checksum
            form["checksum-algorithm"] = algorithm
        }
        return try await request("POST", "/api2/json/nodes/\(Self.seg(node))/storage/\(Self.seg(storage))/download-url", form: form)
    }

    struct TaskState {
        let running: Bool
        let exitStatus: String?
        var succeeded: Bool { !running && exitStatus == "OK" }
    }

    func taskState(node: String, upid: String) async throws -> TaskState {
        let st: TaskStatus = try await request("GET", "/api2/json/nodes/\(Self.seg(node))/tasks/\(Self.seg(upid))/status")
        return TaskState(running: st.status != "stopped", exitStatus: st.exitstatus)
    }

    /// Task log lines from line `start` on (to follow a running task).
    func taskLog(node: String, upid: String, from start: Int, limit: Int = 500) async throws -> [String] {
        struct Line: Decodable { let t: String }
        let lines: [Line] = try await request("GET", "/api2/json/nodes/\(Self.seg(node))/tasks/\(Self.seg(upid))/log?start=\(start)&limit=\(limit)")
        return lines.map(\.t).filter { $0 != "no content" }
    }

    /// Stops a running task (e.g. a download).
    func stopTask(node: String, upid: String) async throws {
        _ = try await raw("DELETE", "/api2/json/nodes/\(Self.seg(node))/tasks/\(Self.seg(upid))")
    }

    /// Whether answers came through Cloudflare (`Server: cloudflare` / `CF-RAY`), which refuses request
    /// bodies over 100 MB on the free plan.
    private(set) var behindCloudflare = false

    /// Uploads a file to a storage; returns the task id of Proxmox' copy into place. The request is
    /// written by hand on its own TLS connection (see `RawUpload`); `progress` gets the file bytes sent
    /// so far, on the upload's queue. Cancelling the Swift task cancels the upload.
    func upload(node: String, storage: String, content: String, file: URL, fileName: String,
                progress: @escaping @Sendable (Int64) -> Void) async throws -> String {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let body = UploadBody(fileLength: size, fileName: fileName, content: content)
        var req = URLRequest(url: try baseURL())
        authorize(&req, method: "POST")
        let host = self.host, port = self.port
        let upload = try RawUpload(host: host, port: port,
                                   path: "/api2/json/nodes/\(Self.seg(node))/storage/\(Self.seg(storage))/upload",
                                   headers: req.allHTTPHeaderFields ?? [:], file: file, body: body,
                                   accepts: { trust in
                                       if SecTrustEvaluateWithError(trust, nil) { return true }
                                       guard let fp = Self.fingerprint(of: trust) else { return false }
                                       return TrustStore.isTrusted(fp, host: host, port: port)
                                   }, progress: progress)
        let r = try await upload.run()
        let http = HTTPURLResponse(url: try baseURL(), statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: r.headers)!
        noteCloudflare(http)
        if r.status == 413 { throw tooLarge() }
        if Self.isWebPage(http, r.body) { throw webPageError(http, r.body) }
        guard (200..<300).contains(r.status) else { throw ProxmoxError.http(r.status, Self.errorMessage(http, r.body)) }
        guard let upid = (try? JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["data"] as? String
        else { throw ProxmoxError.badResponse }
        return upid
    }

    private func noteCloudflare(_ http: HTTPURLResponse) {
        if http.value(forHTTPHeaderField: "CF-RAY") != nil
            || (http.value(forHTTPHeaderField: "Server") ?? "").lowercased().contains("cloudflare") {
            behindCloudflare = true
        }
    }

    func tooLarge() -> ProxmoxError {
        .http(413, behindCloudflare
              ? NSLocalizedString("The file is too large for Cloudflare, which accepts at most 100 MB per upload. Use Download from URL instead, or connect to Proxmox directly.", comment: "")
              : NSLocalizedString("The file is too large for the proxy in front of Proxmox. Use Download from URL instead, or connect to Proxmox directly.", comment: ""))
    }

    // MARK: Web consoles (noVNC / xterm.js served by Proxmox itself)

    enum WebConsoleKind { case vm(ProxmoxVM), nodeShell(String) }

    /// The web UI URL that opens Proxmox's own console page for a VM, container or node.
    func webConsoleURL(_ kind: WebConsoleKind) throws -> URL {
        var c = URLComponents(url: try baseURL(), resolvingAgainstBaseURL: false)!
        c.path = "/"
        switch kind {
        case .vm(let vm) where vm.isContainer:
            c.queryItems = [.init(name: "console", value: "lxc"), .init(name: "xtermjs", value: "1"),
                            .init(name: "vmid", value: String(vm.vmid)), .init(name: "vmname", value: vm.name ?? ""),
                            .init(name: "node", value: vm.node)]
        case .vm(let vm):
            c.queryItems = [.init(name: "console", value: "kvm"), .init(name: "novnc", value: "1"),
                            .init(name: "vmid", value: String(vm.vmid)), .init(name: "vmname", value: vm.name ?? ""),
                            .init(name: "node", value: vm.node), .init(name: "resize", value: "scale")]
        case .nodeShell(let node):
            c.queryItems = [.init(name: "console", value: "shell"), .init(name: "xtermjs", value: "1"),
                            .init(name: "node", value: node)]
        }
        return c.url!
    }

    /// Cookie that logs the web console page in. Proxmox' web pages need a
    /// password-based ticket; API tokens can't be used there.
    func authCookie() -> HTTPCookie? {
        guard case .ticket(let ticket, _) = auth else { return nil }
        return HTTPCookie(properties: [
            .name: "PVEAuthCookie",
            .value: ticket.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ticket,
            .domain: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
            .path: "/",
            .secure: "TRUE",
        ])
    }

    var usesTicket: Bool {
        if case .ticket = auth { return true }
        return false
    }

    /// Tickets are valid for two hours; an existing ticket can be traded for a new one.
    func renewTicket(username: String) async throws {
        guard case .ticket(let ticket, _) = auth else { return }
        try await login(username: username, password: ticket)
    }

    /// Dev aid (debug action `expire`): swaps the ticket for one Proxmox refuses, issued two hours
    /// ago, as after a night in standby.
    func debugExpireTicket() {
        guard case .ticket(_, let csrf) = auth else { return }
        auth = .ticket(ticket: "PVE:expired", csrf: csrf)
        ticketIssued = Date().addingTimeInterval(-7200)
    }

    /// Asks Proxmox for a one-time SPICE ticket. The connection goes through the
    /// node's spiceproxy (TCP 3128) on the same host we're talking to.
    func spiceConfig(for vm: ProxmoxVM) async throws -> ViewerConfig {
        do {
            let data = try await raw("POST", "/api2/spiceconfig/nodes/\(vm.node)/qemu/\(vm.vmid)/spiceproxy",
                                     form: ["proxy": host])
            guard let text = String(data: data, encoding: .utf8), text.contains("[virt-viewer]") else {
                throw ProxmoxError.badResponse
            }
            return ViewerConfig(vvText: text)
        } catch ProxmoxError.http(let code, let msg) where code >= 500 {
            // The reason is only in the HTTP status line; check the usual suspect ourselves.
            if try await !hasSpiceDisplay(vm) { throw ProxmoxError.noSpice }
            throw ProxmoxError.http(code, msg)
        }
    }

    private func hasSpiceDisplay(_ vm: ProxmoxVM) async throws -> Bool {
        struct Config: Decodable { let vga: String? }
        let config: Config = try await request("GET", "/api2/json/nodes/\(vm.node)/qemu/\(vm.vmid)/config")
        return config.vga?.hasPrefix("qxl") ?? false
    }

    // MARK: Plumbing

    private struct Envelope<T: Decodable>: Decodable { let data: T }

    private func request<T: Decodable>(_ method: String, _ path: String, form: [String: String]? = nil,
                                       authenticated: Bool = true) async throws -> T {
        let data = try await raw(method, path, form: form, authenticated: authenticated)
        do {
            return try JSONDecoder().decode(Envelope<T>.self, from: data).data
        } catch {
            throw ProxmoxError.badResponse
        }
    }

    private func raw(_ method: String, _ path: String, form: [String: String]? = nil,
                     authenticated: Bool = true) async throws -> Data {
        guard let url = URL(string: path, relativeTo: try baseURL()) else { throw ProxmoxError.invalidHost(host) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let form {
            // Strict encoding: Proxmox splits form fields on ';' as well as '&', and VM
            // options such as "boot=order=scsi0;ide2" are full of ';', '=' and ','.
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            let body = form.map { key, value in
                (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key) + "="
                    + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
            }.joined(separator: "&")
            req.httpBody = Data(body.utf8)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        if authenticated { authorize(&req, method: method) }
        else { for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) } }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch let e as URLError where e.code == .cancelled || e.code == .serverCertificateUntrusted
                                       || e.code == .serverCertificateHasUnknownRoot {
            if let fp = lastRejectedFingerprint { throw ProxmoxError.untrustedCertificate(host: host, fingerprint: fp) }
            throw e
        }
        guard let http = response as? HTTPURLResponse else { throw ProxmoxError.badResponse }
        noteCloudflare(http)
        if http.statusCode == 413 { throw tooLarge() }
        // Proxmox' API never redirects and never answers with HTML: a login page in front of it
        // (Cloudflare Access, a reverse proxy…) did.
        if Self.isWebPage(http, data) { throw webPageError(http, data) }
        guard (200..<300).contains(http.statusCode) else {
            throw ProxmoxError.http(http.statusCode, Self.errorMessage(http, data))
        }
        return data
    }

    /// The extra headers and the credentials (ticket cookie + CSRF token, or API token).
    private func authorize(_ req: inout URLRequest, method: String) {
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        switch auth {
        case .ticket(let ticket, let csrf):
            req.setValue("PVEAuthCookie=\(ticket)", forHTTPHeaderField: "Cookie")
            if method != "GET" { req.setValue(csrf, forHTTPHeaderField: "CSRFPreventionToken") }
        case .token(let id, let secret):
            req.setValue("PVEAPIToken=\(id)=\(secret)", forHTTPHeaderField: "Authorization")
        case nil:
            break
        }
    }

    static func isWebPage(_ response: HTTPURLResponse, _ data: Data) -> Bool {
        if (300..<400).contains(response.statusCode) { return true }
        if (response.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("html") { return true }
        let start = String(decoding: data.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return start.hasPrefix("<")
    }

    func webPageError(_ response: HTTPURLResponse, _ data: Data) -> ProxmoxError {
        let location = response.value(forHTTPHeaderField: "Location") ?? ""
        let text = String(decoding: data, as: UTF8.self)
        let access = location.range(of: "cloudflareaccess.com", options: .caseInsensitive) != nil
            || location.range(of: "/cdn-cgi/access/", options: .caseInsensitive) != nil
            || response.value(forHTTPHeaderField: "cf-access-domain") != nil
            || response.value(forHTTPHeaderField: "CF-Access-Aud") != nil
            || text.range(of: "cloudflareaccess", options: .caseInsensitive) != nil
            || text.range(of: "Cloudflare Access", options: .caseInsensitive) != nil
            || text.contains("AccessLogo")
        if access { return .cloudflareAccess(host: host, tokenSent: extraHeaders["CF-Access-Client-Id"] != nil) }
        return .webPage(host: host, status: response.statusCode)
    }

    /// Don't follow redirects: see `isWebPage`.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func errorMessage(_ response: HTTPURLResponse, _ data: Data) -> String {
        // Proxmox puts the human-readable reason in the HTTP status line, which
        // URLSession doesn't expose; fall back to the JSON body.
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            // "Parameter verification failed." comes with the details per parameter in "errors".
            var parts: [String] = []
            if let msg = obj["message"] as? String { parts.append(msg.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let errors = obj["errors"] as? [String: Any] {
                parts += errors.sorted { $0.key < $1.key }.map { "\($0.key): \("\($0.value)".trimmingCharacters(in: .whitespacesAndNewlines))" }
            }
            if !parts.isEmpty { return parts.joined(separator: "\n") }
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: TLS — Proxmox ships a self-signed certificate, so we trust on first use

    private var lastRejectedFingerprint: String?

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        if SecTrustEvaluateWithError(trust, nil) {
            return completionHandler(.useCredential, URLCredential(trust: trust))
        }
        let fingerprint = Self.fingerprint(of: trust)
        if let fingerprint, TrustStore.isTrusted(fingerprint, host: host, port: port) {
            return completionHandler(.useCredential, URLCredential(trust: trust))
        }
        lastRejectedFingerprint = fingerprint
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    static func fingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// Certificate fingerprints the user explicitly accepted, per host:port.
enum TrustStore {
    private static let key = "trustedCertificates"

    static func isTrusted(_ fingerprint: String, host: String, port: Int) -> Bool {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        return all["\(host.lowercased()):\(port)"] == fingerprint
    }

    static func trust(_ fingerprint: String, host: String, port: Int) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        all["\(host.lowercased()):\(port)"] = fingerprint
        UserDefaults.standard.set(all, forKey: key)
    }
}
