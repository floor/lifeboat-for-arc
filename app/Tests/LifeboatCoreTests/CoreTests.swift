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

    /// Synthetic secrets of the kinds a sign-in can print.
    func testRedactionOfSessionsAndLongTokens() {
        let secrets = ["SYNTHsession7Q2w", "SYNTHattest9xYz", "SYNTHcode3Lmn0p",
                       "SyntheticTokenAbcdefghij0123456789KLMNOP", "SYNTHhint4Rt"]
        let lines = [
            "https://auth.firebase.tools/login?session=SYNTHsession7Q2w&attestation=SYNTHattest9xYz",
            "Take note of your session ID: SYNTHsession7Q2w",
            "firebase login SYNTHcode3Lmn0p --authorization-code SYNTHcode3Lmn0p",
            "authorization code: SYNTHcode3Lmn0p",
            "value SyntheticTokenAbcdefghij0123456789KLMNOP end",
            "https://accounts.google.com/o/oauth2/auth?login_hint=SYNTHhint4Rt&code_challenge=SYNTHcode3Lmn0p",
        ]
        for l in lines {
            let r = Log.redact(l)
            for s in secrets where l.contains(s) {
                XCTAssertFalse(r.contains(s), "\(s) left in: \(r)")
            }
        }
        // Paths and short words stay readable.
        XCTAssertEqual(Log.redact("Backup complete: /x/Arc-Lifeboat-Backup-2026-12-16_101010"),
                       "Backup complete: /x/Arc-Lifeboat-Backup-2026-12-16_101010")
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

    func testLoginMonitorPromptsSplitAcrossReads() {
        let m = LoginMonitor()
        var u = m.feed("? Enable Gemini in Fi")
        XCTAssertEqual(u.answers, [])
        u = m.feed("rebase features? (Y/n) ")
        XCTAssertEqual(u.answers, ["n\r"])
        u = m.feed(" n\n? Allow Firebase to coll")
        XCTAssertEqual(u.answers, [])
        u = m.feed("ect CLI and Emulator Suite usage (Y/n) ")
        XCTAssertEqual(u.answers, ["n\r"])
        // A URL split across reads is used only once complete.
        u = m.feed("\nVisit this URL:\nhttps://accounts.google.com/o/oauth2/auth?client_id=1&state=SYNTHst")
        XCTAssertNil(u.url)
        u = m.feed("ate42&code_challenge=SYNTHch\n")
        XCTAssertEqual(u.url?.absoluteString, "https://accounts.google.com/o/oauth2/auth?client_id=1&state=SYNTHstate42&code_challenge=SYNTHch")
        u = m.feed("\u{1B}[32m✔\u{1B}[0m  Success! Logged in as someone@example.com\n")
        XCTAssertEqual(m.email, "someone@example.com")
        XCTAssertFalse(m.fellBackToRemote)
        // The milestones (what is logged) are fixed texts.
        XCTAssertEqual(u.milestones, ["signed in"])
    }

    /// The pinned tool styles the URL; a terminal may send CRLF; escapes can be
    /// split between reads.
    func testLoginMonitorStyledCRLFAndSplitEscapes() {
        let url = "https://accounts.google.com/o/oauth2/auth?client_id=1&state=SYNTHst&code_challenge=SYNTHch"
        for (a, b) in [
            ("Visit this URL:\r\n\u{1B}[1m\u{1B}[4m" + url, "\u{1B}[24m\u{1B}[22m\r\n"),
            ("Visit this URL:\r\n\u{1B}[1m\u{1B}[4m" + url + "\u{1B}[2", "4m\u{1B}[22m\r\n"),
            ("Visit this URL:\n\u{1B}[1m" + url + "\u{1B}", "[22m\n"),
            ("Visit this URL:\r" + url, "\r"),
        ] {
            let m = LoginMonitor()
            XCTAssertNil(m.feed(a).url)
            XCTAssertEqual(m.feed(b).url?.absoluteString, url, a.debugDescription)
        }
    }

    func testAttestIsMasked() {
        let r = Log.redact("https://auth.firebase.tools/login?attest=SYNTHa1&session=SYNTHs2")
        XCTAssertFalse(r.contains("SYNTHa1"))
        XCTAssertFalse(r.contains("SYNTHs2"))
    }

    func testLoginMonitorStopsAtRemoteFallback() {
        let m = LoginMonitor()
        let first = m.feed("To sign in to the Firebase CLI:\n1. Take note of the ses")
        XCTAssertFalse(first.remoteFallback)
        let u = m.feed("sion ID:\n   SYNTHsession99\n2. Visit the URL below on any device and follow the instructions\n   https://auth.firebase.tools/login?session=SYNTHsession99\n")
        XCTAssertTrue(u.remoteFallback)
        XCTAssertTrue(m.fellBackToRemote)
        XCTAssertNil(u.url)
        XCTAssertFalse(u.milestones.joined().contains("SYNTH"))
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
        XCTAssertThrowsError(try g.check(dir.sibling + "/Arc.app", "x"))
        XCTAssertThrowsError(try g.check(dir.path + "/../" + (dir.sibling as NSString).lastPathComponent, "x"))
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
        for (k, v) in [("LIFEBOAT_APP", dir.sibling + "/Arc.app"), ("HOME", dir.sibling),
                       ("LIFEBOAT_SCRIPT", dir.sibling + "/lifeboat"), ("LIFEBOAT_RELEASE_ZIP", dir.sibling + "/none.zip"),
                       ("LIFEBOAT_PREFS_DOMAIN", "company.thebrowser.Browser"), ("LIFEBOAT_PROCESS", "Arc")] {
            var env = dir.scratchEnv()
            env[k] = v
            XCTAssertThrowsError(try AppEnvironment.load(env, bundledScript: URL(fileURLWithPath: "/x")), k)
        }
        var env = dir.scratchEnv()
        env["LIFEBOAT_APP"] = nil
        XCTAssertThrowsError(try AppEnvironment.load(env, bundledScript: URL(fileURLWithPath: "/x")))
        env = dir.scratchEnv()
        env["LIFEBOAT_RELEASE_ZIP"] = nil
        XCTAssertThrowsError(try AppEnvironment.load(env, bundledScript: URL(fileURLWithPath: "/x")))
        XCTAssertNoThrow(try AppEnvironment.load(dir.scratchEnv(), bundledScript: URL(fileURLWithPath: "/x")))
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

/// A scratch folder named like the harness's, under the temp folder, with a
/// sibling folder that stands for "outside" (the guards must refuse it; the
/// tests never name a real path of this Mac).
final class TestDir {
    let url: URL
    var path: String { url.path }
    let sibling: String

    init() throws {
        let base = ScratchGuard.realPath(NSTemporaryDirectory())!
        let id = UUID().uuidString.prefix(8)
        url = URL(fileURLWithPath: base).appendingPathComponent("lifeboat-unit.\(id)")
        sibling = base + "/lifeboat-unit.\(id)-outside"
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: sibling, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path + "/release.zip", contents: Data("not a real zip".utf8))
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
            "LIFEBOAT_RELEASE_ZIP": path + "/release.zip",
        ]
    }
}
