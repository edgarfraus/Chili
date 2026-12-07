import Foundation
import Network
import SwiftUI

/// Rules for ISO images and container templates on a Proxmox storage.
/// Same rules as the Windows app (`Chili.Core/Proxmox/StorageFiles.cs`).
enum StorageFiles {
    static let iso = "iso"
    static let template = "vztmpl"

    /// Extensions Proxmox accepts for each content type.
    static func extensions(_ content: String) -> [String] {
        content == iso ? [".iso", ".img"] : [".tar.gz", ".tar.xz", ".tar.zst"]
    }

    /// Proxmox refuses characters outside A–Z a–z 0–9 - _ . in uploaded file names.
    static func sanitizedName(_ fileName: String) -> String {
        String(fileName.trimmingCharacters(in: .whitespaces).map { c -> Character in
            c.isASCII && (c.isLetter || c.isNumber || c == "-" || c == "_" || c == ".") ? c : "_"
        })
    }

    /// Why a file name can't be used for `content`, or nil.
    static func nameProblem(_ fileName: String, content: String) -> String? {
        if fileName.trimmingCharacters(in: .whitespaces).isEmpty { return NSLocalizedString("Enter a file name.", comment: "") }
        if sanitizedName(fileName) != fileName {
            return NSLocalizedString("Use only letters, digits, '-', '_' and '.' in the file name.", comment: "")
        }
        if !extensions(content).contains(where: { fileName.lowercased().hasSuffix($0) }) {
            return String(format: NSLocalizedString("The file name must end with %@.", comment: ""),
                          extensions(content).joined(separator: ", "))
        }
        return nil
    }

    /// Progress of a download task from its log: wget prints dot lines ending in "… 45% 11.2M 21s".
    /// The last percentage wins; nil when there's none yet.
    static func progress(fromLog lines: [String]) -> Double? {
        let regex = try! NSRegularExpression(pattern: #"(?<![\d.])(\d{1,3}(?:\.\d+)?)%"#)
        var last: Double?
        for line in lines {
            let range = NSRange(line.startIndex..., in: line)
            guard let m = regex.matches(in: line, range: range).last,
                  let r = Range(m.range(at: 1), in: line), let p = Double(line[r]), (0...100).contains(p) else { continue }
            last = p / 100
        }
        return last
    }

    /// Cloudflare's proxy refuses request bodies over 100 MB on the free plan.
    static let cloudflareBodyLimit: Int64 = 100 * 1000 * 1000
}

/// Byte sizes, speeds, times left.
enum Fmt {
    static func bytes(_ n: Int64?) -> String { ByteCountFormatter.string(fromByteCount: n ?? 0, countStyle: .file) }
    static func rate(_ bytesPerSecond: Double) -> String { bytes(Int64(bytesPerSecond)) + "/s" }
    static func percent(_ f: Double) -> String { "\(Int((f * 100).rounded(.down)))%" }
    static func duration(_ seconds: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        return f.string(from: max(1, seconds)) ?? ""
    }
    static func storageLabel(_ s: ProxmoxClient.Storage) -> String {
        guard let free = s.avail else { return s.storage }
        return "\(s.storage) — " + String(format: NSLocalizedString("%@ free", comment: ""), bytes(free))
    }
}

// MARK: - Upload

/// The multipart body of an upload, written by hand: pveproxy wants an unquoted boundary in
/// Content-Type, quoted field names, and the "content" field before the file.
struct UploadBody {
    let prefix: Data
    let suffix: Data
    let contentType: String
    let fileLength: Int64
    var length: Int64 { Int64(prefix.count) + fileLength + Int64(suffix.count) }

    init(fileLength: Int64, fileName: String, content: String, boundary: String? = nil) {
        let b = boundary ?? "----ChiliUpload" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        prefix = Data(("--\(b)\r\nContent-Disposition: form-data; name=\"content\"\r\n\r\n\(content)\r\n"
            + "--\(b)\r\nContent-Disposition: form-data; name=\"filename\"; filename=\"\(fileName)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n").utf8)
        suffix = Data("\r\n--\(b)--\r\n".utf8)
        contentType = "multipart/form-data; boundary=\(b)"
        self.fileLength = fileLength
    }
}

/// One HTTP/1.1 POST written straight onto a TLS connection (Network framework), the file sent in
/// 1 MB chunks as fast as the connection takes them. URLSession only streams a body through bound
/// stream pairs, which it read in small bursts (~0.5 MB/s on a LAN where this does ~40).
/// The certificate is checked like the API's (valid, or the fingerprint the user pinned).
final class RawUpload: @unchecked Sendable {
    struct Response { let status: Int; let headers: [String: String]; let body: Data }

    private let queue = DispatchQueue(label: "chili.upload")
    private let connection: NWConnection
    private let head: Data
    private let body: UploadBody
    private let file: FileHandle
    private let progress: (Int64) -> Void
    private var sent: Int64 = 0
    private var received = Data()
    private var sendError: Error?
    private var continuation: CheckedContinuation<Response, Error>?
    private var finished = false

    init(host: String, port: Int, path: String, headers: [String: String], file url: URL, body: UploadBody,
         accepts: @escaping (SecTrust) -> Bool, progress: @escaping (Int64) -> Void) throws {
        file = try FileHandle(forReadingFrom: url)
        self.body = body
        self.progress = progress
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var lines = ["POST \(path) HTTP/1.1", "Host: \(host)\(port == 443 ? "" : ":\(port)")",
                     "Content-Type: \(body.contentType)", "Content-Length: \(body.length)", "Connection: close"]
        for (k, v) in headers where !["host", "content-type", "content-length", "connection"].contains(k.lowercased()) {
            lines.append("\(k): \(v)")
        }
        head = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body.prefix
        let tls = NWProtocolTLS.Options()
        let queue = self.queue
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            complete(accepts(sec_trust_copy_ref(trust).takeRetainedValue()))
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: NWEndpoint.Host(bare), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? 443,
                                  using: NWParameters(tls: tls, tcp: tcp))
    }

    func run() async throws -> Response {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async { [self] in
                    continuation = cont
                    connection.stateUpdateHandler = { [weak self] state in self?.changed(state) }
                    connection.start(queue: queue)
                }
            }
        } onCancel: { [self] in queue.async { self.finish(.failure(CancellationError())) } }
    }

    private func changed(_ state: NWConnection.State) {
        switch state {
        case .ready:
            receive()
            send(head, counts: false) { [weak self] in self?.sendFile() }
        case .waiting(let e), .failed(let e):
            finish(.failure(e))
        default: break
        }
    }

    private func sendFile() {
        guard let chunk = try? file.read(upToCount: 1 << 20), !chunk.isEmpty else {
            return send(body.suffix, counts: false) {}
        }
        send(chunk, counts: true) { [weak self] in self?.sendFile() }
    }

    private func send(_ data: Data, counts: Bool, then next: @escaping () -> Void) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.finished else { return }
            if let error {
                // The server may have answered early (413, 401…) and closed: the response tells why.
                self.sendError = error
                return
            }
            if counts { self.sent += Int64(data.count); self.progress(self.sent) }
            next()
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self, !self.finished else { return }
            if let data { self.received.append(data) }
            if complete || error != nil {
                if let response = Self.parse(self.received) { return self.finish(.success(response)) }
                return self.finish(.failure(error ?? self.sendError ?? URLError(.networkConnectionLost)))
            }
            // A complete answer with a length: no need to wait for the close.
            if let response = Self.parse(self.received, requireComplete: true) { return self.finish(.success(response)) }
            self.receive()
        }
    }

    private func finish(_ result: Result<Response, Error>) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        try? file.close()
        continuation?.resume(with: result)
        continuation = nil
    }

    /// Status, headers and body of an HTTP/1.1 response (Content-Length, chunked, or until the close).
    static func parse(_ data: Data, requireComplete: Bool = false) -> Response? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headText = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        var lines = headText.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, let status = Int(statusLine[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(data[end.upperBound...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            var out = Data(), rest = body[...]
            while let lineEnd = rest.range(of: Data("\r\n".utf8)) {
                let sizeText = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? ""
                guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
                if size == 0 { return Response(status: status, headers: headers, body: out) }
                let start = lineEnd.upperBound
                guard rest.distance(from: start, to: rest.endIndex) >= size + 2 else { break }
                out.append(rest[start..<rest.index(start, offsetBy: size)])
                rest = rest[rest.index(start, offsetBy: size + 2)...]
            }
            if requireComplete { return nil }
            body = out
        } else if let length = headers["content-length"].flatMap(Int.init) {
            if body.count < length { return requireComplete ? nil : Response(status: status, headers: headers, body: body) }
            body = body.prefix(length)
        } else if requireComplete {
            return nil
        }
        return Response(status: status, headers: headers, body: body)
    }
}

/// A counter written by the upload session's queue and read by the main thread.
final class AtomicCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    func set(_ v: Int64) { lock.lock(); value = v; lock.unlock() }
    func get() -> Int64 { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - Transfers

/// An upload or a download onto a Proxmox storage, shown with a progress bar.
@MainActor
final class Transfer: ObservableObject, Identifiable {
    enum Kind { case upload, url, template }
    enum Phase { case sending, saving, done, failed, cancelled }

    let id = UUID()
    let name: String
    let storage: String
    let node: String
    let content: String
    let kind: Kind

    @Published var phase = Phase.sending
    /// Bytes uploaded (or downloaded by the server, estimated from the task's percentage).
    @Published var sent: Int64 = 0
    @Published var total: Int64?
    /// 0…1, nil when unknown (indeterminate bar).
    @Published var fraction: Double?
    /// Bytes per second, smoothed.
    @Published var speed: Double = 0
    @Published var error: String?

    var isActive: Bool { phase == .sending || phase == .saving }
    var upid: String?
    var logLines = 0
    var lastSample: (at: Date, sent: Int64)?
    var work: Task<Void, Never>?
    var cancelled = false

    init(name: String, storage: String, node: String, content: String, kind: Kind, total: Int64? = nil) {
        self.name = name
        self.storage = storage
        self.node = node
        self.content = content
        self.kind = kind
        self.total = total
    }

    var detail: String {
        switch phase {
        case .saving: return NSLocalizedString("Saving on the server…", comment: "")
        case .done: return NSLocalizedString("Done", comment: "")
        case .cancelled: return NSLocalizedString("Cancelled", comment: "")
        case .failed: return error ?? NSLocalizedString("Failed", comment: "")
        case .sending:
            if kind == .upload || (total != nil && fraction != nil) { return progressText }
            if let fraction { return Fmt.percent(fraction) }
            return NSLocalizedString("Proxmox is downloading the file…", comment: "")
        }
    }

    private var progressText: String {
        var parts = [String(format: NSLocalizedString("%@ of %@", comment: ""), Fmt.bytes(sent), Fmt.bytes(total))]
        if speed > 1 {
            parts.append(Fmt.rate(speed))
            if let total, total > sent {
                parts.append(String(format: NSLocalizedString("%@ left", comment: ""), Fmt.duration(Double(total - sent) / speed)))
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// ISO images and container templates of one server's node, and the transfers onto its storages.
/// Belongs to the session: closing the window doesn't stop the transfers.
/// Same design as the Windows app (`ViewModels/StorageModel.cs`).
@MainActor
final class StorageModel: ObservableObject {
    private weak var session: ServerSession?
    private var api: ProxmoxClient? { session?.api }

    @Published var nodes: [String] = []
    @Published var node = ""
    /// Storages of the node that accept ISO images and/or container templates.
    @Published private(set) var storages: [ProxmoxClient.Storage] = []
    /// Files per content type, per storage name.
    @Published private(set) var files: [String: [String: [ProxmoxClient.StorageItem]]] =
        [StorageFiles.iso: [:], StorageFiles.template: [:]]
    @Published private(set) var appliances: [ProxmoxClient.Appliance] = []
    @Published private(set) var error: String?
    @Published private(set) var loaded = false
    @Published private(set) var loading = false
    @Published private(set) var transfers: [Transfer] = []

    private var timer: Timer?
    private var polling = false
    private var sentOf: [UUID: AtomicCount] = [:]

    init(session: ServerSession) { self.session = session }

    var behindCloudflare: Bool { api?.behindCloudflare ?? false }

    func storages(for content: String) -> [ProxmoxClient.Storage] { storages.filter { $0.accepts(content) } }

    func files(_ content: String, on storage: String) -> [ProxmoxClient.StorageItem] { files[content]?[storage] ?? [] }

    func exists(_ content: String, on storage: String, name: String) -> Bool {
        files(content, on: storage).contains { $0.fileName.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// The storage offered first: "local" if it's there, else the one with most free space.
    func defaultStorage(for content: String) -> String? {
        let list = storages(for: content)
        return (list.first { $0.storage == "local" } ?? list.max { ($0.avail ?? 0) < ($1.avail ?? 0) })?.storage
    }

    // MARK: Loading

    func load() async {
        guard let session else { return }
        error = nil
        loading = true
        defer { loading = false; loaded = true }
        if Demo.isOn { fillDemo(); return }
        nodes = await session.loadNodes()
        if !nodes.contains(node) { node = nodes.first ?? "" }
        do { try await session.withLogin { try await self.loadNode() } }
        catch { self.error = error.localizedDescription }
    }

    private func loadNode() async throws {
        guard let api, !node.isEmpty else { return }
        let node = self.node
        async let isoStores = api.storages(node: node, content: StorageFiles.iso)
        async let tmplStores = api.storages(node: node, content: StorageFiles.template)
        async let catalogue = api.appliances(node: node)
        var seen = Set<String>()
        let stores = (try await isoStores + tmplStores).filter { seen.insert($0.storage).inserted }.sorted { $0.storage < $1.storage }
        var found: [String: [String: [ProxmoxClient.StorageItem]]] = [:]
        for content in [StorageFiles.iso, StorageFiles.template] {
            var perStore: [String: [ProxmoxClient.StorageItem]] = [:]
            for store in stores where store.accepts(content) {
                perStore[store.storage] = (try? await api.storageContent(node: node, storage: store.storage, content: content)) ?? []
            }
            found[content] = perStore
        }
        storages = stores
        files = found
        appliances = (try? await catalogue) ?? []
    }

    /// Reloads quietly (after a transfer or a delete).
    func reload() async {
        guard let session, !Demo.isOn else { return }
        do { try await session.withLogin { try await self.loadNode() } }
        catch { self.error = error.localizedDescription }
    }

    // MARK: Transfers

    /// Uploads a local file; the transfer shows the bytes sent, then Proxmox' copy into place.
    func upload(file: URL, storage: String, content: String, fileName: String) {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        let t = Transfer(name: fileName, storage: storage, node: node, content: content, kind: .upload, total: size)
        start(t)
        guard !Demo.isOn, let session, let api else { return }
        let counter = AtomicCount()
        sentOf[t.id] = counter
        t.work = Task {
            defer { sentOf[t.id] = nil }
            do {
                try await session.renewTicketIfOld()   // a 401 would mean sending gigabytes again
                let upid = try await api.upload(node: t.node, storage: storage, content: content, file: file,
                                                fileName: fileName) { counter.set($0) }
                t.sent = t.total ?? t.sent
                t.phase = .saving
                try await api.waitForTask(node: t.node, upid: upid, timeout: 7200)
                finish(t, nil)
            } catch {
                if t.cancelled || Task.isCancelled { return finish(t, nil, cancelled: true) }
                if case ProxmoxError.http(413, _) = error { return finish(t, error) }
                // Cloudflare drops the connection instead of answering 413.
                if error is URLError || error is NWError, api.behindCloudflare, (t.total ?? 0) > StorageFiles.cloudflareBodyLimit {
                    return finish(t, ProxmoxError.http(0, NSLocalizedString("The file is too large for Cloudflare, which accepts at most 100 MB per upload. Use Download from URL instead, or connect to Proxmox directly.", comment: "")))
                }
                finish(t, error)
            }
        }
    }

    /// Proxmox downloads a URL onto the storage; progress from the task log.
    func downloadURL(_ url: String, storage: String, content: String, fileName: String, size: Int64?,
                     checksum: String?, algorithm: String?, verifyCertificates: Bool) async throws {
        let t = Transfer(name: fileName, storage: storage, node: node, content: content, kind: .url, total: size)
        if !Demo.isOn, let session, let api {
            let node = self.node
            t.upid = try await session.withLogin {
                try await api.downloadURL(node: node, storage: storage, content: content, url: url, fileName: fileName,
                                          checksum: checksum, algorithm: algorithm, verifyCertificates: verifyCertificates)
            }
        }
        start(t)
    }

    func downloadTemplate(_ appliance: ProxmoxClient.Appliance, storage: String) async throws {
        let t = Transfer(name: appliance.template, storage: storage, node: node, content: StorageFiles.template, kind: .template)
        if !Demo.isOn, let session, let api {
            let node = self.node
            t.upid = try await session.withLogin {
                try await api.downloadTemplate(node: node, storage: storage, template: appliance.template)
            }
        }
        start(t)
    }

    func cancel(_ t: Transfer) {
        guard t.isActive else { return }
        t.cancelled = true
        t.work?.cancel()
        if Demo.isOn { return finish(t, nil, cancelled: true) }
        if let upid = t.upid, let api {
            Task {
                do { try await api.stopTask(node: t.node, upid: upid) }
                catch { DebugActions.log("storage: stopping \(upid): \(error.localizedDescription)") }
            }
        }
    }

    func dismiss(_ t: Transfer) {
        if !t.isActive { transfers.removeAll { $0 === t } }
    }

    private func start(_ t: Transfer) {
        transfers.insert(t, at: 0)
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    private func finish(_ t: Transfer, _ error: Error?, cancelled: Bool = false) {
        guard t.isActive else { return }
        t.phase = cancelled || t.cancelled ? .cancelled : error == nil ? .done : .failed
        t.error = error?.localizedDescription
        if t.phase == .done { t.fraction = 1; if let total = t.total { t.sent = total } }
        DebugActions.log("storage: \(t.kind) \(t.name) → \(t.phase) \(t.error ?? "")")
        Task { await reload() }
    }

    private func tick() async {
        guard transfers.contains(where: \.isActive) else { timer?.invalidate(); timer = nil; return }
        let now = Date()
        for t in transfers where t.isActive && t.phase == .sending {
            if Demo.isOn {
                if demoStep(t) { finish(t, nil); continue }
            } else if let counter = sentOf[t.id] {
                t.sent = min(counter.get(), t.total ?? .max)
                // All bytes handed over: pveproxy finishes receiving, then Proxmox copies the file into place.
                if let all = t.total, counter.get() >= all { t.phase = .saving; continue }
            }
            if t.kind == .upload, let total = t.total, total > 0 { t.fraction = Double(t.sent) / Double(total) }
            sample(t, now)
        }
        guard !polling, !Demo.isOn, let api else { return }
        polling = true
        defer { polling = false }
        // Server-side downloads: follow the task (status + new log lines).
        for t in transfers where t.isActive && t.upid != nil {
            let upid = t.upid!
            do {
                let lines = try await api.taskLog(node: t.node, upid: upid, from: t.logLines)
                t.logLines += lines.count
                if let f = StorageFiles.progress(fromLog: lines) {
                    t.fraction = f
                    if let total = t.total { t.sent = Int64(f * Double(total)) }
                    sample(t, now)
                }
                let state = try await api.taskState(node: t.node, upid: upid)
                if !state.running {
                    var error: Error?
                    if !state.succeeded {
                        let log = (try? await api.taskLog(node: t.node, upid: upid, from: 0, limit: 50_000)) ?? []
                        let tail = log.filter { !$0.contains(" .......... ") && !$0.contains("........ ") }.suffix(4)
                        error = ProxmoxError.http(0, ([state.exitStatus ?? ""] + tail).filter { !$0.isEmpty }.joined(separator: "\n"))
                    }
                    finish(t, error)
                }
            } catch {
                DebugActions.log("storage: following \(upid): \(error.localizedDescription)")
            }
        }
    }

    private func sample(_ t: Transfer, _ now: Date) {
        guard let last = t.lastSample else { t.lastSample = (now, t.sent); return }
        let dt = now.timeIntervalSince(last.at)
        guard dt >= 0.8 else { return }
        let rate = max(0, Double(t.sent - last.sent) / dt)
        t.speed = t.speed <= 0 ? rate : t.speed * 0.7 + rate * 0.3
        t.lastSample = (now, t.sent)
    }

    // MARK: Deleting

    /// VMs of the node whose drives still point at an ISO ("101 ubuntu-server (ide2)").
    func users(of iso: ProxmoxClient.StorageItem) async -> [String] {
        if Demo.isOn { return iso.fileName.hasPrefix("ubuntu") ? ["101 ubuntu-server (ide2)"] : [] }
        guard let session, let api else { return [] }
        var users: [String] = []
        for vm in session.vms where !vm.isContainer && vm.node == node {
            guard let config = try? await api.vmConfig(vm) else { continue }
            for (key, value) in config.sorted(by: { $0.key < $1.key })
            where value == iso.volid || value.hasPrefix(iso.volid + ",") {
                users.append("\(vm.vmid) \(vm.displayName) (\(key))")
            }
        }
        return users
    }

    func delete(_ item: ProxmoxClient.StorageItem) async throws {
        if Demo.isOn {
            for content in files.keys { files[content]?[item.storageName]?.removeAll { $0 == item } }
            return
        }
        guard let session, let api else { return }
        let node = self.node
        let upid = try await session.withLogin { try await api.deleteVolume(node: node, volid: item.volid) }
        if let upid { try await api.waitForTask(node: node, upid: upid, timeout: 300) }
        await reload()
    }

    // MARK: Demo (screenshots)

    private func fillDemo() {
        nodes = ["pve1"]
        node = "pve1"
        let gb: Int64 = 1 << 30
        storages = [
            .init(storage: "local", type: "dir", content: "iso,vztmpl,backup", avail: 61 * gb, total: 94 * gb, used: 33 * gb, active: 1),
            .init(storage: "nas", type: "nfs", content: "iso,backup", avail: 2150 * gb, total: 3600 * gb, used: 1450 * gb, active: 1),
        ]
        let now = Int64(Date().timeIntervalSince1970)
        func f(_ volid: String, _ size: Double, _ days: Int64) -> ProxmoxClient.StorageItem {
            .init(volid: volid, size: Int64(size * Double(gb)), ctime: now - days * 86_400)
        }
        files = [
            StorageFiles.iso: [
                "local": [f("local:iso/debian-13.1.0-amd64-netinst.iso", 0.75, 12), f("local:iso/ubuntu-24.04.3-live-server-amd64.iso", 3.1, 40),
                          f("local:iso/virtio-win-0.1.271.iso", 0.7, 75)],
                "nas": [f("nas:iso/TrueNAS-SCALE-25.04.iso", 1.9, 200), f("nas:iso/Win11_24H2_Italian_x64.iso", 5.4, 120)],
            ],
            StorageFiles.template: [
                "local": [f("local:vztmpl/alpine-3.22-default_20250617_amd64.tar.xz", 0.003, 90),
                          f("local:vztmpl/debian-13-standard_13.1-2_amd64.tar.zst", 0.12, 30)],
            ],
        ]
        func a(_ template: String, _ headline: String) -> ProxmoxClient.Appliance {
            .init(template: template, headline: headline, os: nil, section: "system", version: nil)
        }
        appliances = [
            a("almalinux-9-default_20240911_amd64.tar.xz", "AlmaLinux 9"),
            a("alpine-3.22-default_20250617_amd64.tar.xz", "Alpine Linux 3.22"),
            a("archlinux-base_20240911-1_amd64.tar.zst", "ArchLinux base"),
            a("debian-13-standard_13.1-2_amd64.tar.zst", "Debian 13 (standard)"),
            a("fedora-42-default_20250428_amd64.tar.xz", "Fedora 42"),
            a("ubuntu-24.04-standard_24.04-2_amd64.tar.zst", "Ubuntu 24.04 (standard)"),
        ]
    }

    /// Two transfers in progress, for screenshots (debug action "storage" in demo mode).
    func startDemoTransfers() {
        let gb = Double(1 << 30)
        let dl = Transfer(name: "ubuntu-25.10-live-server-amd64.iso", storage: "nas", node: node, content: StorageFiles.iso,
                          kind: .url, total: Int64(2.9 * gb))
        dl.sent = Int64(1.8 * gb)
        let up = Transfer(name: "Win11_25H2_Italian_x64.iso", storage: "local", node: node, content: StorageFiles.iso,
                          kind: .upload, total: Int64(5.6 * gb))
        up.sent = Int64(2.1 * gb)
        start(dl)
        start(up)
    }

    /// Advances a demo transfer; true when it's complete.
    private func demoStep(_ t: Transfer) -> Bool {
        let total = t.total ?? 64 << 20
        let step = Double(t.kind == .upload ? 46 : 31) * 0.4 * Double(1 << 20) * Double.random(in: 0.9...1.1)
        t.sent = min(total, t.sent + Int64(step))
        t.fraction = Double(t.sent) / Double(total)
        return t.sent >= total
    }
}
