import AppKit
import Foundation

struct SessionLogRow: Equatable {
    var absoluteRow: Int
    var isWrapped: Bool
    var text: String
}

struct SessionLogEdit: Equatable {
    var removePartialBytes: Int
    var append: String
}

enum SessionLogTimestamp {
    /// Default line prefix: `[yyyy-MM-dd HH:mm:ss.SSS]`.
    static let format = "yyyy-MM-dd HH:mm:ss.SSS"

    static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return "[\(formatter.string(from: date))]"
    }
}

/// Turns terminal rows into a growing plain-text log.
///
/// Lines above the cursor are committed. The cursor line, and any real text
/// still below it, stays at the end of the file so later updates can replace
/// that tail instead of appending a second copy. Each logical line is prefixed
/// with the time it first appeared.
struct SessionLogAssembler {
    private let now: () -> Date
    private let formatter: DateFormatter
    private var nextRow = 0
    private var partial = ""
    private var stamps: [Int: String] = [:]

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = SessionLogTimestamp.format
        self.formatter = formatter
    }

    mutating func ingest(rows: [SessionLogRow], cursorRow: Int, flush: Bool) -> SessionLogEdit {
        let ordered = rows.sorted { $0.absoluteRow < $1.absoluteRow }
        if nextRow > 0, let maxRow = ordered.map(\.absoluteRow).max(), maxRow < nextRow {
            return reset(rows: ordered, cursorRow: cursorRow, flush: flush)
        }
        if let continued = commitScrolledAwayPartial(rows: ordered, cursorRow: cursorRow, flush: flush) {
            return continued
        }

        let pending = ordered.filter { $0.absoluteRow >= nextRow }
        var lines = group(significant(pending, cursorRow: cursorRow))
        if flush, let last = lines.last, last.text.isEmpty, last.contains(cursorRow) {
            lines.removeLast()
        }
        let completeCount = flushedCount(lines, cursorRow: cursorRow, pending: pending, flush: flush)
        let completeLines = Array(lines.prefix(completeCount))
        let partialLines = Array(lines.dropFirst(completeCount))
        let completeText = render(completeLines)
        let newPartial = render(partialLines)
        if completeLines.isEmpty, newPartial == partial {
            return SessionLogEdit(removePartialBytes: 0, append: "")
        }

        var body = ""
        if let last = completeLines.last {
            body += completeText
            body += "\n"
            for line in completeLines {
                stamps[line.firstRow] = nil
            }
            nextRow = last.lastRow + 1
        }
        body += newPartial
        let removal = partial.utf8.count
        partial = newPartial
        return SessionLogEdit(removePartialBytes: removal, append: body)
    }

    private mutating func reset(rows: [SessionLogRow], cursorRow: Int, flush: Bool) -> SessionLogEdit {
        var append = ""
        if !partial.isEmpty {
            append += "\n"
        }
        append += "\n\(makeStamp()) --- 终端已重置 ---\n"
        partial = ""
        stamps = [:]
        nextRow = 0
        let nested = ingest(rows: rows, cursorRow: cursorRow, flush: flush)
        return SessionLogEdit(removePartialBytes: 0, append: append + nested.append)
    }

    private mutating func render(_ lines: [Line]) -> String {
        var rendered: [String] = []
        rendered.reserveCapacity(lines.count)
        for line in lines {
            rendered.append("\(stamp(for: line.firstRow)) \(line.text)")
        }
        return rendered.joined(separator: "\n")
    }

    private mutating func stamp(for row: Int) -> String {
        if let existing = stamps[row] {
            return existing
        }
        let value = makeStamp()
        stamps[row] = value
        return value
    }

    private func makeStamp() -> String {
        "[\(formatter.string(from: now()))]"
    }

    /// A partial line that scrolled out of the retained buffer is finished in place.
    private mutating func commitScrolledAwayPartial(
        rows: [SessionLogRow],
        cursorRow: Int,
        flush: Bool
    ) -> SessionLogEdit? {
        guard !partial.isEmpty, !rows.contains(where: { $0.absoluteRow == nextRow }) else { return nil }
        guard let resumed = rows.first(where: { $0.absoluteRow > nextRow }) else { return nil }
        partial = ""
        stamps = [:]
        nextRow = resumed.absoluteRow
        let nested = ingest(rows: rows, cursorRow: cursorRow, flush: flush)
        return SessionLogEdit(removePartialBytes: 0, append: "\n" + nested.append)
    }

    private func flushedCount(
        _ lines: [Line],
        cursorRow: Int,
        pending: [SessionLogRow],
        flush: Bool
    ) -> Int {
        if flush {
            guard let last = lines.last, last.text.isEmpty, last.contains(cursorRow) else {
                return lines.count
            }
            return lines.count - 1
        }
        if let index = lines.firstIndex(where: { $0.contains(cursorRow) }) { return index }
        if let first = pending.first?.absoluteRow, cursorRow < first { return 0 }
        return lines.count
    }

    /// Drops the blank rows a terminal keeps below the cursor on an empty screen.
    private func significant(_ rows: [SessionLogRow], cursorRow: Int) -> [SessionLogRow] {
        guard let last = rows.indices.reversed().first(where: { index in
            let row = rows[index]
            return row.absoluteRow <= cursorRow || row.isWrapped || !row.text.isEmpty
        }) else {
            return []
        }
        return Array(rows[...last])
    }

    private func group(_ rows: [SessionLogRow]) -> [Line] {
        var lines: [Line] = []
        for row in rows {
            if row.isWrapped, !lines.isEmpty {
                lines[lines.count - 1].rows.append(row)
            } else {
                lines.append(Line(rows: [row]))
            }
        }
        return lines
    }

    private struct Line {
        var rows: [SessionLogRow]
        var text: String { rows.map(\.text).joined() }
        var firstRow: Int { rows[0].absoluteRow }
        var lastRow: Int { rows[rows.count - 1].absoluteRow }

        func contains(_ row: Int) -> Bool {
            rows.contains { $0.absoluteRow == row }
        }
    }
}

enum SessionLogDirectory {
    static var url: URL {
        if let override = ProcessInfo.processInfo.environment["MOBAXTERM_LOGS_PATH"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MobaXTerm/Logs", isDirectory: true)
    }

    static func open() {
        let directory = url
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}

final class SessionLog {
    let fileURL: URL
    private var assembler: SessionLogAssembler
    private let handle: FileHandle

    init(
        directory: URL,
        sessionName: String,
        date: Date = Date(),
        now: @escaping () -> Date = Date.init,
        fileManager: FileManager = .default
    ) throws {
        assembler = SessionLogAssembler(now: now)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = Self.uniqueFileURL(directory: directory, sessionName: sessionName, date: date, fileManager: fileManager)
        fileManager.createFile(atPath: fileURL.path, contents: nil)
        handle = try FileHandle(forWritingTo: fileURL)
        try handle.write(contentsOf: Data(Self.header(sessionName: sessionName, date: date).utf8))
    }

    func record(rows: [SessionLogRow], cursorRow: Int, flush: Bool) {
        let edit = assembler.ingest(rows: rows, cursorRow: cursorRow, flush: flush)
        guard edit.removePartialBytes > 0 || !edit.append.isEmpty else { return }
        do {
            let end = try handle.seekToEnd()
            if edit.removePartialBytes > 0 {
                let remove = UInt64(edit.removePartialBytes)
                try handle.truncate(atOffset: end >= remove ? end - remove : 0)
            }
            if !edit.append.isEmpty {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(edit.append.utf8))
            }
        } catch {
            return
        }
    }

    func close() {
        try? handle.synchronize()
        try? handle.close()
    }

    static func header(sessionName: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return "# \(sanitize(sessionName)) · \(formatter.string(from: date))\n"
    }

    static func fileName(sessionName: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        var name = sanitize(sessionName)
        if name.count > 80 {
            name = String(name.prefix(80))
        }
        return "\(formatter.string(from: date)) \(name).log"
    }

    static func sanitize(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        let cleaned = String(trimmed.unicodeScalars.map { scalar in
            forbidden.contains(scalar) ? "_" : Character(scalar)
        })
        return cleaned.isEmpty ? "会话" : cleaned
    }

    private static func uniqueFileURL(
        directory: URL,
        sessionName: String,
        date: Date,
        fileManager: FileManager
    ) -> URL {
        let preferred = directory.appendingPathComponent(fileName(sessionName: sessionName, date: date))
        if !fileManager.fileExists(atPath: preferred.path) {
            return preferred
        }
        let stem = preferred.deletingPathExtension().lastPathComponent
        var index = 2
        while true {
            let candidate = directory.appendingPathComponent("\(stem) \(index).log")
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }
}
