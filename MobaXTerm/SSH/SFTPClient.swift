import Foundation
import os

struct SFTPEntry: Identifiable, Equatable {
    var name: String
    var isDirectory: Bool
    var size: Int64

    var id: String { name }
}

enum SFTPCommand {
    /// Arguments for `/usr/bin/sftp`. Port uses `-P`, and batch mode avoids a password prompt.
    static func arguments(for settings: SSHSettings) -> [String] {
        var args = ["-o", "BatchMode=yes"]
        if settings.port != 22 {
            args.append("-P")
            args.append(String(settings.port))
        }
        let identity = settings.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !identity.isEmpty {
            args.append("-i")
            args.append(identity)
        }
        args.append(contentsOf: SSHCommand.splitArguments(settings.extraArguments))
        let user = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        args.append(user.isEmpty ? host : "\(user)@\(host)")
        return args
    }

    static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func join(directory: String, name: String) -> String {
        if directory == "/" {
            return "/\(name)"
        }
        if directory.hasSuffix("/") {
            return directory + name
        }
        return directory + "/" + name
    }

    static func uploadCommands(directory: String, urls: [URL]) -> [String] {
        var commands = ["cd \(quote(directory.isEmpty ? "." : directory))"]
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            let verb = isDirectory.boolValue ? "put -r" : "put"
            commands.append("\(verb) \(quote(url.path)) \(quote(url.lastPathComponent))")
        }
        return commands.count > 1 ? commands : []
    }

    static func downloadCommands(directory: String, name: String, isDirectory: Bool, destination: String) -> [String] {
        let verb = isDirectory ? "get -r" : "get"
        return [
            "cd \(quote(directory.isEmpty ? "." : directory))",
            "\(verb) \(quote(name)) \(quote(destination))"
        ]
    }
}

enum SFTPListing {
    static func parse(_ text: String) -> [SFTPEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            parseLine(String(line))
        }
    }

    static func workingDirectory(from text: String) -> String? {
        let prefix = "Remote working directory:"
        for line in text.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix(prefix) else { continue }
            let path = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if !path.isEmpty {
                return path
            }
        }
        return nil
    }

    private static func parseLine(_ line: String) -> SFTPEntry? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let match = trimmed.wholeMatch(of: listing) else { return nil }
        let kind = String(match.output.1)
        let size = Int64(match.output.2) ?? 0
        var name = String(match.output.3).trimmingCharacters(in: .whitespaces)
        if kind == "l", let arrow = name.range(of: " -> ") {
            name = String(name[..<arrow.lowerBound])
        }
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return SFTPEntry(name: name, isDirectory: kind == "d", size: size)
    }

    /// Lines that arrived from `ls` but did not match the long-listing pattern.
    static func unparsedLines(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if line.hasPrefix("Remote working directory:") || line.hasPrefix("sftp>") { return nil }
            if line.wholeMatch(of: /^total \d+$/) != nil { return nil }
            if parseLine(line) != nil { return nil }
            return line
        }
    }

    /// Link count may be `?` when the server omits it. Day may be space-padded (`Dec  9`).
    private static let listing = /^(\S)\S*\s+\S+\s+\S+\s+\S+\s+(\d+)\s+[A-Z][a-z]{2}\s+\d+\s+\S+\s+(.+)$/
}

struct SFTPProgress: Equatable, Sendable {
    var name: String
    var uploading: Bool
    var fraction: Double?
    var detail: String
}

struct SFTPProgressParser {
    private(set) var listing = ""
    private(set) var pending = ""
    private var uploading = true
    private var currentName = ""

    mutating func append(_ chunk: String) -> [SFTPProgress] {
        pending.append(chunk)
        pending = Self.normalize(pending)
        var updates: [SFTPProgress] = []
        while let index = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let separator = pending[index]
            let raw = String(pending[..<index])
            pending.removeSubrange(...index)
            if separator == "\r", pending.first == "\n" {
                pending.removeFirst()
                if let progress = consume(raw, meterOnly: false) {
                    updates.append(progress)
                }
            } else if separator == "\r" {
                if let progress = consume(raw, meterOnly: true) {
                    updates.append(progress)
                }
            } else if let progress = consume(raw, meterOnly: false) {
                updates.append(progress)
            }
        }
        return updates
    }

    /// Swift treats CRLF as one character, so a terminal's `\r\n` must become a plain line break before scanning.
    private static func normalize(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            result.append(character == "\r\n" ? "\n" : character)
        }
        return result
    }

    private mutating func consume(_ raw: String, meterOnly: Bool) -> SFTPProgress? {
        let line = Self.cleaned(raw)
        guard !line.isEmpty else { return nil }
        if var progress = Self.meter(line) {
            progress.uploading = uploading
            if !currentName.isEmpty {
                progress.name = currentName
            }
            return progress
        }
        if meterOnly {
            return nil
        }
        if let progress = Self.banner(line) {
            uploading = progress.uploading
            currentName = progress.name
            return progress
        }
        listing += line + "\n"
        return nil
    }

    private static func cleaned(_ raw: String) -> String {
        var text = ""
        for character in raw {
            if character == "\u{08}" {
                if !text.isEmpty { text.removeLast() }
            } else {
                text.append(character)
            }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func banner(_ line: String) -> SFTPProgress? {
        let prefixes = [("Uploading ", true), ("Resuming upload of ", true), ("Fetching ", false)]
        for (prefix, uploading) in prefixes where line.hasPrefix(prefix) {
            guard let split = line.range(of: " to ", options: .backwards) else { continue }
            let sourceStart = line.index(line.startIndex, offsetBy: prefix.count)
            guard sourceStart <= split.lowerBound else { continue }
            let source = String(line[sourceStart..<split.lowerBound])
            let name = (source as NSString).lastPathComponent
            guard !name.isEmpty else { continue }
            return SFTPProgress(name: name, uploading: uploading, fraction: nil, detail: "")
        }
        return nil
    }

    private static func meter(_ line: String) -> SFTPProgress? {
        guard let match = line.wholeMatch(of: meterPattern) else { return nil }
        let name = String(match.output.1).trimmingCharacters(in: .whitespaces)
        guard let percent = Int(match.output.2), (0...100).contains(percent), !name.isEmpty else { return nil }
        let size = String(match.output.3)
        let rate = String(match.output.4)
        var detail = "\(size) · \(rate)/s"
        if let tail = match.output.5 {
            let note = String(tail).trimmingCharacters(in: .whitespaces)
            if note.localizedCaseInsensitiveContains("stalled") {
                detail += " · 已暂停"
            } else if !note.isEmpty {
                detail += " · \(note)"
            }
        }
        return SFTPProgress(name: name, uploading: true, fraction: Double(percent) / 100, detail: detail)
    }

    private static let meterPattern = /^(.+?)\s+(\d{1,3})%\s+(\S+)\s+(\S+)\/s(?:\s+(.+))?$/
}

struct SFTPFailure: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

enum SFTPBatch {
    /// Runs sftp under `script` so the progress meter has a terminal to write to.
    static func run(
        settings: SSHSettings,
        commands: [String],
        onProgress: (@Sendable (SFTPProgress) -> Void)? = nil
    ) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "-e", "-F", "/dev/null", "/usr/bin/sftp", "-b", "-"]
            + SFTPCommand.arguments(for: settings)
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let lock = NSLock()
        var parser = SFTPProgressParser()
        var pendingBytes = Data()
        var rawStdout = ""
        var stderr = Data()
        var outputDone = false
        var errorDone = false
        let collected = DispatchGroup()
        collected.enter()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                let shouldLeave = lock.withLock { () -> Bool in
                    if outputDone { return false }
                    outputDone = true
                    return true
                }
                if shouldLeave { collected.leave() }
                return
            }
            let updates: [SFTPProgress] = lock.withLock {
                pendingBytes.append(data)
                guard let text = Self.takeUTF8(&pendingBytes) else { return [] }
                rawStdout += text
                return parser.append(text)
            }
            updates.forEach { onProgress?($0) }
        }
        collected.enter()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                let shouldLeave = lock.withLock { () -> Bool in
                    if errorDone { return false }
                    errorDone = true
                    return true
                }
                if shouldLeave { collected.leave() }
                return
            }
            lock.withLock { stderr.append(data) }
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            collected.leave()
            collected.leave()
            SFTPLog.line("无法启动 sftp: \(error.localizedDescription)")
            throw error
        }

        let script = commands.joined(separator: "\n") + "\nbye\n"
        input.fileHandleForWriting.write(Data(script.utf8))
        process.waitUntilExit()
        try? input.fileHandleForWriting.close()
        collected.wait()

        let outcome = lock.withLock { () -> (text: String, raw: String, pending: String, errorText: String) in
            if !pendingBytes.isEmpty, let tail = String(data: pendingBytes, encoding: .utf8) {
                rawStdout += tail
                pendingBytes.removeAll()
            }
            let errorText = String(data: stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (parser.listing, rawStdout, parser.pending, errorText)
        }
        let text = outcome.text
        let listingCommand = commands.contains { $0.hasPrefix("ls") }
        if process.terminationStatus != 0 || listingCommand {
            SFTPLog.batch(
                settings: settings,
                arguments: process.arguments ?? [],
                commands: commands,
                status: process.terminationStatus,
                stdout: outcome.raw,
                listing: text,
                pending: outcome.pending,
                stderr: outcome.errorText
            )
        }
        if process.terminationStatus != 0 {
            let fallback = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = !outcome.errorText.isEmpty ? outcome.errorText : fallback
            throw SFTPFailure(message: message.isEmpty ? "sftp 退出码 \(process.terminationStatus)" : message)
        }
        return text
    }

    private static func takeUTF8(_ data: inout Data) -> String? {
        var count = data.count
        while count > 0 && data.count - count <= 3 {
            if let text = String(data: data.prefix(count), encoding: .utf8) {
                data.removeFirst(count)
                return text
            }
            count -= 1
        }
        return nil
    }
}

enum SFTPLog {
    private static let logger = Logger(subsystem: "local.mobaxterm.macos", category: "SFTP")
    private static let fileLock = NSLock()

    static func line(_ message: String) {
        for row in message.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(row)
            print("[SFTP] \(text)")
            logger.notice("\(text, privacy: .public)")
        }
        append(message)
    }

    static func batch(
        settings: SSHSettings,
        arguments: [String],
        commands: [String],
        status: Int32,
        stdout: String,
        listing: String,
        pending: String,
        stderr: String
    ) {
        let user = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = user.isEmpty ? host : "\(user)@\(host)"
        var lines = [
            "---- \(target):\(settings.port) 退出码 \(status) ----",
            "参数: \(arguments.joined(separator: " "))",
            "命令: \(commands.joined(separator: " ; "))"
        ]
        if !stderr.isEmpty {
            lines.append("stderr:")
            lines.append(clip(stderr))
        }
        lines.append("stdout:")
        lines.append(stdout.isEmpty ? "(空)" : clip(stdout))
        if listing != stdout {
            lines.append("交给解析器的文本:")
            lines.append(listing.isEmpty ? "(空)" : clip(listing))
        }
        if !pending.isEmpty {
            lines.append("未换行的残留: \(pending)")
        }
        let skipped = SFTPListing.unparsedLines(in: listing)
        if !skipped.isEmpty {
            lines.append("未识别 \(skipped.count) 行:")
            lines.append(contentsOf: skipped.prefix(80))
            if skipped.count > 80 {
                lines.append("… 其余 \(skipped.count - 80) 行已省略")
            }
        }
        line(lines.joined(separator: "\n"))
    }

    private static func clip(_ text: String, limit: Int = 120) -> String {
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard rows.count > limit else { return text }
        return rows.prefix(limit).joined(separator: "\n") + "\n… 其余 \(rows.count - limit) 行已省略"
    }

    private static func append(_ message: String) {
        fileLock.lock()
        defer { fileLock.unlock() }
        let directory = SessionLogDirectory.url
        let url = directory.appendingPathComponent("sftp.log")
        let stamp = SessionLogTimestamp.string(from: Date())
        guard let data = "\(stamp) \(message)\n".data(using: .utf8) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 1_000_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url)
            }
        } catch {
            print("[SFTP] 写日志失败: \(error.localizedDescription)")
        }
    }
}
