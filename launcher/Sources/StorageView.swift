import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The "ISO Images & Templates" window of a server: one per session, brought forward when opened again.
/// Closing it doesn't stop the transfers (they belong to `ServerSession.storage`).
@MainActor
final class StorageWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [ObjectIdentifier: StorageWindowController] = [:]

    /// Debug actions: what to show once the window is up.
    enum DebugStart { case templates, upload, url }

    @discardableResult
    static func show(_ session: ServerSession, debug: DebugStart? = nil) -> StorageWindowController {
        let key = ObjectIdentifier(session)
        let controller = open[key] ?? StorageWindowController(session: session, debug: debug)
        open[key] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    private let key: ObjectIdentifier

    private init(session: ServerSession, debug: DebugStart?) {
        key = ObjectIdentifier(session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = NSLocalizedString("ISO Images & Templates", comment: "") + " — " + session.profile.title
        window.contentMinSize = NSSize(width: 820, height: 520)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("ChiliStorageWindow")
        super.init(window: window)
        window.contentViewController = NSHostingController(rootView: StorageView(model: session.storage, session: session, debug: debug))
        window.setContentSize(NSSize(width: 980, height: 700))
        window.center()
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        Self.open[key] = nil
    }
}

struct StorageView: View {
    @ObservedObject var model: StorageModel
    let session: ServerSession
    var debug: StorageWindowController.DebugStart?

    @State private var tab = StorageFiles.iso
    @State private var filter = ""
    @State private var upload: UploadRequest?
    @State private var urlRequest: URLRequestSheet?
    @State private var pendingDelete: DeleteRequest?
    @State private var deleting: String?
    @State private var failure: AlertInfo?

    private var stores: [ProxmoxClient.Storage] { model.storages(for: tab) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = model.error {
                Text(verbatim: error).foregroundColor(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.bottom, 8)
            }
            if !model.transfers.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Transfers").font(.headline)
                    ForEach(model.transfers) { t in TransferRow(transfer: t, model: model) }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Card())
                .padding(.horizontal, 20).padding(.bottom, 10)
            }
            Divider()
            content
        }
        .frame(minWidth: 820, minHeight: 520)
        .task {
            await model.load()
            switch debug {
            case .templates: tab = StorageFiles.template
            case .upload: debugUpload()
            case .url: urlRequest = URLRequestSheet(content: tab, initialURL: Demo.isOn ? "https://releases.ubuntu.com/25.10/ubuntu-25.10-live-server-amd64.iso" : "")
            case nil: break
            }
        }
        .sheet(item: $upload) { r in
            UploadSheet(model: model, request: r) { upload = nil }
        }
        .background(EmptyView().sheet(item: $urlRequest) { r in
            URLSheet(model: model, session: session, request: r) { urlRequest = nil }
        })
        .background(EmptyView().alert(item: $failure) { f in
            Alert(title: Text(verbatim: f.title), message: Text(verbatim: f.message))
        })
        .background(EmptyView().alert(item: $pendingDelete) { d in
            var message = String(format: NSLocalizedString("%@ is permanently deleted from the storage %@.", comment: ""),
                                 d.item.fileName, d.item.storageName)
            if !d.users.isEmpty {
                message += "\n\n" + String(format: NSLocalizedString("Still in the CD/DVD drive of: %@. Those VMs won't start until the drive is emptied or changed in Proxmox.", comment: ""),
                                           d.users.joined(separator: ", "))
            }
            return Alert(title: Text(verbatim: String(format: NSLocalizedString("Delete %@?", comment: ""), d.item.fileName)),
                         message: Text(verbatim: message),
                         primaryButton: .destructive(Text(d.users.isEmpty ? "Delete" : "Delete Anyway")) { delete(d.item) },
                         secondaryButton: .cancel())
        })
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ISO Images & Templates").font(.title2.bold())
                    Text(verbatim: session.profile.title).foregroundColor(.secondary)
                }
                Spacer()
                if model.nodes.count > 1 {
                    Picker("Node", selection: Binding(get: { model.node }, set: { n in
                        guard n != model.node else { return }
                        model.node = n
                        Task { await model.load() }
                    })) {
                        ForEach(model.nodes, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .frame(width: 200)
                }
                Button { Task { await model.load() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh")
                    .disabled(model.loading)
            }
            HStack(spacing: 8) {
                Picker("", selection: $tab) {
                    Label("ISO Images", systemImage: "opticaldisc").tag(StorageFiles.iso)
                    Label("Container Templates", systemImage: "shippingbox").tag(StorageFiles.template)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button { urlRequest = URLRequestSheet(content: tab, initialURL: "") } label: {
                    Label("Download from URL…", systemImage: "link")
                }
                .help("Let Proxmox download a file from the internet")
                .disabled(stores.isEmpty)
                Button { pickFile() } label: { Label("Upload…", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.borderedProminent)
                    .help("Upload a file from this Mac to the server")
                    .disabled(stores.isEmpty)
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
    }

    // MARK: Lists

    @ViewBuilder private var content: some View {
        if !model.loaded {
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading…").foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if stores.isEmpty {
                        Text(tab == StorageFiles.iso
                             ? "No storage on this node accepts ISO images. In Proxmox, enable the content type “ISO image” on a storage (Datacenter → Storage)."
                             : "No storage on this node accepts container templates. In Proxmox, enable the content type “Container template” on a storage (Datacenter → Storage).")
                            .foregroundColor(.secondary).multilineTextAlignment(.center)
                            .frame(maxWidth: 560).frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                    ForEach(stores) { storageSection($0) }
                    if tab == StorageFiles.template && !model.appliances.isEmpty && !stores.isEmpty { catalogue }
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
            }
        }
    }

    private func storageSection(_ store: ProxmoxClient.Storage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive")
                Text(verbatim: store.storage).font(.headline)
                if let type = store.type { Text(verbatim: type).foregroundColor(.secondary) }
                Spacer()
                if let total = store.total, total > 0 {
                    let free = store.avail ?? 0
                    let used = 1 - Double(free) / Double(total)
                    ProgressView(value: used).frame(width: 140).tint(used > 0.9 ? .orange : nil)
                    Text(verbatim: String(format: NSLocalizedString("%@ free of %@", comment: ""), Fmt.bytes(free), Fmt.bytes(total)))
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            let list = model.files(tab, on: store.storage)
            VStack(spacing: 0) {
                if list.isEmpty {
                    Text(tab == StorageFiles.iso ? "No ISO images on this storage." : "No container templates on this storage.")
                        .foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                }
                ForEach(Array(list.enumerated()), id: \.element.volid) { i, file in
                    if i > 0 { Divider() }
                    fileRow(file)
                }
            }
            .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 4)
            .background(Card())
        }
    }

    private func fileRow(_ file: ProxmoxClient.StorageItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: tab == StorageFiles.iso ? "opticaldisc" : "shippingbox").foregroundColor(.secondary)
            Text(verbatim: file.fileName).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .help(file.volid)
            Spacer(minLength: 8)
            Text(verbatim: file.size.map { Fmt.bytes($0) } ?? "").foregroundColor(.secondary)
                .frame(width: 80, alignment: .trailing)
            Text(verbatim: file.ctime.map { Self.date.string(from: Date(timeIntervalSince1970: TimeInterval($0))) } ?? "")
                .foregroundColor(.secondary).frame(width: 140, alignment: .leading)
            if deleting == file.volid {
                ProgressView().controlSize(.small).frame(width: 28)
            } else {
                Button { askDelete(file) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete").frame(width: 28)
            }
        }
        .frame(minHeight: 34)
    }

    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private var catalogue: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Proxmox Template Catalogue").font(.headline)
                    Text("Ready-made system templates, downloaded by Proxmox from its own servers.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(width: 220)
            }
            let present = Set(model.storages(for: StorageFiles.template)
                .flatMap { model.files(StorageFiles.template, on: $0.storage) }.map { $0.fileName.lowercased() })
            let shown = model.appliances.filter {
                filter.isEmpty || $0.template.localizedCaseInsensitiveContains(filter)
                    || ($0.headline ?? "").localizedCaseInsensitiveContains(filter)
            }
            VStack(spacing: 0) {
                if shown.isEmpty {
                    Text("No templates match the filter.").foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                }
                ForEach(Array(shown.enumerated()), id: \.element.template) { i, a in
                    if i > 0 { Divider() }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: a.headline ?? a.template).lineLimit(1)
                            Text(verbatim: a.template).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        let downloading = model.transfers.contains { $0.isActive && $0.name == a.template }
                        if downloading || present.contains(a.template.lowercased()) {
                            Text(downloading ? "Downloading…" : "On the server").foregroundColor(.secondary).padding(.trailing, 10)
                        } else {
                            let targets = model.storages(for: StorageFiles.template)
                            if targets.count == 1 {
                                Button { downloadTemplate(a, targets[0].storage) } label: { Label("Download", systemImage: "arrow.down.circle") }
                            } else {
                                Menu {
                                    Section(header: Text("Save to:")) {
                                        ForEach(targets) { s in Button(Fmt.storageLabel(s)) { downloadTemplate(a, s.storage) } }
                                    }
                                } label: { Label("Download", systemImage: "arrow.down.circle") }
                                .fixedSize()
                            }
                        }
                    }
                    .frame(minHeight: 40)
                }
            }
            .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 4)
            .background(Card())
        }
        .padding(.top, 8)
    }

    // MARK: Actions

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let exts = tab == StorageFiles.iso ? ["iso", "img"] : ["gz", "xz", "zst"]
        panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            upload = UploadRequest(file: url, content: tab, temporary: false)
        }
    }

    /// Dev aid: the upload dialog for a made-up 5.6 GB file with a name to sanitise.
    private func debugUpload() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Win11_25H2 Italian (x64).iso")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: url) { try? h.truncate(atOffset: UInt64(5.6 * Double(1 << 30))); try? h.close() }
        upload = UploadRequest(file: url, content: tab, temporary: true)
    }

    private func downloadTemplate(_ a: ProxmoxClient.Appliance, _ storage: String) {
        Task {
            do { try await model.downloadTemplate(a, storage: storage) }
            catch { failure = AlertInfo(title: NSLocalizedString("The download could not start", comment: ""), message: error.localizedDescription) }
        }
    }

    private func askDelete(_ file: ProxmoxClient.StorageItem) {
        deleting = file.volid
        Task {
            let users = tab == StorageFiles.iso ? await model.users(of: file) : []
            deleting = nil
            pendingDelete = DeleteRequest(item: file, users: users)
        }
    }

    private func delete(_ file: ProxmoxClient.StorageItem) {
        deleting = file.volid
        Task {
            defer { deleting = nil }
            do { try await model.delete(file) }
            catch { failure = AlertInfo(title: NSLocalizedString("Something went wrong", comment: ""), message: error.localizedDescription) }
        }
    }
}

struct UploadRequest: Identifiable {
    let id = UUID()
    let file: URL
    let content: String
    /// A made-up file (debug action), deleted when the sheet closes.
    let temporary: Bool
}

struct URLRequestSheet: Identifiable {
    let id = UUID()
    let content: String
    let initialURL: String
}

private struct DeleteRequest: Identifiable {
    let item: ProxmoxClient.StorageItem
    let users: [String]
    var id: String { item.volid }
}

/// Rounded card background, like the grouped sections elsewhere in the app.
private struct Card: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
    }
}

/// One transfer: icon, name and target, progress bar, details, Cancel / Dismiss.
private struct TransferRow: View {
    @ObservedObject var transfer: Transfer
    let model: StorageModel

    var body: some View {
        let t = transfer
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).foregroundColor(color).frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    (Text(verbatim: t.name).fontWeight(.semibold)
                     + Text(verbatim: "  " + String(format: NSLocalizedString(t.kind == .upload ? "to %@" : "by Proxmox to %@", comment: ""), t.storage))
                        .foregroundColor(.secondary))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if t.phase == .sending, let f = t.fraction { Text(verbatim: Fmt.percent(f)).font(.caption).foregroundColor(.secondary) }
                }
                if t.phase == .saving || (t.isActive && t.fraction == nil) {
                    ProgressView().progressViewStyle(.linear)
                } else {
                    ProgressView(value: min(max(t.fraction ?? (t.phase == .done ? 1 : 0), 0), 1))
                        .tint(t.phase == .failed ? .red : t.phase == .cancelled ? .gray : nil)
                }
                Text(verbatim: t.detail).font(.caption).foregroundColor(t.phase == .failed ? .red : .secondary)
                    .lineLimit(4).textSelection(.enabled)
            }
            Button(t.isActive ? "Cancel" : "Dismiss") { t.isActive ? model.cancel(t) : model.dismiss(t) }
                .frame(minWidth: 90)
                .disabled(t.phase == .saving)
        }
    }

    private var icon: String {
        switch transfer.phase {
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "xmark.circle"
        default: return transfer.kind == .upload ? "arrow.up.circle" : "arrow.down.circle"
        }
    }

    private var color: Color {
        switch transfer.phase {
        case .done: return .green
        case .failed: return .red
        default: return .accentColor
        }
    }
}

// MARK: - Dialogs

/// Name, size and target storage, then the upload starts.
private struct UploadSheet: View {
    @ObservedObject var model: StorageModel
    let request: UploadRequest
    let close: () -> Void
    @State private var name = ""
    @State private var storage = ""
    @State private var size: Int64 = 0

    private var problem: String? {
        if let p = StorageFiles.nameProblem(name, content: request.content) { return p }
        if model.exists(request.content, on: storage, name: name) {
            return String(format: NSLocalizedString("A file named %@ is already on %@.", comment: ""), name, storage)
        }
        if let free = model.storages(for: request.content).first(where: { $0.storage == storage })?.avail, free < size {
            return String(format: NSLocalizedString("Not enough space on %@: %@ free.", comment: ""), storage, Fmt.bytes(free))
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.content == StorageFiles.iso ? "Upload ISO Image" : "Upload Container Template").font(.title2.bold())
            Grid2 {
                row("File name") { TextField("", text: $name).textFieldStyle(.roundedBorder).frame(width: 360) }
                row("Size") { Text(verbatim: Fmt.bytes(size)) }
                row("Storage") {
                    Picker("", selection: $storage) {
                        ForEach(model.storages(for: request.content)) { Text(verbatim: Fmt.storageLabel($0)).tag($0.storage) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            if model.behindCloudflare && size > StorageFiles.cloudflareBodyLimit {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Through Cloudflare").bold()
                        Text("This server is reached through Cloudflare, which refuses uploads over 100 MB. The upload will probably fail: use Download from URL, or connect to Proxmox directly.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
                .frame(width: 480)
            }
            if let problem { Text(verbatim: problem).foregroundColor(.red).fixedSize(horizontal: false, vertical: true).frame(width: 480, alignment: .leading) }
            HStack {
                Spacer()
                Button("Cancel") { done() }.keyboardShortcut(.cancelAction)
                Button("Upload") {
                    model.upload(file: request.file, storage: storage, content: request.content, fileName: name)
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            name = StorageFiles.sanitizedName(request.file.lastPathComponent)
            storage = model.defaultStorage(for: request.content) ?? ""
            size = (try? FileManager.default.attributesOfItem(atPath: request.file.path)[.size] as? NSNumber)?.int64Value ?? 0
        }
    }

    private func done() {
        if request.temporary { try? FileManager.default.removeItem(at: request.file) }
        close()
    }
}

/// Proxmox downloads a file from a URL: address, file name (filled in from the server's view of the
/// URL), storage, optional checksum.
private struct URLSheet: View {
    @ObservedObject var model: StorageModel
    let session: ServerSession
    let request: URLRequestSheet
    let close: () -> Void
    @State private var url = ""
    @State private var name = ""
    @State private var nameEdited = false
    @State private var storage = ""
    @State private var algorithm = ""
    @State private var checksum = ""
    @State private var verify = true
    @State private var size: Int64?
    @State private var info = ""
    @State private var lookup: Task<Void, Never>?
    @State private var starting = false
    @State private var startError: String?

    private var validURL: URL? {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https", u.host != nil else { return nil }
        return u
    }

    private var problem: String? {
        if validURL == nil { return NSLocalizedString("Enter the address of the file (http:// or https://).", comment: "") }
        if let p = StorageFiles.nameProblem(name, content: request.content) { return p }
        if model.exists(request.content, on: storage, name: name) {
            return String(format: NSLocalizedString("A file named %@ is already on %@.", comment: ""), name, storage)
        }
        if !algorithm.isEmpty && checksum.trimmingCharacters(in: .whitespaces).isEmpty {
            return NSLocalizedString("Enter the checksum, or choose None.", comment: "")
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Download from URL").font(.title2.bold())
            Grid2 {
                row("URL") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("https://…", text: $url).textFieldStyle(.roundedBorder).frame(width: 420)
                        if !info.isEmpty { Text(verbatim: info).font(.caption).foregroundColor(.secondary).frame(width: 420, alignment: .leading) }
                    }
                }
                row("File name") {
                    TextField("", text: Binding(get: { name }, set: { name = $0; nameEdited = true }))
                        .textFieldStyle(.roundedBorder).frame(width: 420)
                }
                row("Storage") {
                    Picker("", selection: $storage) {
                        ForEach(model.storages(for: request.content)) { Text(verbatim: Fmt.storageLabel($0)).tag($0.storage) }
                    }
                    .labelsHidden().fixedSize()
                }
                row("Checksum") {
                    Picker("", selection: $algorithm) {
                        Text("None").tag("")
                        Text(verbatim: "SHA-256").tag("sha256")
                        Text(verbatim: "SHA-512").tag("sha512")
                        Text(verbatim: "SHA-1").tag("sha1")
                        Text(verbatim: "MD5").tag("md5")
                    }
                    .labelsHidden().fixedSize()
                }
                row("Expected checksum") {
                    TextField("", text: $checksum).textFieldStyle(.roundedBorder).frame(width: 420).disabled(algorithm.isEmpty)
                }
                row("") { Toggle("Verify the site's TLS certificate", isOn: $verify) }
            }
            Text("Proxmox downloads the file itself, so it doesn't pass through this Mac. This needs the Sys.Modify permission on the server.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem { Text(verbatim: problem).foregroundColor(.secondary) }
            if let startError { Text(verbatim: startError).foregroundColor(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if starting { ProgressView().controlSize(.small) }
                Button("Cancel") { lookup?.cancel(); close() }.keyboardShortcut(.cancelAction)
                Button("Download") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || starting)
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear {
            storage = model.defaultStorage(for: request.content) ?? ""
            if !request.initialURL.isEmpty { url = request.initialURL }
        }
        .onChange(of: url) { _ in check() }
        .onChange(of: verify) { _ in check() }
    }

    /// Asks Proxmox what's at the address, after a pause in typing.
    private func check() {
        lookup?.cancel()
        size = nil
        info = ""
        guard let u = validURL else { return }
        let asked = url
        lookup = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            info = NSLocalizedString("Checking the address…", comment: "")
            do {
                let meta: ProxmoxClient.URLMetadata
                if Demo.isOn {
                    meta = .init(filename: u.lastPathComponent, size: 2_900_000_000, mimetype: nil)
                } else {
                    let node = model.node, verify = verify
                    meta = try await session.withLogin { try await session.api.urlMetadata(node: node, url: asked, verifyCertificates: verify) }
                }
                guard asked == url, !Task.isCancelled else { return }
                size = meta.size
                info = meta.size.map { String(format: NSLocalizedString("Size: %@", comment: ""), Fmt.bytes($0)) }
                    ?? NSLocalizedString("The server doesn't say how large the file is.", comment: "")
                if !nameEdited, let fn = meta.filename, !fn.isEmpty { name = StorageFiles.sanitizedName(fn) }
            } catch {
                if asked == url && !Task.isCancelled { size = nil; info = error.localizedDescription }
            }
        }
    }

    private func start() {
        lookup?.cancel()
        starting = true
        startError = nil
        Task {
            defer { starting = false }
            do {
                try await model.downloadURL(url.trimmingCharacters(in: .whitespaces), storage: storage, content: request.content,
                                            fileName: name, size: size,
                                            checksum: algorithm.isEmpty ? nil : checksum.trimmingCharacters(in: .whitespaces),
                                            algorithm: algorithm.isEmpty ? nil : algorithm, verifyCertificates: verify)
                close()
            } catch {
                startError = NSLocalizedString("The download could not start", comment: "") + ": " + error.localizedDescription
            }
        }
    }
}

/// Label column + field column (macOS 12 has no Grid).
private struct Grid2<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { VStack(alignment: .leading, spacing: 10) { content } }
}

private func row<V: View>(_ label: LocalizedStringKey, @ViewBuilder _ field: () -> V) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
        Text(label).frame(width: 130, alignment: .trailing)
        field()
    }
}
