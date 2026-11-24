import Foundation

struct Macro: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var payload: String
}

struct MacroKeystroke: Equatable {
    var keyCode: UInt16
    var characters: String?
    var unmodified: String?
    var command: Bool
    var control: Bool
}

enum MacroEncoder {
    static func bytes(for keystroke: MacroKeystroke) -> [UInt8]? {
        if keystroke.command {
            return nil
        }
        if keystroke.control, let byte = controlByte(keystroke.unmodified) {
            return [byte]
        }
        switch keystroke.keyCode {
        case 36, 76:
            return [0x0D]
        case 51:
            return [0x7F]
        case 48:
            return [0x09]
        case 53:
            return [0x1B]
        case 123:
            return [0x1B, 0x5B, 0x44]
        case 124:
            return [0x1B, 0x5B, 0x43]
        case 125:
            return [0x1B, 0x5B, 0x42]
        case 126:
            return [0x1B, 0x5B, 0x41]
        default:
            break
        }
        guard let characters = keystroke.characters, !characters.isEmpty else { return nil }
        if characters.unicodeScalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }) {
            return nil
        }
        return Array(characters.utf8)
    }

    static func commandPayload(_ command: String) -> String {
        if command.hasSuffix("\n") || command.hasSuffix("\r") {
            return command
        }
        return command + "\r"
    }

    private static func controlByte(_ unmodified: String?) -> UInt8? {
        guard let unmodified, unmodified.count == 1, let scalar = unmodified.uppercased().unicodeScalars.first else {
            return nil
        }
        let value = scalar.value
        guard (64...95).contains(value) else { return nil }
        return UInt8(value & 0x1F)
    }
}

struct MacroStore {
    let fileURL: URL

    static var defaultURL: URL {
        if let override = ProcessInfo.processInfo.environment["MOBAXTERM_MACROS_PATH"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MobaXTerm/macros.json")
    }

    func load() throws -> [Macro] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([Macro].self, from: data)
    }

    func save(_ macros: [Macro]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(macros)
        try data.write(to: fileURL, options: .atomic)
    }
}
