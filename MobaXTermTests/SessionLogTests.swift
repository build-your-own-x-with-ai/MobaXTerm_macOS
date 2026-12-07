import XCTest
@testable import MobaXTerm

final class SessionLogTests: XCTestCase {
    func testKeepsCursorLinePartialUntilItAdvances() {
        var assembler = SessionLogAssembler()
        var file = ""
        apply(assembler.ingest(rows: [
            row(0, "hello")
        ], cursorRow: 0, flush: false), to: &file)
        XCTAssertEqual(file, "hello")

        apply(assembler.ingest(rows: [
            row(0, "hello"),
            row(1, "world")
        ], cursorRow: 1, flush: false), to: &file)
        XCTAssertEqual(file, "hello\nworld")

        apply(assembler.ingest(rows: [
            row(0, "hello"),
            row(1, "world!")
        ], cursorRow: 1, flush: false), to: &file)
        XCTAssertEqual(file, "hello\nworld!")

        apply(assembler.ingest(rows: [
            row(0, "hello"),
            row(1, "world!"),
            row(2, "")
        ], cursorRow: 2, flush: true), to: &file)
        XCTAssertEqual(file, "hello\nworld!\n")
    }

    func testJoinsWrappedRowsAndDropsBlankScreenBelowCursor() {
        var assembler = SessionLogAssembler()
        let edit = assembler.ingest(rows: [
            row(0, "hello "),
            row(1, "world", wrapped: true),
            row(2, ""),
            row(3, "")
        ], cursorRow: 1, flush: false)
        XCTAssertEqual(edit.removePartialBytes, 0)
        XCTAssertEqual(edit.append, "hello world")
    }

    func testPreservesBlankLinesAboveTheCursor() {
        var assembler = SessionLogAssembler()
        var file = ""
        apply(assembler.ingest(rows: [
            row(0, "first"),
            row(1, ""),
            row(2, "third")
        ], cursorRow: 2, flush: false), to: &file)
        XCTAssertEqual(file, "first\n\nthird")
    }

    func testResetStartsANewSection() {
        var assembler = SessionLogAssembler()
        var file = ""
        apply(assembler.ingest(rows: [
            row(0, "old"),
            row(1, "line")
        ], cursorRow: 1, flush: false), to: &file)
        apply(assembler.ingest(rows: [
            row(0, "fresh")
        ], cursorRow: 0, flush: false), to: &file)
        XCTAssertEqual(file, "old\nline\n\n--- 终端已重置 ---\nfresh")
    }

    func testPartialThatScrollsAwayIsCommitted() {
        var assembler = SessionLogAssembler()
        var file = ""
        apply(assembler.ingest(rows: [
            row(0, "kept"),
            row(1, "tail")
        ], cursorRow: 1, flush: false), to: &file)
        apply(assembler.ingest(rows: [
            row(2, "next")
        ], cursorRow: 2, flush: false), to: &file)
        XCTAssertEqual(file, "kept\ntail\nnext")
    }

    func testFileRewritesThePartialLine() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let log = try SessionLog(directory: directory, sessionName: "本地/终端", date: date)
        log.record(rows: [row(0, "hello")], cursorRow: 0, flush: false)
        log.record(rows: [row(0, "hello"), row(1, "世界")], cursorRow: 1, flush: false)
        log.record(rows: [row(0, "hello"), row(1, "世界!")], cursorRow: 1, flush: true)
        log.close()

        let text = try String(contentsOf: log.fileURL, encoding: .utf8)
        XCTAssertEqual(text, SessionLog.header(sessionName: "本地/终端", date: date) + "hello\n世界!\n")
        XCTAssertEqual(log.fileURL.lastPathComponent, SessionLog.fileName(sessionName: "本地/终端", date: date))
    }

    func testSecondFileInTheSameSecondGetsASuffix() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try SessionLog(directory: directory, sessionName: "本地终端", date: date)
        let second = try SessionLog(directory: directory, sessionName: "本地终端", date: date)
        first.close()
        second.close()
        XCTAssertNotEqual(first.fileURL, second.fileURL)
        XCTAssertTrue(second.fileURL.lastPathComponent.contains(" 2.log"))
    }

    private func apply(_ edit: SessionLogEdit, to file: inout String) {
        if edit.removePartialBytes > 0 {
            let bytes = Array(file.utf8)
            let keep = bytes.count - edit.removePartialBytes
            file = String(decoding: bytes.prefix(max(0, keep)), as: UTF8.self)
        }
        file += edit.append
    }

    private func row(_ absoluteRow: Int, _ text: String, wrapped: Bool = false) -> SessionLogRow {
        SessionLogRow(absoluteRow: absoluteRow, isWrapped: wrapped, text: text)
    }
}
