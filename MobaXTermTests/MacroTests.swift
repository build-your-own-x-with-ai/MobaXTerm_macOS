import XCTest
@testable import MobaXTerm

final class MacroTests: XCTestCase {
    func testEncodesTypingEnterBackspaceAndControl() {
        XCTAssertEqual(
            MacroEncoder.bytes(for: MacroKeystroke(keyCode: 0, characters: "ls", unmodified: "ls", command: false, control: false)),
            Array("ls".utf8)
        )
        XCTAssertEqual(
            MacroEncoder.bytes(for: MacroKeystroke(keyCode: 36, characters: "\r", unmodified: "\r", command: false, control: false)),
            [0x0D]
        )
        XCTAssertEqual(
            MacroEncoder.bytes(for: MacroKeystroke(keyCode: 51, characters: nil, unmodified: nil, command: false, control: false)),
            [0x7F]
        )
        XCTAssertEqual(
            MacroEncoder.bytes(for: MacroKeystroke(keyCode: 8, characters: "c", unmodified: "c", command: false, control: true)),
            [0x03]
        )
        XCTAssertNil(
            MacroEncoder.bytes(for: MacroKeystroke(keyCode: 8, characters: "c", unmodified: "c", command: true, control: false))
        )
    }

    func testCommandPayloadAddsReturnOnce() {
        XCTAssertEqual(MacroEncoder.commandPayload("ls -l"), "ls -l\r")
        XCTAssertEqual(MacroEncoder.commandPayload("ls\r"), "ls\r")
        XCTAssertEqual(MacroEncoder.commandPayload("ls\n"), "ls\n")
    }

    func testMacroStoreRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("macros.json")
        let store = MacroStore(fileURL: url)
        XCTAssertEqual(try store.load(), [])
        let macros = [
            Macro(id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!, name: "看目录", payload: "ls 目录\r")
        ]
        try store.save(macros)
        XCTAssertEqual(try store.load(), macros)
    }
}
