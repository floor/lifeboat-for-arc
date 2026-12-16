import XCTest
@testable import LifeboatCore

/// The real FirebaseService, without Google: a stand-in "firebase" file, a
/// pin set to that file's hash, a downloader that never goes online, a spy
/// that counts every start of the tool, and an in-memory REST transport.
final class CLITests: XCTestCase {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [T] = []
        func add(_ a: T) { lock.withLock { _all.append(a) } }
        var all: [T] { lock.withLock { _all } }
    }

    struct Request { let method: String; let url: String; let body: [String: Any]? }
    typealias Responder = @Sendable (String, String) -> (Int, Data)

    struct Setup {
        let dir: TestDir
        let cli: FirebaseCLI
        let launches: Box<[String]>
        let downloads: Box<String>
        let requests: Box<Request>
        var ran: String { (try? String(contentsOfFile: dir.path + "/ran", encoding: .utf8)) ?? "" }
    }

    /// A stand-in tool: records its arguments outside its own folders (which
    /// sign-out removes), prints `say`, waits `sleep` seconds.
    static func tool(_ dir: TestDir, say: String = "", sleep: Double = 0) -> String {
        "#!/bin/sh\necho \"$*\" >> '\(dir.path)/ran'\n" + (sleep > 0 ? "sleep \(sleep)\n" : "") + "printf '%s\\n' '\(say)'\nexit 0\n"
    }

    func make(tool: ((TestDir) -> String)? = nil, download: URL? = nil, respond: Responder? = nil,
              logoutTimeout: Double = 60, stopGrace: Double = 5) throws -> Setup {
        let dir = try TestDir()
        let launches = Box<[String]>(), downloads = Box<String>(), requests = Box<Request>()
        let text = (tool ?? { CLITests.tool($0, say: "✔  Logged out from someone@example.com") })(dir)
        let data = Data(text.utf8)
        let f = dir.url.appendingPathComponent("tool-for-hash")
        try data.write(to: f)
        let sha = try FirebaseCLI.sha256Hex(f)
        let log = Log(directory: dir.url.appendingPathComponent("logs"))
        let cli = FirebaseCLI(
            supportDir: dir.url.appendingPathComponent("support"), log: log,
            pinSHA256: sha, pinSize: Int64(data.count),
            download: { url, _ in
                downloads.add(url.absoluteString)
                if let download { return download }
                throw FirebaseError.failed("offline (test)")
            },
            willLaunch: { launches.add($0) },
            transport: { req in
                let body = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let r = Request(method: req.httpMethod ?? "", url: req.url?.absoluteString ?? "", body: body)
                requests.add(r)
                return respond?(r.method, r.url) ?? (500, Data())
            },
            logoutTimeout: logoutTimeout, stopGrace: stopGrace)
        for d in [cli.binary.deletingLastPathComponent(), cli.configstore.deletingLastPathComponent(), cli.work] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try data.write(to: cli.binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.binary.path)
        return Setup(dir: dir, cli: cli, launches: launches, downloads: downloads, requests: requests)
    }

    func storeSignIn(_ s: Setup) throws {
        // Synthetic, never a real token; valid for an hour so REST needs no refresh.
        let exp = (Date().timeIntervalSince1970 + 3600) * 1000
        try Data(#"{"tokens":{"access_token":"SYNTHETIC","expires_at":\#(exp)}}"#.utf8).write(to: s.cli.configstore)
    }

    // MARK: - Verification before every start

    /// Stale sign-in + a cached tool that does not match + no download:
    /// the tool is never started, and the stored sign-in is still removed.
    func testUnverifiedToolIsNeverStarted() async throws {
        let s = try make()
        try Data("#!/bin/sh\nexit 0\n# not the pinned tool\n".utf8).write(to: s.cli.binary)
        try storeSignIn(s)
        do {
            try await s.cli.prepare { _ in }
            XCTFail("prepare should fail offline")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.binary.path), "a bad cached tool is removed")
        XCTAssertEqual(s.downloads.all.count, FirebaseCLI.needsRosetta() ? 0 : 1)

        let r = await s.cli.signOut()
        XCTAssertEqual(r.tool, .skippedUnverified)
        XCTAssertTrue(r.localRemoved)
        XCTAssertFalse(r.clean)
        XCTAssertFalse(s.cli.hasStoredSignIn)
        do { _ = try await s.cli.signIn { _ in }; XCTFail("signIn should refuse") } catch {}
        do { _ = try await s.cli.cli(["projects:list"]); XCTFail("cli should refuse") } catch {}
        XCTAssertEqual(s.launches.all, [])
        XCTAssertEqual(s.ran, "")
        XCTAssertTrue(SetupFlow.signOutText(r).contains("myaccount.google.com/permissions"))
    }

    /// Same size, same modification time, same inode, different bytes: refused.
    func testSameMetadataDifferentBytesIsRefused() async throws {
        let s = try make()
        _ = try await s.cli.cli(["--version"])
        XCTAssertEqual(s.launches.all.count, 1)
        let before = try FileManager.default.attributesOfItem(atPath: s.cli.binary.path)
        var bytes = try Data(contentsOf: s.cli.binary)
        bytes[bytes.count - 2] = UInt8(ascii: "1")        // "exit 0" becomes "exit 1"
        let h = try FileHandle(forWritingTo: s.cli.binary)
        try h.write(contentsOf: bytes)
        try h.close()
        try FileManager.default.setAttributes([.modificationDate: before[.modificationDate]!], ofItemAtPath: s.cli.binary.path)
        let after = try FileManager.default.attributesOfItem(atPath: s.cli.binary.path)
        XCTAssertEqual(before[.size] as? NSNumber, after[.size] as? NSNumber)
        XCTAssertLessThan(abs((before[.modificationDate] as! Date).timeIntervalSince(after[.modificationDate] as! Date)), 0.001)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)

        do { _ = try await s.cli.cli(["--version"]); XCTFail("changed bytes must be refused") } catch {}
        try storeSignIn(s)
        let r = await s.cli.signOut()
        XCTAssertEqual(r.tool, .skippedUnverified)
        XCTAssertEqual(s.launches.all.count, 1)
    }

    /// A downloaded file that does not match is not installed.
    func testDownloadThatDoesNotMatchIsRefused() async throws {
        if FirebaseCLI.needsRosetta() { throw XCTSkip("needs Rosetta on this Mac") }
        let other = try TestDir()
        let bad = other.url.appendingPathComponent("download")
        try Data("not the tool".utf8).write(to: bad)
        let s = try make(download: bad)
        try FileManager.default.removeItem(at: s.cli.binary)
        do { try await s.cli.prepare { _ in }; XCTFail("prepare should refuse") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.binary.path))
        XCTAssertEqual(s.launches.all, [])
    }

    // MARK: - Sign-out

    func testCleanLogoutSignsOutAndRemovesEverything() async throws {
        let s = try make()
        try storeSignIn(s)
        try Data("debug".utf8).write(to: s.cli.work.appendingPathComponent("firebase-debug.log"))
        let r = await s.cli.signOut()
        XCTAssertEqual(r, SignOutReport(tool: .signedOut, localRemoved: true))
        XCTAssertEqual(s.launches.all, [["logout", "--non-interactive"]])
        XCTAssertEqual(s.ran, "logout --non-interactive\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.cliHome.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.work.path))
    }

    /// The pinned tool warns when revoking fails, then still says "Logged out".
    func testLogoutWarningIsNotReportedAsSignedOut() async throws {
        let s = try make(tool: { CLITests.tool($0, say: "⚠  Invalid refresh token, did not need to deauthorize\n✔  Logged out from someone@example.com") })
        try storeSignIn(s)
        let r = await s.cli.signOut()
        XCTAssertEqual(r.tool, .unconfirmed)
        XCTAssertFalse(r.clean)
        XCTAssertTrue(SetupFlow.signOutText(r).contains("myaccount.google.com/permissions"))
        XCTAssertEqual(FirebaseCLI.logoutResult(code: 0, output: "\u{1B}[32m✔\u{1B}[0m  Logged out from x"), .signedOut)
        XCTAssertEqual(FirebaseCLI.logoutResult(code: 0, output: ""), .unconfirmed)
        XCTAssertEqual(FirebaseCLI.logoutResult(code: 2, output: "Logged out"), .failed("Google's Firebase tool could not sign out (exit 2)."))
    }

    /// Sign-out started from a task that is then cancelled still finishes.
    func testLogoutIsNotStoppedByCancellation() async throws {
        let s = try make(tool: { CLITests.tool($0, say: "✔  Logged out from someone@example.com", sleep: 0.5) })
        try storeSignIn(s)
        let cli = s.cli
        let t = Task { await cli.signOut() }
        try await Task.sleep(nanoseconds: 100_000_000)
        t.cancel()
        let r = await t.value
        XCTAssertEqual(r, SignOutReport(tool: .signedOut, localRemoved: true))
        XCTAssertEqual(s.ran, "logout --non-interactive\n")
    }

    /// No sign-in stored: nothing is started, and the tool's debug log, cache
    /// and settings are removed all the same.
    func testDebugFilesRemovedWithoutSignIn() async throws {
        let s = try make()
        let debug = s.cli.work.appendingPathComponent("firebase-debug.log")
        try Data("SYNTHETIC session https://auth.firebase.tools/login?session=SYNTH".utf8).write(to: debug)
        let cache = s.cli.cliHome.appendingPathComponent(".cache/firebase/runtime")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        XCTAssertFalse(s.cli.hasStoredSignIn)
        let r = await s.cli.signOut()
        XCTAssertEqual(r, SignOutReport(tool: .notNeeded, localRemoved: true))
        XCTAssertEqual(s.launches.all, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: debug.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.cliHome.path))
        // And directly (startup, quitting).
        try FileManager.default.createDirectory(at: s.cli.work, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: debug)
        XCTAssertTrue(s.cli.removeLocalFiles())
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.cli.work.path))
    }

    func testLoggedCommandsHoldNoOutput() async throws {
        let s = try make(tool: { _ in "#!/bin/sh\necho \"ya29.SYNTHETICsecret refresh 1//SYNTHrefresh\"\necho \"err SYNTHerr\" >&2\nexit 3\n" })
        let o = try await s.cli.cli(["projects:list"])
        XCTAssertEqual(o.code, 3)
        do { _ = try await s.cli.cliJSON(["projects:list"]); XCTFail("should throw") } catch {}
        s.cli.log.flush()
        let text = try String(contentsOf: s.cli.log.file, encoding: .utf8)
        XCTAssertFalse(text.contains("SYNTH"))
        XCTAssertTrue(text.contains("$ firebase projects:list"))
        XCTAssertTrue(text.contains("(exit 3)"))
    }

    // MARK: - Reading and deleting the remote copy (in-memory transport)

    static let project = "arc-lifeboat-abc123"
    static let uid = "AbCdEfGhIjKlMnOpQrSt1234"
    static let prefix = "projects/\(project)/databases/(default)/documents/sync/sidebar/\(uid)"

    static func doc(_ id: String, _ t: String = "2026-12-16T10:00:00.000001Z", fields: Bool = true) -> [String: Any] {
        var d: [String: Any] = ["name": "\(prefix)/\(id)", "createTime": t, "updateTime": t]
        if fields { d["fields"] = ["title": ["stringValue": "Work"]] }
        return d
    }
    static func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
    static let noChildren = (200, json([String: Any]()))

    func list(_ respond: @escaping Responder) async throws -> (RemoteListing, Setup) {
        let s = try make(respond: respond)
        try storeSignIn(s)
        let l = try await s.cli.listSidebarCopy(projectID: CLITests.project, uid: CLITests.uid)
        return (l, s)
    }

    func testFullDocumentsAreKept() async throws {
        let (l, _) = try await list { _, url in
            url.contains(":listCollectionIds") ? CLITests.noChildren
                : (200, CLITests.json(["documents": [CLITests.doc("a"), CLITests.doc("b")]]))
        }
        XCTAssertNil(l.uncertain)
        XCTAssertEqual(l.documents.map(\.id), ["a", "b"])
        let first = try JSONSerialization.jsonObject(with: l.documents[0].json) as? [String: Any]
        XCTAssertNotNil(first?["fields"] as? [String: Any])
    }

    func testMalformedSecondPageIsUncertain() async throws {
        let (l, _) = try await list { _, url in
            if url.contains(":listCollectionIds") { return CLITests.noChildren }
            if url.contains("pageToken=p2") { return (200, Data("{not json".utf8)) }
            return (200, CLITests.json(["documents": [CLITests.doc("a")], "nextPageToken": "p2"]))
        }
        XCTAssertNotNil(l.uncertain)
        XCTAssertEqual(l.documents, [])
    }

    func testWrongTypesAreUncertain() async throws {
        for bad: Any in [["documents": "x"], ["documents": [["name": 3]]], ["documents": [CLITests.doc("a")], "nextPageToken": 7],
                         ["documents": [["name": "\(CLITests.prefix)/a", "updateTime": "t", "createTime": "t", "fields": "x"]]]] {
            let (l, _) = try await list { _, url in
                url.contains(":listCollectionIds") ? CLITests.noChildren : (200, CLITests.json(bad))
            }
            XCTAssertNotNil(l.uncertain, "\(bad)")
        }
    }

    func testRepeatedPageTokenIsUncertain() async throws {
        let (l, _) = try await list { _, url in
            url.contains(":listCollectionIds") ? CLITests.noChildren
                : (200, CLITests.json(["documents": [], "nextPageToken": "same"]))
        }
        XCTAssertNotNil(l.uncertain)
    }

    func testMissingDocumentIsUncertain() async throws {
        let (l, _) = try await list { _, url in
            url.contains(":listCollectionIds") ? CLITests.noChildren
                : (200, CLITests.json(["documents": [["name": "\(CLITests.prefix)/a"]]]))
        }
        XCTAssertNotNil(l.uncertain)
    }

    func testCollectionIdsContinuationIsUncertain() async throws {
        let (l, _) = try await list { _, url in
            url.contains(":listCollectionIds") ? (200, CLITests.json(["collectionIds": [], "nextPageToken": "more"]))
                : (200, CLITests.json(["documents": [CLITests.doc("a")]]))
        }
        XCTAssertNotNil(l.uncertain)
    }

    func testFailedReadThrowsAndIsNeverEmpty() async throws {
        do {
            _ = try await list { _, _ in (503, Data()) }
            XCTFail("a failed read must throw")
        } catch FirebaseError.failed {}
    }

    /// IDs with URL delimiters stay one path segment; the delete is one commit
    /// with the exact names and a precondition per document.
    func testDocumentIDsAreEncodedAndDeleteIsOneCommit() async throws {
        let odd = "item?copy#1%2F"
        let (l, s) = try await list { method, url in
            if url.hasSuffix(":commit") { return (200, CLITests.json(["commitTime": "x"])) }
            return url.contains(":listCollectionIds") ? CLITests.noChildren
                : (200, CLITests.json(["documents": [CLITests.doc(odd), CLITests.doc("b", "2026-12-16T10:00:00.000002Z")]]))
        }
        XCTAssertNil(l.uncertain)
        XCTAssertEqual(l.documents.map(\.id), [odd, "b"])
        let check = s.requests.all.first { $0.url.contains(":listCollectionIds") }!.url
        XCTAssertTrue(check.hasSuffix("/sync/sidebar/\(CLITests.uid)/item%3Fcopy%231%252F:listCollectionIds"), check)

        try await s.cli.deleteSidebarDocuments(projectID: CLITests.project, uid: CLITests.uid, documents: l.documents, lastCheck: { nil })
        let commits = s.requests.all.filter { $0.url.hasSuffix(":commit") }
        XCTAssertEqual(commits.count, 1)
        XCTAssertFalse(s.requests.all.contains { $0.method == "DELETE" })
        let writes = commits[0].body?["writes"] as? [[String: Any]]
        XCTAssertEqual(writes?.count, 2)
        XCTAssertEqual(writes?[0]["delete"] as? String, "\(CLITests.prefix)/\(odd)")
        XCTAssertEqual((writes?[0]["currentDocument"] as? [String: Any])?["updateTime"] as? String, "2026-12-16T10:00:00.000001Z")
        XCTAssertEqual((writes?[1]["currentDocument"] as? [String: Any])?["updateTime"] as? String, "2026-12-16T10:00:00.000002Z")
    }

    func testRefusedCommitThrows() async throws {
        let (l, s) = try await list { _, url in
            if url.hasSuffix(":commit") { return (400, CLITests.json(["error": ["message": "FAILED_PRECONDITION"]])) }
            return url.contains(":listCollectionIds") ? CLITests.noChildren
                : (200, CLITests.json(["documents": [CLITests.doc("a")]]))
        }
        do {
            try await s.cli.deleteSidebarDocuments(projectID: CLITests.project, uid: CLITests.uid, documents: l.documents, lastCheck: { nil })
            XCTFail("should throw")
        } catch FirebaseError.failed(let m) {
            XCTAssertTrue(m.contains("none were deleted"))
        }
    }

    func testDeleteRefusesDocumentsOutsideTheCollection() async throws {
        let s = try make()
        let outside = RemoteDocument(name: "projects/\(CLITests.project)/databases/(default)/documents/sync/other/x", updateTime: "t", json: Data())
        do {
            try await s.cli.deleteSidebarDocuments(projectID: CLITests.project, uid: CLITests.uid, documents: [outside], lastCheck: { nil })
            XCTFail("should refuse")
        } catch {}
        XCTAssertEqual(s.requests.all.count, 0)
    }

    func testMalformedEmailConfigIsAnError() async throws {
        let s = try make(respond: { _, _ in (200, Data("[1,2]".utf8)) })
        try storeSignIn(s)
        if case .error = await s.cli.emailSignIn(projectID: CLITests.project) {} else { XCTFail("must be an error") }
        let s2 = try make(respond: { _, _ in (200, CLITests.json(["signIn": ["email": ["enabled": "yes"]]])) })
        try storeSignIn(s2)
        if case .error = await s2.cli.emailSignIn(projectID: CLITests.project) {} else { XCTFail("must be an error") }
        let s3 = try make(respond: { _, _ in (200, CLITests.json(["signIn": ["email": ["enabled": true, "passwordRequired": true]]])) })
        try storeSignIn(s3)
        let on = await s3.cli.emailSignIn(projectID: CLITests.project)
        XCTAssertEqual(on, .on)
    }
}
