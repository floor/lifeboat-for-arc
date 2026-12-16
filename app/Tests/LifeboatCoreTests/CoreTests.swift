import XCTest
@testable import LifeboatCore

final class CoreTests: XCTestCase {
    func testEventParsing() {
        XCTAssertEqual(ScriptEvent.parse("@lifeboat ok Backup complete: /x y"),
                       ScriptEvent(kind: .ok, text: "Backup complete: /x y"))
        let r = ScriptEvent.parse("@lifeboat result backup_path=/a b/c=d")
        XCTAssertEqual(r?.keyValue?.0, "backup_path")
        XCTAssertEqual(r?.keyValue?.1, "/a b/c=d")
        XCTAssertNil(ScriptEvent.parse("✔ Backup complete"))
        XCTAssertNil(ScriptEvent.parse("@lifeboat nonsense x"))
    }

    func testLogRedaction() {
        let s = Log.redact(#"token ya29.AbC-12_3 refresh 1//0gXyZ "access_token": "secret" Bearer abc.def https://x?code=4/abc&state=zz"#)
        XCTAssertFalse(s.contains("AbC-12_3"))
        XCTAssertFalse(s.contains("0gXyZ"))
        XCTAssertFalse(s.contains("\"secret\""))
        XCTAssertFalse(s.contains("abc.def"))
        XCTAssertFalse(s.contains("4/abc"))
        XCTAssertFalse(s.contains("zz"))
    }

    func testRulesAndIDs() {
        let uid = "AbCdEfGhIjKlMnOpQrSt1234"
        XCTAssertTrue(Firebase.isValidUID(uid))
        XCTAssertFalse(Firebase.isValidUID("abc\"; allow"))
        XCTAssertTrue(Firebase.rules(uid: uid).contains("request.auth.uid == \"\(uid)\""))
        XCTAssertFalse(Firebase.rules(uid: uid).contains("if true"))
        let id = Firebase.newProjectID()
        XCTAssertNotNil(id.range(of: "^arc-lifeboat-[a-z0-9]{6}$", options: .regularExpression))
    }

    func testLocationDefault() {
        XCTAssertEqual(DatabaseLocation.defaultFor(Locale(identifier: "fr_FR")), .europe)
        XCTAssertEqual(DatabaseLocation.defaultFor(Locale(identifier: "en_US")), .unitedStates)
        XCTAssertEqual(DatabaseLocation.defaultFor(Locale(identifier: "ja_JP")), .unitedStates)
    }

    func testLoginStateAnswersOnceAndReadsAccount() {
        let s = LoginState()
        var (a, u) = s.feed("? Enable Gemini in Firebase features? (Y/n) ")
        XCTAssertEqual(a, ["n\r"])
        XCTAssertNil(u)
        (a, _) = s.feed(" n\n? Allow Firebase to collect CLI and Emulator Suite usage (Y/n) ")
        XCTAssertEqual(a, ["n\r"])
        (a, u) = s.feed("\nVisit this URL:\nhttps://accounts.google.com/o/oauth2/auth?client_id=1&x=2\n")
        XCTAssertEqual(a, [])
        XCTAssertEqual(u?.host, "accounts.google.com")
        (_, u) = s.feed("✔  Success! Logged in as someone@example.com\n")
        XCTAssertNil(u)
        XCTAssertEqual(s.email, "someone@example.com")
    }

    func testChecksumVerification() throws {
        let dir = try TestDir()
        let f = dir.url.appendingPathComponent("f")
        try Data("hello".utf8).write(to: f)
        let sha = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        XCTAssertTrue(try FirebaseCLI.verify(f, sha256: sha, size: 5))
        XCTAssertFalse(try FirebaseCLI.verify(f, sha256: sha, size: 6))
        XCTAssertFalse(try FirebaseCLI.verify(f, sha256: String(repeating: "0", count: 64), size: 5))
    }
}

final class GuardTests: XCTestCase {
    func testGuardAcceptsInsideAndRefusesOutside() throws {
        let dir = try TestDir()
        let g = ScratchGuard(root: dir.path)
        XCTAssertNoThrow(try g.check(dir.path + "/home/Library/Logs", "x"))
        XCTAssertThrowsError(try g.check("/Applications/Arc.app", "x"))
        XCTAssertThrowsError(try g.check(dir.path + "/../x", "x"))
        XCTAssertThrowsError(try g.check("relative/x", "x"))
        try FileManager.default.createSymbolicLink(atPath: dir.path + "/link", withDestinationPath: "/tmp")
        XCTAssertThrowsError(try g.check(dir.path + "/link", "x"))
        XCTAssertThrowsError(try g.check(dir.path + "/link/x", "x"))
    }

    func testScratchNeedsFakeFirebase() throws {
        let dir = try TestDir()
        var env = dir.scratchEnv()
        env["LIFEBOAT_FAKE_FIREBASE"] = nil
        XCTAssertThrowsError(try AppEnvironment.load(env, bundledScript: URL(fileURLWithPath: "/x")))
    }

    func testScratchRefusesRealPaths() throws {
        let dir = try TestDir()
        for (k, v) in [("LIFEBOAT_APP", "/Applications/Arc.app"), ("HOME", NSHomeDirectory()),
                       ("LIFEBOAT_PREFS_DOMAIN", "company.thebrowser.Browser"), ("LIFEBOAT_PROCESS", "Arc")] {
            var env = dir.scratchEnv()
            env[k] = v
            XCTAssertThrowsError(try AppEnvironment.load(env, bundledScript: URL(fileURLWithPath: "/x")), k)
        }
        var env = dir.scratchEnv()
        env["LIFEBOAT_APP"] = nil
        XCTAssertThrowsError(try AppEnvironment.load(env, bundledScript: URL(fileURLWithPath: "/x")))
    }

    func testRealModeDropsTestSettings() throws {
        let e = try AppEnvironment.load(["HOME": "/nowhere", "LIFEBOAT_EVENTS": "0", "OTHER": "1"],
                                        bundledScript: URL(fileURLWithPath: "/x/lifeboat"))
        XCTAssertFalse(e.scratch)
        XCTAssertEqual(e.arcAppPath, "/Applications/Arc.app")
        XCTAssertEqual(e.scriptEnvironment["LIFEBOAT_EVENTS"], "1")
        XCTAssertEqual(e.scriptEnvironment.keys.filter { $0.hasPrefix("LIFEBOAT_") }, ["LIFEBOAT_EVENTS"])
        XCTAssertTrue(e.logDir.path.hasSuffix("Library/Logs/Lifeboat"))
        XCTAssertTrue(e.supportDir.path.hasSuffix("Library/Application Support/Lifeboat"))
    }
}

/// A scratch folder named like the harness's, under the temp folder.
final class TestDir {
    let url: URL
    var path: String { url.path }

    init() throws {
        let base = ScratchGuard.realPath(NSTemporaryDirectory())!
        url = URL(fileURLWithPath: base).appendingPathComponent("lifeboat-unit.\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func scratchEnv() -> [String: String] {
        [
            "LIFEBOAT_SCRATCH_ROOT": path,
            "LIFEBOAT_FAKE_FIREBASE": "1",
            "LIFEBOAT_FAKE_FIREBASE_LOG": path + "/fake.log",
            "HOME": path + "/home",
            "TMPDIR": path + "/tmp",
            "LIFEBOAT_APP": path + "/Applications/Arc.app",
            "LIFEBOAT_DATA": path + "/data",
            "LIFEBOAT_TRASH_DIR": path + "/trash",
            "LIFEBOAT_PREFS_DOMAIN": path + "/prefs/test",
            "LIFEBOAT_PROCESS": "LbFake1",
        ]
    }
}
