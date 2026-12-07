import AppKit
import Network
import SwiftUI

/// Development aid, enabled only through CHILI_DEBUG_ACTION (see main.swift).
/// Exercises the VM wizard code against a real server and logs to stderr.
@MainActor
enum DebugActions {
    nonisolated static func log(_ s: String) {
        FileHandle.standardError.write(Data("[debug] \(s)\n".utf8))
    }

    static func inventory(_ session: ServerSession) async {
        let api = session.api
        do {
            let nodes = try await api.nodes()
            log("nodes: \(nodes)")
            for node in nodes {
                log("[\(node)] next id: \(try await api.nextVMID())")
                log("[\(node)] disk storages: \(try await api.storages(node: node, content: "images").map { "\($0.storage) (\($0.type ?? "?"), free \($0.avail ?? 0))" })")
                for s in try await api.storages(node: node, content: "iso") {
                    log("[\(node)] isos on \(s.storage): \(try await api.isoImages(node: node, storage: s.storage).map(\.fileName))")
                }
                log("[\(node)] bridges: \(try await api.bridges(node: node).map(\.iface))")
                let st = try await api.nodeStatus(node: node)
                log("[\(node)] cpus \(st.cpuinfo?.cpus ?? 0), memory \(st.memory?.total ?? 0)")
            }
        } catch {
            log("inventory failed: \(error.localizedDescription)")
        }
    }

    /// Creates a VM with the wizard model, prints the resulting config, optionally deletes it.
    static func createTest(_ session: ServerSession, variant: String, keep: Bool) async {
        let model = VMWizardModel(session: session)
        await model.load()
        var recommended = true
        model.draft.name = "chili-test-\(variant)"
        model.draft.diskSizeGB = 4
        model.draft.startAfterCreate = false
        switch variant {
        case "linux":
            model.draft.os = .linux
            model.draft.iso = model.isos.first { !$0.fileName.localizedCaseInsensitiveContains("virtio") }?.volid
        case "win11":
            model.draft.os = .win11
            model.draft.iso = model.isos.first { $0.fileName.localizedCaseInsensitiveContains("win") && !$0.fileName.localizedCaseInsensitiveContains("virtio") }?.volid
        case "win11-nodrivers":
            model.draft.os = .win11
            model.draft.virtioISO = nil
        case "start":
            model.draft.os = .linux
            model.draft.memoryMiB = 1024
            model.draft.cores = 1
            model.draft.iso = model.isos.first { $0.fileName.localizedCaseInsensitiveContains("alpine") }?.volid
            model.draft.startAfterCreate = true
        case "custom":
            recommended = false
            model.draft.os = .other
            model.draft.machine = .i440fx
            model.draft.bios = .seabios
            model.draft.diskBus = .virtio
            model.draft.netModel = .e1000
            model.draft.vlanTag = 0
            model.draft.display = .std
            model.draft.cores = 1
            model.draft.memoryMiB = 1024
            model.draft.ballooning = false
        default:
            break
        }
        var preview = model.draft
        if recommended { preview.applyChiliPreset() }
        log("creating \(variant) id \(preview.vmid) on \(preview.node): \(preview.parameters.sorted { $0.key < $1.key })")
        let ok = await model.create(recommended: recommended)
        log("create \(variant): \(ok ? "OK" : "FAILED: \(model.error ?? "?")")")
        guard ok, let vm = session.vms.first(where: { $0.vmid == preview.vmid }) else { return }
        await printConfig(session, vm)
        if !keep { await deleteVM(session, vm) }
    }

    static func printConfig(_ session: ServerSession, _ vm: ProxmoxVM) async {
        if let config = try? await session.api.vmConfig(vm) {
            log("config \(vm.vmid): \(config.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " | "))")
        }
    }

    static func deleteVM(_ session: ServerSession, _ vm: ProxmoxVM) async {
        // Check the name in the VM's own config: the cluster list can lag behind.
        let config = try? await session.api.vmConfig(vm)
        let name = config?["name"] ?? config?["hostname"] ?? vm.displayName   // containers use "hostname"
        guard name.hasPrefix("chili-test-") else { return log("refusing to delete \(vm.vmid) (\(name))") }
        do {
            if let current = session.vms.first(where: { $0.id == vm.id }), current.isRunning {
                let stop = try await session.api.power(vm, .stop)
                try await session.api.waitForTask(node: vm.node, upid: stop, timeout: 120)
            }
            let upid = try await session.api.delete(vm)
            try await session.api.waitForTask(node: vm.node, upid: upid)
            try await session.reload()
            log("deleted \(vm.vmid)")
        } catch {
            log("delete failed: \(error.localizedDescription)")
        }
    }

    /// Creates chili-test-ct with the container wizard (downloading Alpine if no
    /// template is present), starts it into its console, then checks the logs APIs.
    static func containerTest(_ session: ServerSession) async {
        let model = ContainerWizardModel(session: session)
        await model.load()
        log("ct templates on server: \(model.templates.map(\.fileName)); rootdir storages: \(model.rootStorages.map(\.storage)); vztmpl storages: \(model.templateStorages.map(\.storage)); catalogue: \(model.appliances.count)")
        if let alpine = model.templates.first(where: { $0.fileName.hasPrefix("alpine") }) {
            model.draft.template = alpine.volid
        } else if let alpine = model.appliances.last(where: { $0.template.hasPrefix("alpine") }) {
            model.draft.template = ContainerDraft.downloadPrefix + alpine.template
        }
        model.draft.hostname = "chili-test-ct"
        model.draft.password = UUID().uuidString
        model.draft.passwordConfirm = model.draft.password
        model.draft.memoryMiB = 256
        model.draft.rootSizeGB = 2
        model.draft.startAfterCreate = true
        log("ct params: \(model.draft.parameters(ostemplate: model.draft.template).filter { $0.key != "password" }.sorted { $0.key < $1.key })")
        log("ct problems: \(model.draft.problems)")
        let ok = await model.create()
        log("ct create: \(ok ? "OK" : "FAILED: \(model.error ?? "?")")")
        guard ok, let ct = session.vms.first(where: { $0.vmid == model.draft.vmid }) else { return }
        await printConfig(session, ct)
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        if let tasks = try? await session.api.tasks(for: ct) {
            log("ct tasks: \(tasks.map { "\($0.type)=\($0.status ?? "running")" })")
            if let first = tasks.first, let lines = try? await session.api.taskLog(node: ct.node, upid: first.upid) {
                log("ct last task log: \(lines.suffix(3))")
            }
        }
        if let sys = try? await session.api.syslog(node: ct.node, lines: 50) {
            log("syslog lines: \(sys.count), last: \(sys.last ?? "-")")
        }
    }

    /// Deletes every leftover chili-test-* VM.
    static func cleanup(_ session: ServerSession) async {
        try? await session.reload()
        for vm in session.vms {
            await deleteVM(session, vm)   // only deletes chili-test-* (checked against the config)
        }
    }

    /// Shows the wizard with made-up inventory (no login, no Keychain) to check its layout.
    static func previewWizard(app: AppModel, recommended: Bool, os: VMDraft.OS) -> NSWindow {
        let profile = ServerProfile(name: "Preview", host: "preview.invalid")
        let model = VMWizardModel(session: ServerSession(profile: profile, app: app))
        model.nodes = ["pve1"]
        model.diskStorages = [
            .init(storage: "local-lvm", type: "lvmthin", content: "images", avail: 151_636_672_512, total: nil, active: 1),
            .init(storage: "nas-iso", type: "nfs", content: "images,iso", avail: 288_513_327_104, total: nil, active: 1),
        ]
        model.isos = [.init(volid: "nas-iso:iso/Win11_24H2_English_x64.iso", size: nil),
                      .init(volid: "nas-iso:iso/virtio-win-0.1.266.iso", size: nil),
                      .init(volid: "nas-iso:iso/alpine-standard-3.22.0-x86_64.iso", size: nil)]
        model.bridges = [.init(iface: "vmbr0", type: "bridge", active: 1, comments: nil)]
        model.maxCores = 12
        model.maxMemoryMiB = 15_770
        model.draft.node = "pve1"
        model.draft.vmid = 106
        model.draft.os = os
        model.draft.diskStorage = "local-lvm"
        model.draft.efiStorage = "local-lvm"
        model.draft.bridge = "vmbr0"
        model.draft.virtioISO = "nas-iso:iso/virtio-win-0.1.266.iso"
        model.loading = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 680),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: VMWizardView(model: model, recommended: recommended))
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    static func previewWindow<V: View>(_ view: V, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    static func previewSession(app: AppModel) -> ServerSession {
        ServerSession(profile: ServerProfile(name: "Preview", host: "preview.invalid"), app: app)
    }

    static func previewContainerWizard(app: AppModel) -> NSWindow {
        let model = ContainerWizardModel(session: previewSession(app: app))
        model.nodes = ["pve1"]
        model.rootStorages = [.init(storage: "local-lvm", type: "lvmthin", content: "rootdir,images", avail: 151_636_672_512, total: nil, active: 1)]
        model.templateStorages = [.init(storage: "local", type: "dir", content: "vztmpl,iso", avail: 50_000_000_000, total: nil, active: 1)]
        model.templates = [.init(volid: "local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst", size: nil)]
        model.appliances = [.init(template: "alpine-3.22-default_20250617_amd64.tar.xz", headline: nil, os: "alpine", section: "system", version: nil),
                            .init(template: "ubuntu-24.04-standard_24.04-2_amd64.tar.zst", headline: nil, os: "ubuntu", section: "system", version: nil)]
        model.bridges = [.init(iface: "vmbr0", type: "bridge", active: 1, comments: nil)]
        model.maxCores = 12
        model.draft.node = "pve1"
        model.draft.vmid = 106
        model.draft.rootStorage = "local-lvm"
        model.draft.downloadStorage = "local"
        model.draft.bridge = "vmbr0"
        model.draft.template = "local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst"
        model.draft.ipv4 = .staticIP
        model.draft.vlanTag = 20
        model.loading = false
        return previewWindow(ContainerWizardView(model: model), size: NSSize(width: 640, height: 680))
    }

    static func previewLogs(app: AppModel) -> NSWindow {
        let now = Int(Date().timeIntervalSince1970)
        func t(_ type: String, _ ago: Int, _ dur: Int?, _ status: String?) -> ProxmoxClient.TaskEntry {
            .init(upid: "UPID:pve1:\(type):\(ago)", type: type, status: status, starttime: now - ago,
                  endtime: dur.map { now - ago + $0 }, user: "root@pam", node: "pve1")
        }
        let tasks = [t("vncproxy", 30, nil, nil), t("qmstart", 120, 3, "OK"), t("qmstart", 400, 2, "start failed: QEMU exited with code 1"),
                     t("vzdump", 86_400, 412, "OK"), t("qmshutdown", 90_000, 14, "OK"), t("qmcreate", 200_000, 5, "OK")]
        let log = ["kvm: warning: host doesn't support requested feature: CPUID[eax=01h].ECX.aes [bit 25]",
                   "kvm: Host doesn't support requested features", "TASK ERROR: start failed: QEMU exited with code 1"]
        let vm = ProxmoxVM(vmid: 100, name: "win11-desktop", node: "pve1", status: "running", type: "qemu", template: nil, maxmem: nil,
                           maxcpu: nil, uptime: nil, cpu: nil, mem: nil, maxdisk: nil, netin: nil, netout: nil, diskread: nil, diskwrite: nil)
        return previewWindow(VMLogsView(session: previewSession(app: app), vm: vm, preview: (tasks, log)),
                             size: NSSize(width: 980, height: 620))
    }

    static func previewSyslog(app: AppModel) -> NSWindow {
        let lines = (0..<40).map { i in "Nov 22 01:\(String(format: "%02d", i)):12 pve1 pvedaemon[1234]: <root@pam> successful auth for user 'root@pam'" }
            + ["Nov 22 01:41:00 pve1 kernel: warning: something odd", "Nov 22 01:41:02 pve1 pveproxy[999]: error: connection refused"]
        return previewWindow(NodeLogView(session: previewSession(app: app), node: "pve1", preview: lines),
                             size: NSSize(width: 980, height: 640))
    }

    /// spicetunnel:<vmid> — the Cloudflare Tunnel path without Cloudflare: an in-process WebSocket↔TCP
    /// bridge to the server's spiceproxy plays cloudflared, and a copy of the profile (in memory only)
    /// points spiceTunnelHost at it. Opens a running VM's console through it (never starts a VM).
    /// spicetunnel:<vmid>:access — also with a made-up Cloudflare Access service token (in memory only;
    /// Proxmox ignores the headers): checks that the API, the tunnel handshake and noVNC carry it.
    static func spiceTunnel(app: AppModel, real: ServerSession, vmid: String, access: Bool = false) async {
        let bridge = WebSocketBridge(targetHost: real.api.host, targetPort: 3128)
        guard let port = try? await bridge.start() else { return log("spicetunnel: bridge failed to start") }
        var profile = real.profile
        profile.spiceTunnelHost = "ws://localhost:\(port)/"
        if access { profile.accessClientId = "chili-debug.access" }
        let session = ServerSession(profile: profile, app: app, accessSecret: access ? "chili-debug-secret" : nil)
        log("spicetunnel: api headers=\(session.api.extraHeaders.keys.sorted())")
        session.login(secret: real.storedSecret ?? "")
        for _ in 0..<40 where session.state != .ready { try? await Task.sleep(nanoseconds: 500_000_000) }
        let vm = session.vms.first { String($0.vmid) == vmid }
        log("spicetunnel: state=\(session.state) vm=\(vm?.displayName ?? "-") running=\(vm?.isRunning ?? false) bridge port=\(port)")
        guard let vm, vm.isRunning else {
            return log("spicetunnel: running VMs: \(session.vms.filter { $0.isRunning && !$0.isContainer }.map { "\($0.vmid) \($0.displayName)" })")
        }
        session.connect(vm)
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        log("spicetunnel: websockets bridged=\(bridge.count) with access headers=\(bridge.withAccessHeaders) client streams=\(session.tunnel?.bridgedCount ?? 0) " +
            "tunnel error=\(session.tunnel?.lastError ?? "none") console=\(app.consoles.last.map { "\($0.state.rawValue)" } ?? "none")")
        if access {
            // Through the proxy; then Disconnect (closes it) and open it again: a new proxy.
            for round in 1...2 {
                session.openWebConsole(.vm(vm))
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let console = app.consoles.last else { log("spicetunnel: noVNC console=none"); break }
                log("spicetunnel: noVNC #\(round) console=\(console.state.rawValue) \(console.errorMessage ?? "")")
                await probeWeb(console, label: "novnc-\(round)")
                if round == 1 { app.close(console); try? await Task.sleep(nanoseconds: 2_000_000_000) }
            }
        }
        keep += [session, bridge]   // leave the console usable
    }
    private static var keep: [AnyObject] = []

    /// Logs what the web console page shows (noVNC's status line, its canvas, xterm.js) and, with
    /// CHILI_DEBUG_SNAPSHOT, saves the web view's own snapshot (the window snapshots leave it black).
    static func probeWeb(_ console: ConsoleSession, label: String) async {
        guard let web = console.debugWebView else { return log("\(label): not a web console") }
        let js = """
            (function() {
              var s = document.getElementById('noVNC_status');
              var c = document.querySelector('#noVNC_container canvas, canvas');
              return JSON.stringify({ url: location.href, title: document.title,
                status: s ? (s.className + ' | ' + s.textContent.trim()) : null,
                canvas: c ? (c.width + 'x' + c.height) : null,
                xterm: !!document.querySelector('.xterm'),
                login: !!document.querySelector('input[type=password]') });
            })()
            """
        let result: String = await withCheckedContinuation { cont in
            web.evaluateJavaScript(js) { value, error in
                cont.resume(returning: (value as? String) ?? "error: \(error?.localizedDescription ?? "-")")
            }
        }
        log("\(label): \(result)")
        guard let dir = ProcessInfo.processInfo.environment["CHILI_DEBUG_SNAPSHOT"] else { return }
        let image: NSImage? = await withCheckedContinuation { cont in
            web.takeSnapshot(with: nil) { image, _ in cont.resume(returning: image) }
        }
        if let tiff = image?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(label).png"))
        }
    }

    /// storagetest — live: uploads a generated chili-test-upload.iso (50 MB) with progress, cancels a second
    /// upload (600 MB) after 30 %, has Proxmox download a small ISO from a URL as chili-test-url.iso, then
    /// deletes every ISO on the node whose file name starts with chili-test- (and only those).
    /// Same steps as the Windows app's storagetest.
    static func storageTest(_ session: ServerSession) async {
        let prefix = "chili-test-"
        let m = session.storage
        await m.load()
        let stores = m.storages(for: StorageFiles.iso)
        log("storagetest: node=\(m.node) iso storages=\(stores.map { "\($0.storage) \($0.type ?? "?") free=\($0.avail ?? 0)" }) error=\(m.error ?? "none") cloudflare=\(m.behindCloudflare)")
        guard let store = stores.first(where: { $0.storage == "local" }) ?? stores.first else { return }

        func follow(_ name: String, during: ((Transfer) -> Void)? = nil) async -> Transfer? {
            guard let t = m.transfers.first(where: { $0.name == name }) else { log("storagetest: \(name) did not start"); return nil }
            var last = Date.distantPast
            while t.isActive {
                if Date().timeIntervalSince(last) > 1 { log("storagetest: \(name) \(t.phase) \(t.detail)"); last = Date() }
                during?(t)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            log("storagetest: \(name) → \(t.phase) \(t.error ?? "")")
            return t
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chili-storagetest")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func makeFile(_ name: String, mb: Int) -> URL {
            let url = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            if let h = try? FileHandle(forWritingTo: url) {
                var block = Data(count: 1 << 20)
                for _ in 0..<mb {
                    block.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
                    h.write(block)
                }
                try? h.close()
            }
            return url
        }
        func mine() -> [ProxmoxClient.StorageItem] {
            stores.flatMap { m.files(StorageFiles.iso, on: $0.storage) }.filter { $0.fileName.hasPrefix(prefix) }
        }

        let small = makeFile(prefix + "upload.iso", mb: 50)
        let started = Date()
        m.upload(file: small, storage: store.storage, content: StorageFiles.iso, fileName: prefix + "upload.iso")
        _ = await follow(prefix + "upload.iso")
        log("storagetest: 50 MB upload took \(String(format: "%.1f", Date().timeIntervalSince(started))) s")

        let big = makeFile(prefix + "cancel.iso", mb: 600)
        m.upload(file: big, storage: store.storage, content: StorageFiles.iso, fileName: prefix + "cancel.iso")
        _ = await follow(prefix + "cancel.iso") { t in
            if (t.fraction ?? 0) > 0.3 && t.phase == .sending { m.cancel(t) }
        }

        let url = ProcessInfo.processInfo.environment["CHILI_DEBUG_ISO_URL"] ?? "https://boot.netboot.xyz/ipxe/netboot.xyz.iso"
        do {
            let node = m.node
            let meta = try await session.withLogin { try await session.api.urlMetadata(node: node, url: url) }
            log("storagetest: metadata \(url): name=\(meta.filename ?? "-") size=\(meta.size ?? -1) type=\(meta.mimetype ?? "-")")
            try await m.downloadURL(url, storage: store.storage, content: StorageFiles.iso, fileName: prefix + "url.iso",
                                    size: meta.size, checksum: nil, algorithm: nil, verifyCertificates: true)
            _ = await follow(prefix + "url.iso")
        } catch {
            log("storagetest: url download FAILED \(error.localizedDescription)")
        }

        await m.load()
        log("storagetest: on the server: \(mine().map { "\($0.volid) \($0.size ?? 0)" })")
        try? FileManager.default.removeItem(at: dir)
        for f in mine() {
            do { try await m.delete(f); log("storagetest: deleted \(f.volid)") }
            catch { log("storagetest: deleting \(f.volid) FAILED \(error.localizedDescription)") }
        }
        await m.load()
        log("storagetest: done, chili-test files left: \(mine().count)")
    }

    /// accesscheck — offline: how answers from a login page in front of Proxmox are classified.
    static func accessCheck() {
        let url = URL(string: "https://pve.example.com:8006/api2/json/version")!
        func check(_ name: String, _ status: Int, _ headers: [String: String], _ body: String, token: Bool) {
            let client = ProxmoxClient(host: "pve.example.com", port: 8006)
            if token { client.extraHeaders = ["CF-Access-Client-Id": "x", "CF-Access-Client-Secret": "y"] }
            let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            let data = Data(body.utf8)
            let web = ProxmoxClient.isWebPage(r, data)
            log("accesscheck \(name): webPage=\(web)" + (web ? " → \(client.webPageError(r, data).localizedDescription)" : ""))
        }
        check("api json", 200, ["Content-Type": "application/json"], #"{"data":{"version":"9.0"}}"#, token: false)
        check("api 401", 401, ["Content-Type": "application/json"], #"{"data":null}"#, token: false)
        check("access redirect", 302, ["Location": "https://team.cloudflareaccess.com/cdn-cgi/access/login/pve.example.com"], "", token: false)
        check("access 403 with token", 403, ["Content-Type": "text/html", "cf-access-domain": "pve.example.com"],
              "<html><title>Forbidden</title>AccessLogo</html>", token: true)
        check("other login page", 200, ["Content-Type": "text/html"], "<!DOCTYPE html><html>Authelia</html>", token: false)
    }
}

/// Debug only: a WebSocket server that pipes each connection to a TCP target (what cloudflared does
/// on the server side of a tunnel).
final class WebSocketBridge {
    private let target: NWEndpoint
    private let queue = DispatchQueue(label: "chili.debug.bridge")
    private var listener: NWListener?
    private(set) var count = 0
    /// Handshakes that carried CF-Access-Client-Id and CF-Access-Client-Secret.
    private(set) var withAccessHeaders = 0

    init(targetHost: String, targetPort: UInt16) {
        target = .hostPort(host: NWEndpoint.Host(targetHost), port: NWEndpoint.Port(rawValue: targetPort)!)
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.setClientRequestHandler(queue) { [weak self] _, headers in
            let names = Set(headers.map { $0.name.lowercased() })
            if names.isSuperset(of: ["cf-access-client-id", "cf-access-client-secret"]) { self?.withAccessHeaders += 1 }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let l = try NWListener(using: params)
        listener = l
        l.newConnectionHandler = { [weak self] c in self?.bridge(c) }
        return try await withCheckedThrowingContinuation { cont in
            var done = false
            l.stateUpdateHandler = { state in
                guard !done else { return }
                if case .ready = state { done = true; cont.resume(returning: l.port?.rawValue ?? 0) }
                if case .failed(let e) = state { done = true; cont.resume(throwing: e) }
            }
            l.start(queue: queue)
        }
    }

    private func bridge(_ client: NWConnection) {
        let tcp = NWConnection(to: target, using: .tcp)
        count += 1
        func close() { client.cancel(); tcp.cancel() }
        func up() {
            client.receiveMessage { data, _, _, error in
                guard error == nil, let data else { return close() }
                tcp.send(content: data, completion: .contentProcessed { e in e == nil ? up() : close() })
            }
        }
        func down() {
            tcp.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                if let data, !data.isEmpty {
                    let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
                    let ctx = NWConnection.ContentContext(identifier: "bin", metadata: [meta])
                    client.send(content: data, contentContext: ctx, isComplete: true,
                                completion: .contentProcessed { e in e == nil && !done ? down() : close() })
                } else if done || error != nil { close() } else { down() }
            }
        }
        client.start(queue: queue)
        tcp.start(queue: queue)
        up()
        down()
    }
}
