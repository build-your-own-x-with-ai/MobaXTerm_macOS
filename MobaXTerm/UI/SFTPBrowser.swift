import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SFTPBrowserModel: ObservableObject {
    @Published var path = ""
    @Published var entries: [SFTPEntry] = []
    @Published var busy = false
    @Published var error: String?
    @Published var progress: SFTPProgress?

    private var settings = SSHSettings()
    private var generation = 0
    private var promises: [SFTPFilePromise] = []
    @Published private(set) var externalTransfers = 0
    private var lastUpload: (key: String, at: Date)?

    func load(_ settings: SSHSettings) async {
        self.settings = settings
        path = "."
        entries = []
        await refresh()
    }

    func refresh() async {
        await listing(commands: ["cd \(SFTPCommand.quote(path.isEmpty ? "." : path))", "pwd", "ls -l"])
    }

    func enter(_ entry: SFTPEntry) async {
        guard entry.isDirectory else { return }
        await listing(commands: ["cd \(SFTPCommand.quote(SFTPCommand.join(directory: path, name: entry.name)))", "pwd", "ls -l"])
    }

    func goUp() async {
        await listing(commands: ["cd \(SFTPCommand.quote(path.isEmpty ? "." : path))", "cd ..", "pwd", "ls -l"])
    }

    func makeDirectory(_ name: String) async {
        let folder = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folder.isEmpty else { return }
        await mutate([
            "cd \(SFTPCommand.quote(path))",
            "mkdir \(SFTPCommand.quote(folder))"
        ])
    }

    func remove(_ entry: SFTPEntry) async {
        let command = entry.isDirectory ? "rmdir" : "rm"
        await mutate([
            "cd \(SFTPCommand.quote(path))",
            "\(command) \(SFTPCommand.quote(entry.name))"
        ])
    }

    func upload(_ urls: [URL], into directoryName: String? = nil) async {
        let key = (directoryName ?? "") + "\n" + urls.map(\.path).sorted().joined(separator: "\n")
        let now = Date()
        if let lastUpload, lastUpload.key == key, now.timeIntervalSince(lastUpload.at) < 0.5 {
            return
        }
        lastUpload = (key, now)
        let directory = directoryName.map { SFTPCommand.join(directory: path, name: $0) } ?? path
        let accessible = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { accessible.forEach { $0.stopAccessingSecurityScopedResource() } }
        let commands = SFTPCommand.uploadCommands(directory: directory, urls: urls)
        guard !commands.isEmpty else {
            error = "没有可上传的文件"
            return
        }
        let name = urls.count == 1
            ? urls[0].lastPathComponent
            : "\(urls[0].lastPathComponent) 等 \(urls.count) 项"
        progress = SFTPProgress(name: name, uploading: true, fraction: nil, detail: "")
        defer { progress = nil }
        await mutate(commands)
    }

    func download(_ entry: SFTPEntry, to directory: URL) async {
        let destination = directory.appendingPathComponent(entry.name)
        progress = SFTPProgress(name: entry.name, uploading: false, fraction: nil, detail: "")
        defer { progress = nil }
        await mutate(SFTPCommand.downloadCommands(
            directory: path,
            name: entry.name,
            isDirectory: entry.isDirectory,
            destination: destination.path
        ))
    }

    func filePromise(for entry: SFTPEntry) -> NSFilePromiseProvider {
        let promise = SFTPFilePromise(
            name: entry.name,
            isDirectory: entry.isDirectory,
            directory: path,
            settings: settings
        )
        promise.onStart = { [weak self] in
            self?.externalTransfers += 1
            self?.progress = SFTPProgress(name: entry.name, uploading: false, fraction: nil, detail: "")
        }
        promise.onProgress = { [weak self] progress in
            self?.progress = progress
        }
        promise.onFinish = { [weak self] failure in
            self?.externalTransfers = max(0, (self?.externalTransfers ?? 1) - 1)
            self?.progress = nil
            if let failure {
                self?.error = failure
            }
            self?.promises.removeAll { $0 === promise }
        }
        promises.append(promise)
        let type = entry.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        return NSFilePromiseProvider(fileType: type, delegate: promise)
    }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "上传"
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                await self?.upload(urls)
            }
        }
    }

    func chooseDownload(_ entry: SFTPEntry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "下载到这里"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await self?.download(entry, to: url)
            }
        }
    }

    private func mutate(_ commands: [String], reload: Bool = true) async {
        let text = await execute(commands)
        guard text != nil else { return }
        if reload {
            await refresh()
        }
    }

    private func listing(commands: [String]) async {
        guard let text = await execute(commands) else { return }
        if let directory = SFTPListing.workingDirectory(from: text) {
            path = directory
        }
        entries = SFTPListing.parse(text)
        let skipped = SFTPListing.unparsedLines(in: text)
        SFTPLog.line("列表 \(path) 解析出 \(entries.count) 项，未识别 \(skipped.count) 行")
        if entries.isEmpty, !skipped.isEmpty {
            error = "文件列表无法识别（\(skipped.count) 行）。原始输出在日志目录的 sftp.log"
        }
    }

    private func execute(_ commands: [String]) async -> String? {
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            error = "这个会话还没有主机"
            return nil
        }
        generation += 1
        let token = generation
        busy = true
        error = nil
        let settings = self.settings
        let result = await Task.detached { () -> Result<String, Error> in
            Result {
                try SFTPBatch.run(settings: settings, commands: commands) { progress in
                    Task { @MainActor in
                        guard token == self.generation else { return }
                        self.progress = progress
                    }
                }
            }
        }.value
        guard token == generation else { return nil }
        busy = false
        switch result {
        case let .success(text):
            return text
        case let .failure(error):
            self.error = error.localizedDescription
            return nil
        }
    }
}

struct SFTPBrowser: View {
    var settings: SSHSettings
    @EnvironmentObject private var appModel: AppModel
    @StateObject private var model = SFTPBrowserModel()
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var pendingDelete: SFTPEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { Task { await model.goUp() } } label: {
                    Image(systemName: "arrow.up")
                }
                .help("上级目录")
                .disabled(model.busy || model.path == "/")
                Text(model.path.isEmpty ? "SFTP" : model.path)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("sftp.path")
                Spacer(minLength: 4)
                Button { Task { await model.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新")
                .disabled(model.busy)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            HStack(spacing: 8) {
                Button("上传") { model.chooseUpload() }
                    .disabled(model.busy)
                Button("新建文件夹") {
                    folderName = ""
                    creatingFolder = true
                }
                .disabled(model.busy)
                if model.progress == nil, model.busy || model.externalTransfers > 0 {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
            if let error = model.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("sftp.error")
            }
            List(model.entries) { entry in
                SFTPRow(entry: entry, model: model, pendingDelete: $pendingDelete)
            }
            .accessibilityIdentifier("sftp.list")
            if let progress = model.progress {
                SFTPProgressBar(progress: progress)
            } else {
                Text("拖到这里上传，拖到访达即可下载。拖到文件夹上会传进该文件夹。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
        .frame(minWidth: 260, idealWidth: 300, maxWidth: 420)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay {
            SFTPDropCatcher { urls, directory in
                Task { await model.upload(urls, into: directory) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { appModel.fileBrowser = model }
        .onDisappear {
            if appModel.fileBrowser === model {
                appModel.fileBrowser = nil
            }
        }
        .task(id: settings) {
            await model.load(settings)
            let pending = appModel.takePendingUploads()
            if !pending.isEmpty {
                await model.upload(pending)
            }
        }
        .alert("新建文件夹", isPresented: $creatingFolder) {
            TextField("名称", text: $folderName)
            Button("创建") { Task { await model.makeDirectory(folderName) } }
            Button("取消", role: .cancel) {}
        }
        .alert("删除 \(pendingDelete?.name ?? "")？", isPresented: deletePresented) {
            Button("删除", role: .destructive) {
                guard let entry = pendingDelete else { return }
                Task { await model.remove(entry) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(pendingDelete?.isDirectory == true ? "只删除空文件夹。" : "这个操作不能撤销。")
        }
    }

    private var deletePresented: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }

}

private struct SFTPProgressBar: View {
    var progress: SFTPProgress

    private var percent: String {
        guard let fraction = progress.fraction else { return "准备" }
        return "\(Int((fraction * 100).rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(progress.uploading ? "上传" : "下载")
                    .font(.caption.weight(.semibold))
                Text(progress.name)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(percent)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color(red: 0.95, green: 0.78, blue: 0.35))
            }
            if let fraction = progress.fraction {
                ProgressView(value: min(1, max(0, fraction)))
                    .tint(Color(red: 0.95, green: 0.78, blue: 0.35))
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
            if !progress.detail.isEmpty {
                Text(progress.detail)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityIdentifier("sftp.progress")
    }
}

private struct SFTPRow: View {
    var entry: SFTPEntry
    var model: SFTPBrowserModel
    @Binding var pendingDelete: SFTPEntry?

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: entry.isDirectory ? "folder" : "doc")
                    .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if !entry.isDirectory {
                    Text(byteCount(entry.size))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .overlay {
                SFTPDragHandle(title: entry.name, isDirectory: entry.isDirectory) {
                    model.filePromise(for: entry)
                } onDoubleClick: {
                    if entry.isDirectory {
                        Task { await model.enter(entry) }
                    } else {
                        model.chooseDownload(entry)
                    }
                } onReceiveDrop: { urls in
                    Task { await model.upload(urls, into: entry.isDirectory ? entry.name : nil) }
                }
            }
            Button { model.chooseDownload(entry) } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .help("下载")
            Button { pendingDelete = entry } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("删除")
        }
        .padding(.vertical, 1)
    }

    private func byteCount(_ count: Int64) -> String {
        if count < 1024 { return "\(count) B" }
        let kilobytes = Double(count) / 1024
        if kilobytes < 1024 { return String(format: "%.1f KB", kilobytes) }
        return String(format: "%.1f MB", kilobytes / 1024)
    }
}

private struct SFTPDragHandle: NSViewRepresentable {
    var title: String
    var isDirectory: Bool
    var makeProvider: () -> NSFilePromiseProvider
    var onDoubleClick: () -> Void
    var onReceiveDrop: ([URL]) -> Void

    func makeNSView(context: Context) -> SFTPDragSourceView {
        SFTPDragSourceView()
    }

    func updateNSView(_ view: SFTPDragSourceView, context: Context) {
        view.title = title
        view.remoteName = title
        view.isDirectory = isDirectory
        view.makeProvider = makeProvider
        view.onDoubleClick = onDoubleClick
        view.onReceiveDrop = onReceiveDrop
    }
}

private struct SFTPDropCatcher: NSViewRepresentable {
    var onDrop: (_ urls: [URL], _ directory: String?) -> Void

    func makeNSView(context: Context) -> SFTPDropCatcherView {
        let view = SFTPDropCatcherView()
        view.onDrop = onDrop
        return view
    }

    func updateNSView(_ view: SFTPDropCatcherView, context: Context) {
        view.onDrop = onDrop
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SFTPDropCatcherView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

private func droppedFileURLs(from pasteboard: NSPasteboard) -> [URL] {
    let modern = pasteboard.readObjects(
        forClasses: [NSURL.self],
        options: [.urlReadingFileURLsOnly: true]
    ) as? [URL] ?? []
    if !modern.isEmpty {
        return modern
    }
    let legacy = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    guard let names = pasteboard.propertyList(forType: legacy) as? [String] else { return [] }
    return names.map { URL(fileURLWithPath: $0) }
}

private final class SFTPDragSourceView: NSView, NSDraggingSource {
    static let live = NSHashTable<SFTPDragSourceView>.weakObjects()

    var title = ""
    var remoteName = ""
    var isDirectory = false
    var makeProvider: (() -> NSFilePromiseProvider)?
    var onDoubleClick: () -> Void = {}
    var onReceiveDrop: (([URL]) -> Void)?
    var isDropTarget = false {
        didSet {
            layer?.backgroundColor = isDropTarget
                ? NSColor.controlAccentColor.withAlphaComponent(0.28).cgColor
                : nil
            layer?.cornerRadius = 4
        }
    }

    private var dragStarted = false
    private var downPoint: NSPoint = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType")])
        Self.live.add(self)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    override func mouseDown(with event: NSEvent) {
        dragStarted = false
        downPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard !dragStarted, hypot(point.x - downPoint.x, point.y - downPoint.y) > 4, let makeProvider else { return }
        dragStarted = true
        let item = NSDraggingItem(pasteboardWriter: makeProvider())
        item.setDraggingFrame(NSRect(x: 0, y: 0, width: max(bounds.width, 120), height: 22), contents: dragImage())
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if !dragStarted, event.clickCount >= 2 {
            onDoubleClick()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        operation(for: sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        operation(for: sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDropTarget = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = incomingFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        isDropTarget = false
        onReceiveDrop?(urls)
        return true
    }

    private func operation(for sender: NSDraggingInfo) -> NSDragOperation {
        let urls = incomingFileURLs(from: sender)
        isDropTarget = !urls.isEmpty && isDirectory
        return urls.isEmpty ? [] : .copy
    }

    private func incomingFileURLs(from sender: NSDraggingInfo) -> [URL] {
        if sender.draggingSource is SFTPDragSourceView { return [] }
        return droppedFileURLs(from: sender.draggingPasteboard)
    }

    private func dragImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 180, height: 22))
        image.lockFocus()
        NSString(string: title).draw(
            at: NSPoint(x: 4, y: 3),
            withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        )
        image.unlockFocus()
        return image
    }
}

private final class SFTPDropCatcherView: NSView {
    var onDrop: ((_ urls: [URL], _ directory: String?) -> Void)?
    private weak var highlighted: SFTPDragSourceView?
    private var showsBorder = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType")])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .leftMouseUp, .rightMouseUp, .otherMouseUp,
             .mouseMoved, .scrollWheel, .magnify, .swipe, .keyDown, .keyUp:
            return nil
        default:
            break
        }
        return droppedFileURLs(from: NSPasteboard(name: .drag)).isEmpty ? nil : self
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showsBorder else { return }
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2
        path.stroke()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateHighlight(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateHighlight(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        clearHighlight()
        showsBorder = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = incomingFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        let directory = highlighted?.isDirectory == true ? highlighted?.remoteName : nil
        clearHighlight()
        showsBorder = false
        onDrop?(urls, directory)
        return true
    }

    private func updateHighlight(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = incomingFileURLs(from: sender)
        guard !urls.isEmpty else {
            clearHighlight()
            showsBorder = false
            return []
        }
        showsBorder = true
        let point = sender.draggingLocation
        let match = SFTPDragSourceView.live.allObjects.first { source in
            source.window === window && source.bounds.contains(source.convert(point, from: nil))
        }
        if highlighted !== match {
            highlighted?.isDropTarget = false
            highlighted = match
            match?.isDropTarget = match?.isDirectory == true
        }
        return .copy
    }

    private func clearHighlight() {
        highlighted?.isDropTarget = false
        highlighted = nil
    }

    private func incomingFileURLs(from sender: NSDraggingInfo) -> [URL] {
        if sender.draggingSource is SFTPDragSourceView { return [] }
        return droppedFileURLs(from: sender.draggingPasteboard)
    }
}

private final class SFTPFilePromise: NSObject, NSFilePromiseProviderDelegate {
    let name: String
    let isDirectory: Bool
    let directory: String
    let settings: SSHSettings
    var onStart: (() -> Void)?
    var onProgress: ((SFTPProgress) -> Void)?
    var onFinish: ((String?) -> Void)?

    init(name: String, isDirectory: Bool, directory: String, settings: SSHSettings) {
        self.name = name
        self.isDirectory = isDirectory
        self.directory = directory
        self.settings = settings
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let commands = SFTPCommand.downloadCommands(
            directory: directory,
            name: name,
            isDirectory: isDirectory,
            destination: url.path
        )
        let settings = self.settings
        DispatchQueue.main.async { self.onStart?() }
        DispatchQueue.global(qos: .userInitiated).async {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            do {
                _ = try SFTPBatch.run(settings: settings, commands: commands) { progress in
                    DispatchQueue.main.async { self.onProgress?(progress) }
                }
                completionHandler(nil)
                DispatchQueue.main.async { self.onFinish?(nil) }
            } catch {
                completionHandler(error)
                DispatchQueue.main.async { self.onFinish?(error.localizedDescription) }
            }
        }
    }
}
