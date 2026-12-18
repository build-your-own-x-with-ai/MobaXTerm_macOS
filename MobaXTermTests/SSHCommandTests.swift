import XCTest
@testable import MobaXTerm

final class SSHCommandTests: XCTestCase {
    func testDefaultPortOmitsFlagAndUsesUser() {
        let settings = SSHSettings(host: "example.com", port: 22, username: "alice")
        XCTAssertEqual(
            SSHCommand.arguments(for: settings),
            ["-tt", "alice@example.com"]
        )
    }

    func testNonStandardPort() {
        let settings = SSHSettings(host: "example.com", port: 2222, username: "alice")
        XCTAssertEqual(
            SSHCommand.arguments(for: settings),
            ["-tt", "-p", "2222", "alice@example.com"]
        )
    }

    func testIdentityExtraArgumentsAndRemoteCommand() {
        let settings = SSHSettings(
            host: "example.com",
            port: 22,
            username: "",
            identityFile: " /keys/id_ed25519 ",
            extraArguments: " -J  jump@bastion ",
            remoteCommand: "uptime -p"
        )
        XCTAssertEqual(
            SSHCommand.arguments(for: settings),
            ["-tt", "-i", "/keys/id_ed25519", "-J", "jump@bastion", "example.com", "uptime -p"]
        )
    }

    func testX11AndPortForwardsComeBeforeDestination() {
        let local = PortForward(kind: .local, listenHost: "127.0.0.1", listenPort: 8080, targetHost: "10.0.0.8", targetPort: 80)
        let remote = PortForward(kind: .remote, listenHost: "", listenPort: 9000, targetHost: "127.0.0.1", targetPort: 22)
        let dynamic = PortForward(kind: .dynamic, listenHost: "::1", listenPort: 1080, targetHost: "", targetPort: 0)
        let incomplete = PortForward(kind: .local, listenPort: 0)
        let settings = SSHSettings(
            host: "example.com",
            username: "alice",
            forwardX11: true,
            forwards: [local, remote, dynamic, incomplete]
        )
        XCTAssertEqual(
            SSHCommand.arguments(for: settings),
            [
                "-tt", "-Y",
                "-L", "127.0.0.1:8080:10.0.0.8:80",
                "-R", "9000:127.0.0.1:22",
                "-D", "[::1]:1080",
                "alice@example.com"
            ]
        )
    }

    func testSFTPUsesBatchModeAndCapitalPort() {
        let settings = SSHSettings(
            host: "example.com",
            port: 2222,
            username: "alice",
            identityFile: "/keys/id",
            extraArguments: "-J jump@bastion"
        )
        XCTAssertEqual(
            SFTPCommand.arguments(for: settings),
            ["-o", "BatchMode=yes", "-P", "2222", "-i", "/keys/id", "-J", "jump@bastion", "alice@example.com"]
        )
        XCTAssertFalse(SFTPCommand.arguments(for: settings).contains("-F"))
        XCTAssertEqual(SFTPCommand.quote("a \"b\"\\c"), "\"a \\\"b\\\"\\\\c\"")
    }

    func testSFTPListingParsesNamesAndDirectories() {
        let text = """
        Remote working directory: /root
        -rw-r--r--    1 root     root         2048 Nov 24 14:01 My File.pdf
        drwxr-xr-x    2 root     root         4096 Nov 24  2024 docs
        lrwxrwxrwx    1 root     root           11 Nov 24 14:01 link -> /bin/sh

        """
        XCTAssertEqual(SFTPListing.workingDirectory(from: text), "/root")
        let entries = SFTPListing.parse(text)
        XCTAssertEqual(entries.map(\.name), ["My File.pdf", "docs", "link"])
        XCTAssertEqual(entries.map(\.isDirectory), [false, true, false])
        XCTAssertEqual(entries[0].size, 2048)
        XCTAssertTrue(SFTPListing.unparsedLines(in: text).isEmpty)
    }

    func testListingAcceptsUnknownLinkCount() {
        let text = """
        sftp> ls -l
        drwxrwxr-x    ? iosdevlog iosdevlog     4096 Dec 11 10:36 BLE_LINE_SMS
        -rw-rw-r--    ? iosdevlog iosdevlog 581997836 Dec 16 15:40 Codex.dmg
        drwxrwxr-x    ? iosdevlog iosdevlog     4096 Dec  9 17:04 GESP
        -rwx------    ? iosdevlog iosdevlog    38427 Dec  4 13:44 server.py

        """
        let entries = SFTPListing.parse(text)
        XCTAssertEqual(entries.map(\.name), ["BLE_LINE_SMS", "Codex.dmg", "GESP", "server.py"])
        XCTAssertEqual(entries.map(\.isDirectory), [true, false, true, false])
        XCTAssertEqual(entries[1].size, 581_997_836)
        XCTAssertTrue(SFTPListing.unparsedLines(in: text).isEmpty)
    }

    func testUnparsedListingKeepsNonEnglishDates() {
        let text = """
        Remote working directory: /home/iosdevlog
        total 8
        -rw-r--r--    1 user     user          220 12月 17 17:22 .bashrc
        drwxr-xr-x    2 user     user         4096 Dec 17 17:22 visible

        """
        XCTAssertEqual(SFTPListing.parse(text).map(\.name), ["visible"])
        XCTAssertEqual(
            SFTPListing.unparsedLines(in: text),
            ["-rw-r--r--    1 user     user          220 12月 17 17:22 .bashrc"]
        )
    }

    func testTransferCommandsCoverFilesAndDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("note.txt")
        try Data("hi".utf8).write(to: file)
        let folder = root.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(
            SFTPCommand.uploadCommands(directory: "/remote", urls: [file, folder]),
            [
                "cd \"/remote\"",
                "put \"\(file.path)\" \"note.txt\"",
                "put -r \"\(folder.path)\" \"docs\""
            ]
        )
        XCTAssertEqual(
            SFTPCommand.downloadCommands(directory: "/remote", name: "docs", isDirectory: true, destination: "/tmp/docs"),
            ["cd \"/remote\"", "get -r \"docs\" \"/tmp/docs\""]
        )
        XCTAssertEqual(SFTPCommand.uploadCommands(directory: "/remote", urls: []), [])
    }

    func testProgressParserKeepsListingAndReportsPercent() {
        var parser = SFTPProgressParser()
        let chunk = """
        ^D\u{8}\u{8}cd "/root"\r
        Remote working directory: /root\r
        Uploading /tmp/报表.pdf to /root/报表.pdf\r
        \r报表.pdf   25% 12KB 1.0MB/s  00:03 ETA\r报表.pdf  100% 48KB 1.2MB/s  00:00 ETA\r
        Fetching /root/notes.txt to /tmp/notes.txt\r
        \rnotes.txt    0% 0B 0.0B/s - stalled -\r
        """
        let updates = parser.append(chunk)
        XCTAssertEqual(SFTPListing.workingDirectory(from: parser.listing), "/root")
        XCTAssertEqual(updates.map(\.name), ["报表.pdf", "报表.pdf", "报表.pdf", "notes.txt", "notes.txt"])
        XCTAssertEqual(updates.map(\.uploading), [true, true, true, false, false])
        XCTAssertNil(updates[0].fraction)
        XCTAssertEqual(updates[1].fraction, 0.25)
        XCTAssertEqual(updates[1].detail, "12KB · 1.0MB/s · 00:03 ETA")
        XCTAssertEqual(updates[2].fraction, 1)
        XCTAssertNil(updates[3].fraction)
        XCTAssertEqual(updates[4].fraction, 0)
        XCTAssertTrue(updates[4].detail.contains("已暂停"))
    }

    func testDoesNotPassConfigOverride() {
        let arguments = SSHCommand.arguments(for: SSHSettings(host: "host"))
        XCTAssertFalse(arguments.contains("-F"))
    }
}
