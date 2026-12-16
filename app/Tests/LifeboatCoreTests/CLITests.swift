import XCTest
@testable import LifeboatCore

/// The real FirebaseService, without Google: a stand-in "firebase" file, a
/// pin set to that file's hash, a downloader that never goes online, and a spy
/// that counts every start of the tool.
final class CLITests: XCTestCase {
    final class Launches: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [[String]] = []
        func add(_ a: [String]) { lock.withLock { _all.append(a) } }
        var all: [[String]] { lock.withLock { _all } }
    }

    static let tool = "#!/bin/sh\necho \"$*\" >> \"$HOME/ran\"\nexit 0\n"

    struct Setup {
        let dir: TestDir
        let cli: FirebaseCLI
        let launches: Launches
        let downloads: Launches
        var ran: String { (try? String(contentsOfFile: cli.cliHome.path + "/ran", encoding: .utf8)) ?? "" }
    }

    func make(download: URL? = nil) throws -> Setup {
        let dir = try TestDir()
        let launches = Launches(), downloads = Launches()
        let data = Data(CLITests.tool.utf8)
        let sha = try { () throws -> String in
            let f = dir.url.appendingPathComponent("tool-for-hash")
            try data.write(to: f)
            return try FirebaseCLI.sha256Hex(f)
        }()
        let log = Log(directory: dir.url.appendingPathComponent("logs"))
        let cli = FirebaseCLI(
            supportDir: dir.url.appendingPathComponent("support"), log: log,
            pinSHA256: sha, pinSize: Int64(data.count),
            download: { url, _ in
                downloads.add([url.absoluteString])
                if let download { return download }
                throw FirebaseError.failed("offline (test)")
            },
            willLaunch: { launches.add($0) })
        try FileManager.default.createDirectory(at: cli.binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cli.configstore.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cli.work, withIntermediateDirectories: true)
        return Setup(dir: dir, cli: cli, launches: launches, downloads: downloads)
    }

    func writeTool(_ s: Setup, _ text: String) throws {
        try Data(text.utf8).write(to: s.cli.binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.cli.binary.path)
    }

    func storeSignIn(_ s: Setup) throws {
        // Synthetic, never a real token.
        try Data(#"{"tokens":{"access_token":"SYNTHETIC","expires_at":0}}"#.utf8).write(to: s.cli.configstore)
    }

    /// Stale sign-in + a cached tool that does not match + no download:
    /// the tool is never started, and the stored sign-in is still removed.
    func testUnverifiedToolIsNeverStarted() async throws {
        let s = try make()
        try writeTool(s, CLITests.tool + "# changed\n")
        try storeSignIn(s)
        XCTAssertTrue(s.cli.hasStoredSignIn)

        do {
            try await s.cli.prepare { _ in }
            XCTFail("prepare should fail offline")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.binary.path), "a bad cached tool is removed")
        XCTAssertEqual(s.downloads.all.count, needsRosettaHere ? 0 : 1)

        let r = await s.cli.signOut()
        XCTAssertEqual(r.tool, .skippedUnverified)
        XCTAssertTrue(r.localRemoved)
        XCTAssertFalse(r.clean)
        XCTAssertFalse(s.cli.hasStoredSignIn)
        do {
            _ = try await s.cli.signIn { _ in }
            XCTFail("signIn should refuse an unverified tool")
        } catch {}
        do {
            _ = try await s.cli.cli(["projects:list"])
            XCTFail("cli should refuse an unverified tool")
        } catch {}
        XCTAssertEqual(s.launches.all, [], "the tool was started")
        XCTAssertEqual(s.ran, "")
        XCTAssertTrue(SetupFlow.signOutText(r).contains("myaccount.google.com/permissions"))
    }

    /// A verified tool signs out; once the file changes it is checked again
    /// and no longer started.
    func testVerifiedToolSignsOutAndChangedToolDoesNot() async throws {
        let s = try make()
        try writeTool(s, CLITests.tool)
        try storeSignIn(s)
        let r = await s.cli.signOut()
        XCTAssertEqual(r, SignOutReport(tool: .signedOut, localRemoved: true))
        XCTAssertEqual(s.launches.all, [["logout", "--non-interactive"]])
        XCTAssertEqual(s.ran, "logout --non-interactive\n")

        // Same size, different content: the hash is checked again.
        var changed = CLITests.tool
        changed.removeLast(2)
        changed += "1\n"
        try writeTool(s, changed)
        try storeSignIn(s)
        let r2 = await s.cli.signOut()
        XCTAssertEqual(r2.tool, .skippedUnverified)
        XCTAssertEqual(s.launches.all.count, 1)
    }

    func testNoStoredSignInStartsNothing() async throws {
        let s = try make()
        try writeTool(s, CLITests.tool)
        let r = await s.cli.signOut()
        XCTAssertEqual(r, SignOutReport(tool: .notNeeded, localRemoved: true))
        XCTAssertTrue(r.clean)
        XCTAssertEqual(s.launches.all, [])
    }

    /// A downloaded file that does not match is not installed.
    func testDownloadThatDoesNotMatchIsRefused() async throws {
        if needsRosettaHere { throw XCTSkip("needs Rosetta on this Mac") }
        let s0 = try TestDir()
        let bad = s0.url.appendingPathComponent("download")
        try Data("not the tool".utf8).write(to: bad)
        let s = try make(download: bad)
        do {
            try await s.cli.prepare { _ in }
            XCTFail("prepare should refuse")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.binary.path))
        XCTAssertEqual(s.launches.all, [])
    }

    func testLoggedCommandsHoldNoOutput() async throws {
        let s = try make()
        try writeTool(s, "#!/bin/sh\necho \"ya29.SYNTHETICsecret refresh 1//SYNTHrefresh\"\necho \"err SYNTHerr\" >&2\nexit 3\n")
        let f = s.dir.url.appendingPathComponent("for-hash")
        try Data(contentsOf: s.cli.binary).write(to: f)
        let cli = FirebaseCLI(supportDir: s.dir.url.appendingPathComponent("support"), log: s.cli.log,
                              pinSHA256: try FirebaseCLI.sha256Hex(f),
                              pinSize: Int64(try Data(contentsOf: f).count))
        let o = try await cli.cli(["projects:list"])
        XCTAssertEqual(o.code, 3)
        s.cli.log.flush()
        let text = try String(contentsOf: s.cli.log.file, encoding: .utf8)
        XCTAssertFalse(text.contains("SYNTH"))
        XCTAssertTrue(text.contains("$ firebase projects:list"))
        XCTAssertTrue(text.contains("(exit 3)"))
    }

    var needsRosettaHere: Bool { FirebaseCLI.needsRosetta() }
}
