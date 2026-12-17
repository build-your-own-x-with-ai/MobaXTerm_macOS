import AppKit
import Foundation
import SwiftUI

struct TerminalTab: Identifiable, Equatable {
    let id: UUID
    var title: String
    var sessionID: UUID?
    var kind: SessionKind
    var statusText: String
    var ended: Bool
    var endMessage: String?
    var dtr: Bool
    var rts: Bool
    var transfer: ZmodemProgress? = nil
}

enum SidebarSelection: Hashable {
    case session(UUID)
    case port(String)
}

@MainActor
final class AppModel: ObservableObject {
    @Published var sessions: [Session] = []
    @Published var tabs: [TerminalTab] = []
    @Published var selectedTabID: UUID?
    @Published var livePorts: [SerialDevice] = []
    @Published var sidebarSelection: SidebarSelection?
    @Published var isPresentingEditor = false
    @Published var editorDraft = Session.makeSSH()
    @Published var editorError: String?
    @Published var alertMessage: String?
    @Published var showsFileBrowser = false
    @Published var macros: [Macro] = []
    @Published var isRecordingMacro = false
    @Published var isNamingMacro = false
    @Published var macroName = ""
    @Published var isPresentingCommand = false
    @Published var commandDraft = ""

    weak var fileBrowser: SFTPBrowserModel?
    private var pendingUploads: [URL] = []
    private var recordingBytes: [UInt8] = []
    private weak var recordingView: NSView?
    private var keyMonitor: Any?
    private var returnMonitor: Any?
    private var lastOpenedSession: (id: UUID, at: Date)?

    private let store: SessionStore
    private let macroStore: MacroStore
    private let portMonitor = SerialPortMonitor()
    private var controllers: [UUID: TerminalController] = [:]
    private var didStart = false

    init(store: SessionStore = SessionStore(fileURL: SessionStore.defaultURL), macroStore: MacroStore = MacroStore(fileURL: MacroStore.defaultURL)) {
        self.store = store
        self.macroStore = macroStore
    }

    var selectedTab: TerminalTab? {
        tabs.first { $0.id == selectedTabID }
    }

    var visibleControllers: [TerminalController] {
        tabs.compactMap { controllers[$0.id] }
    }

    var selectedSSHSettings: SSHSettings? {
        guard let tab = selectedTab, tab.kind == .ssh, !tab.ended, let id = tab.sessionID else { return nil }
        return sessions.first { $0.id == id }?.ssh
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        sessions = (try? store.load()) ?? []
        macros = (try? macroStore.load()) ?? []
        portMonitor.onChange = { [weak self] in
            Task { @MainActor in
                self?.refreshPorts()
            }
        }
        portMonitor.start()
        refreshPorts()
    }

    func refreshPorts() {
        livePorts = SerialPortMonitor.listPorts()
    }

    func open(_ session: Session) {
        if let lastOpenedSession,
           lastOpenedSession.id == session.id,
           Date().timeIntervalSince(lastOpenedSession.at) < 0.35 {
            return
        }
        lastOpenedSession = (session.id, Date())
        let tabID = UUID()
        let controller = TerminalController(id: tabID, session: session)
        controller.onTitle = { [weak self] title in
            self?.updateTab(tabID) { $0.title = title }
        }
        controller.onEnded = { [weak self] message in
            self?.updateTab(tabID) {
                $0.ended = true
                $0.endMessage = message
            }
        }
        controller.onModem = { [weak self] dtr, rts in
            self?.updateTab(tabID) {
                $0.dtr = dtr
                $0.rts = rts
            }
        }
        controller.onViewReplaced = { [weak self] in
            self?.objectWillChange.send()
        }
        controller.onTransferProgress = { [weak self] progress in
            self?.updateTab(tabID) {
                $0.transfer = progress
            }
        }
        controller.onNotice = { [weak self] message in
            self?.alertMessage = message
        }
        controllers[tabID] = controller
        tabs.append(TerminalTab(
            id: tabID,
            title: session.name,
            sessionID: session.id,
            kind: session.kind,
            statusText: session.statusText,
            ended: false,
            endMessage: nil,
            dtr: true,
            rts: true
        ))
        selectedTabID = tabID
    }

    func openLocalTerminal() {
        open(Session.makeLocal())
    }

    func openLogDirectory() {
        SessionLogDirectory.open()
    }

    func openPort(_ device: SerialDevice) {
        open(Session.makeSerial(path: device.path, name: device.name))
    }

    func openSidebarSelection() {
        switch sidebarSelection {
        case let .session(id):
            if let session = sessions.first(where: { $0.id == id }) {
                open(session)
            }
        case let .port(path):
            if let device = livePorts.first(where: { $0.path == path }) {
                openPort(device)
            }
        case nil:
            break
        }
    }

    var canConnect: Bool {
        if selectedTab?.ended == true { return true }
        return selectedTab == nil && sidebarSelection != nil
    }

    var canDisconnect: Bool {
        guard let tab = selectedTab else { return false }
        return !tab.ended
    }

    func connectSelected() {
        if selectedTab?.ended == true {
            reconnectSelected()
            return
        }
        guard selectedTab == nil else { return }
        openSidebarSelection()
    }

    func disconnectSelected() {
        guard let id = selectedTabID, canDisconnect else { return }
        controllers[id]?.disconnect()
    }

    func setReturnToReconnect(_ enabled: Bool) {
        if enabled {
            installReturnMonitor()
        } else {
            removeReturnMonitor()
        }
    }

    func closeTab(_ id: UUID) {
        controllers[id]?.stop()
        controllers[id] = nil
        tabs.removeAll { $0.id == id }
        if selectedTabID == id {
            selectedTabID = tabs.last?.id
        }
    }

    func closeSelectedTab() {
        guard let id = selectedTabID else { return }
        closeTab(id)
    }

    func reconnectSelected() {
        guard let id = selectedTabID else { return }
        updateTab(id) {
            $0.ended = false
            $0.endMessage = nil
        }
        controllers[id]?.reconnect()
    }

    func setDTR(_ enabled: Bool) {
        guard let id = selectedTabID else { return }
        updateTab(id) { $0.dtr = enabled }
        controllers[id]?.setDTR(enabled)
    }

    func setRTS(_ enabled: Bool) {
        guard let id = selectedTabID else { return }
        updateTab(id) { $0.rts = enabled }
        controllers[id]?.setRTS(enabled)
    }

    func sendDroppedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let id = selectedTabID,
           let tab = tabs.first(where: { $0.id == id }),
           tab.kind == .serial,
           !tab.ended {
            controllers[id]?.sendFiles(urls)
            return
        }
        guard selectedSSHSettings != nil else {
            alertMessage = "把文件拖到已连接的串口窗口"
            return
        }
        if showsFileBrowser, let fileBrowser {
            Task { await fileBrowser.upload(urls) }
            return
        }
        showsFileBrowser = true
        pendingUploads.append(contentsOf: urls)
    }

    func takePendingUploads() -> [URL] {
        let urls = pendingUploads
        pendingUploads = []
        return urls
    }

    func toggleMacroRecording() {
        if isRecordingMacro {
            stopMacroRecording()
            return
        }
        guard let controller = selectedController, selectedTab?.ended != true else {
            alertMessage = "先打开一个终端"
            return
        }
        recordingBytes = []
        recordingView = controller.view
        isRecordingMacro = true
        installKeyMonitor()
        let view = controller.view
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
        }
    }

    func saveMacro() {
        let trimmed = macroName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "宏 \(macros.count + 1)" : trimmed
        guard let payload = String(bytes: recordingBytes, encoding: .utf8), !payload.isEmpty else {
            recordingBytes = []
            alertMessage = "没有录到按键"
            return
        }
        macros.append(Macro(id: UUID(), name: name, payload: payload))
        recordingBytes = []
        persistMacros()
    }

    func discardMacroRecording() {
        recordingBytes = []
    }

    func deleteMacro(_ id: UUID) {
        macros.removeAll { $0.id == id }
        persistMacros()
    }

    func runMacro(_ macro: Macro) {
        sendToSelected(Array(macro.payload.utf8), emptyMessage: "这个宏是空的")
    }

    func runDraftCommand() {
        let command = commandDraft
        commandDraft = ""
        let payload = MacroEncoder.commandPayload(command)
        guard payload != "\r" else { return }
        sendToSelected(Array(payload.utf8), emptyMessage: "先填写命令")
    }

    private var selectedController: TerminalController? {
        guard let id = selectedTabID else { return nil }
        return controllers[id]
    }

    private func stopMacroRecording() {
        removeKeyMonitor()
        isRecordingMacro = false
        recordingView = nil
        guard !recordingBytes.isEmpty else {
            alertMessage = "没有录到按键"
            return
        }
        macroName = "宏 \(macros.count + 1)"
        isNamingMacro = true
    }

    private func installReturnMonitor() {
        guard returnMonitor == nil else { return }
        returnMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.returnShouldReconnect(event) else { return event }
            self.reconnectSelected()
            return nil
        }
    }

    private func removeReturnMonitor() {
        if let returnMonitor {
            NSEvent.removeMonitor(returnMonitor)
        }
        returnMonitor = nil
    }

    private func returnShouldReconnect(_ event: NSEvent) -> Bool {
        guard selectedTab?.ended == true else { return false }
        guard !isPresentingEditor, !isPresentingCommand, !isNamingMacro else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return false }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        guard isReturn else { return false }
        if let textView = event.window?.firstResponder as? NSTextView, textView.isFieldEditor {
            return false
        }
        return true
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.capture(event)
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    private func capture(_ event: NSEvent) {
        guard isRecordingMacro, let recordingView else { return }
        guard let responder = event.window?.firstResponder as? NSView else { return }
        guard responder === recordingView || responder.isDescendant(of: recordingView) else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keystroke = MacroKeystroke(
            keyCode: event.keyCode,
            characters: event.characters,
            unmodified: event.charactersIgnoringModifiers,
            command: flags.contains(.command),
            control: flags.contains(.control)
        )
        guard let bytes = MacroEncoder.bytes(for: keystroke) else { return }
        recordingBytes.append(contentsOf: bytes)
    }

    private func sendToSelected(_ bytes: [UInt8], emptyMessage: String) {
        guard !bytes.isEmpty else {
            alertMessage = emptyMessage
            return
        }
        guard let controller = selectedController, selectedTab?.ended != true else {
            alertMessage = "先打开一个终端"
            return
        }
        controller.send(bytes)
    }

    private func persistMacros() {
        do {
            try macroStore.save(macros)
        } catch {
            alertMessage = "无法保存宏：\(error.localizedDescription)"
        }
    }

    func beginNewSession(kind: SessionKind = .ssh) {
        switch kind {
        case .ssh:
            editorDraft = Session.makeSSH()
        case .serial:
            editorDraft = Session.makeSerial()
        case .local:
            editorDraft = Session.makeLocal()
        }
        editorError = nil
        isPresentingEditor = true
    }

    func beginEditing(_ session: Session) {
        editorDraft = session
        editorError = nil
        isPresentingEditor = true
    }

    func saveEditor() {
        var draft = editorDraft
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.name.isEmpty else {
            editorError = "请填写名称"
            return
        }
        switch draft.kind {
        case .ssh:
            guard var ssh = draft.ssh else { return }
            ssh.host = ssh.host.trimmingCharacters(in: .whitespacesAndNewlines)
            ssh.username = ssh.username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ssh.host.isEmpty else {
                editorError = "请填写主机"
                return
            }
            guard (1...65535).contains(ssh.port) else {
                editorError = "端口无效"
                return
            }
            draft.ssh = ssh
        case .serial:
            guard var serial = draft.serial else { return }
            serial.devicePath = serial.devicePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !serial.devicePath.isEmpty else {
                editorError = "请填写设备路径"
                return
            }
            guard serial.baudRate > 0 else {
                editorError = "波特率无效"
                return
            }
            draft.serial = serial
        case .local:
            if draft.local == nil {
                draft.local = LocalSettings()
            }
        }
        if let index = sessions.firstIndex(where: { $0.id == draft.id }) {
            sessions[index] = draft
        } else {
            sessions.append(draft)
        }
        persist()
        editorError = nil
        isPresentingEditor = false
    }

    func deleteSession(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        if case let .session(selected) = sidebarSelection, selected == id {
            sidebarSelection = nil
        }
        persist()
    }

    func ensureEditorSettings() {
        switch editorDraft.kind {
        case .ssh where editorDraft.ssh == nil:
            editorDraft.ssh = SSHSettings()
        case .serial where editorDraft.serial == nil:
            editorDraft.serial = SerialSettings()
        case .local where editorDraft.local == nil:
            editorDraft.local = LocalSettings()
        default:
            break
        }
    }

    func chooseIdentityFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        let sshDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: sshDirectory.path) {
            panel.directoryURL = sshDirectory
        }
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self?.editorDraft.ssh?.identityFile = url.path
            }
        }
    }

    private func persist() {
        do {
            try store.save(sessions)
        } catch {
            alertMessage = "无法保存会话：\(error.localizedDescription)"
        }
    }

    private func updateTab(_ id: UUID, _ change: (inout TerminalTab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        change(&tabs[index])
    }
}
