import Foundation

enum SessionKind: String, Codable, CaseIterable, Identifiable {
    case ssh
    case serial
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ssh: return "SSH"
        case .serial: return "串口"
        case .local: return "本地"
        }
    }

    var symbolName: String {
        switch self {
        case .ssh: return "network"
        case .serial: return "cable.connector"
        case .local: return "terminal"
        }
    }
}

struct PortForward: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case local
        case remote
        case dynamic

        var id: String { rawValue }

        var title: String {
            switch self {
            case .local: return "本地"
            case .remote: return "远程"
            case .dynamic: return "动态"
            }
        }

        var flag: String {
            switch self {
            case .local: return "-L"
            case .remote: return "-R"
            case .dynamic: return "-D"
            }
        }
    }

    var id: UUID = UUID()
    var kind: Kind = .local
    var listenHost: String = "127.0.0.1"
    var listenPort: Int = 8080
    var targetHost: String = "127.0.0.1"
    var targetPort: Int = 80

    /// OpenSSH `-L` / `-R` / `-D` specification, or nil when the row is incomplete.
    var argument: String? {
        guard (1...65535).contains(listenPort) else { return nil }
        let listen = listenHost.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .dynamic:
            return listen.isEmpty ? String(listenPort) : "\(Self.bind(listen)):\(listenPort)"
        case .local, .remote:
            let target = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...65535).contains(targetPort), !target.isEmpty else { return nil }
            let source = listen.isEmpty ? String(listenPort) : "\(Self.bind(listen)):\(listenPort)"
            return "\(source):\(Self.bind(target)):\(targetPort)"
        }
    }

    private static func bind(_ host: String) -> String {
        host.contains(":") ? "[\(host)]" : host
    }
}

struct SSHSettings: Codable, Equatable {
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    var identityFile: String = ""
    var extraArguments: String = ""
    var remoteCommand: String = ""
    var forwardX11: Bool = false
    var forwards: [PortForward] = []

    private enum CodingKeys: String, CodingKey {
        case host, port, username, identityFile, extraArguments, remoteCommand, forwardX11, forwards
    }

    init(
        host: String = "",
        port: Int = 22,
        username: String = "",
        identityFile: String = "",
        extraArguments: String = "",
        remoteCommand: String = "",
        forwardX11: Bool = false,
        forwards: [PortForward] = []
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.identityFile = identityFile
        self.extraArguments = extraArguments
        self.remoteCommand = remoteCommand
        self.forwardX11 = forwardX11
        self.forwards = forwards
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        identityFile = try container.decodeIfPresent(String.self, forKey: .identityFile) ?? ""
        extraArguments = try container.decodeIfPresent(String.self, forKey: .extraArguments) ?? ""
        remoteCommand = try container.decodeIfPresent(String.self, forKey: .remoteCommand) ?? ""
        forwardX11 = try container.decodeIfPresent(Bool.self, forKey: .forwardX11) ?? false
        forwards = try container.decodeIfPresent([PortForward].self, forKey: .forwards) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(host, forKey: .host)
        try container.encode(port, forKey: .port)
        try container.encode(username, forKey: .username)
        try container.encode(identityFile, forKey: .identityFile)
        try container.encode(extraArguments, forKey: .extraArguments)
        try container.encode(remoteCommand, forKey: .remoteCommand)
        try container.encode(forwardX11, forKey: .forwardX11)
        try container.encode(forwards, forKey: .forwards)
    }
}

struct LocalSettings: Codable, Equatable {
    var executable: String = ""
    var arguments: String = "-l"

    var resolvedExecutable: String {
        let trimmed = executable.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty {
            return shell
        }
        return "/bin/zsh"
    }

    var resolvedArguments: [String] {
        SSHCommand.splitArguments(arguments)
    }
}

struct Session: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var kind: SessionKind
    var ssh: SSHSettings?
    var serial: SerialSettings?
    var local: LocalSettings?

    static func makeSSH() -> Session {
        Session(id: UUID(), name: "SSH 会话", kind: .ssh, ssh: SSHSettings(), serial: nil, local: nil)
    }

    static func makeSerial(path: String = "", name: String = "串口") -> Session {
        var settings = SerialSettings()
        settings.devicePath = path
        return Session(id: UUID(), name: name, kind: .serial, ssh: nil, serial: settings, local: nil)
    }

    static func makeLocal() -> Session {
        Session(id: UUID(), name: "本地终端", kind: .local, ssh: nil, serial: nil, local: LocalSettings())
    }

    var statusText: String {
        switch kind {
        case .ssh:
            let settings = ssh ?? SSHSettings()
            let user = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
            let target = user.isEmpty ? host : "\(user)@\(host)"
            return "\(target):\(settings.port)"
        case .serial:
            let settings = serial ?? SerialSettings()
            return "\(settings.devicePath) · \(settings.lineSummary)"
        case .local:
            return (local ?? LocalSettings()).resolvedExecutable
        }
    }
}
