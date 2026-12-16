import XCTest
@testable import LifeboatCore

/// One test per round-3 review reproduction (and its close variants):
/// strict list answers, stopping the tool, and proof of removal. The export
/// re-check and the reminders are in FlowTests.
extension CLITests {

    // MARK: - (2) Only documented list answers count

    func listing(_ page: Any) async throws -> RemoteListing {
        let (l, _) = try await list { _, url in
            url.contains(":listCollectionIds") ? CLITests.noChildren : (200, CLITests.json(page))
        }
        return l
    }

    /// Repro: a 200 holding only an unrelated object was taken as empty.
    func testUnrelatedObjectIsUncertainNeverEmpty() async throws {
        let l = try await listing(["unrelated": ["other": true]])
        XCTAssertNotNil(l.uncertain)
    }

    /// Repro: a document whose stringValue is a number was clearable.
    func testWrongValueTypeIsUncertain() async throws {
        var d = CLITests.doc("a")
        d["fields"] = ["title": ["stringValue": 5]]
        let l = try await listing(["documents": [d]])
        XCTAssertNotNil(l.uncertain)
    }

    func testOtherMalformedDocumentsAreUncertain() async throws {
        var badTime = CLITests.doc("a"); badTime["updateTime"] = "yesterday"
        var extraKey = CLITests.doc("a"); extraKey["somethingElse"] = 1
        var numberBool = CLITests.doc("a"); numberBool["fields"] = ["x": ["booleanValue": 1]]
        var twoKinds = CLITests.doc("a"); twoKinds["fields"] = ["x": ["stringValue": "a", "integerValue": "1"]]
        var badInt = CLITests.doc("a"); badInt["fields"] = ["x": ["integerValue": 3]]
        var unknownKind = CLITests.doc("a"); unknownKind["fields"] = ["x": ["vectorValue": [:]]]
        for d in [badTime, extraKey, numberBool, twoKinds, badInt, unknownKind] {
            let l = try await listing(["documents": [d]])
            XCTAssertNotNil(l.uncertain, "\(d)")
            XCTAssertEqual(l.documents, [])
        }
    }

    func testDocumentedShapesAreAccepted() async throws {
        let empty = try await listing([String: Any]())
        XCTAssertNil(empty.uncertain)
        XCTAssertEqual(empty.documents, [])
        var rich = CLITests.doc("a")
        rich["fields"] = [
            "s": ["stringValue": "x"], "b": ["booleanValue": true], "i": ["integerValue": "-12"],
            "d": ["doubleValue": 1.5], "n": ["nullValue": "NULL_VALUE"], "t": ["timestampValue": "2026-12-16T10:00:00Z"],
            "m": ["mapValue": ["fields": ["k": ["arrayValue": ["values": [["stringValue": "y"], ["integerValue": "2"]]]]]]],
            "e": ["arrayValue": [String: Any]()], "g": ["geoPointValue": ["latitude": 1.0, "longitude": 2.0]],
        ]
        let l = try await listing(["documents": [rich]])
        XCTAssertNil(l.uncertain)
        XCTAssertEqual(l.documents.count, 1)
    }

    func testTwoValidPagesAreRead() async throws {
        let (l, _) = try await list { _, url in
            if url.contains(":listCollectionIds") { return CLITests.noChildren }
            if url.contains("pageToken=p2") { return (200, CLITests.json(["documents": [CLITests.doc("b")]])) }
            return (200, CLITests.json(["documents": [CLITests.doc("a")], "nextPageToken": "p2"]))
        }
        XCTAssertNil(l.uncertain)
        XCTAssertEqual(l.documents.map(\.id), ["a", "b"])
    }

    func testUnrelatedNestedCheckAnswerIsUncertain() async throws {
        let (l, _) = try await list { _, url in
            url.contains(":listCollectionIds") ? (200, CLITests.json(["unrelated": true]))
                : (200, CLITests.json(["documents": [CLITests.doc("a")]]))
        }
        XCTAssertNotNil(l.uncertain)
    }

    // MARK: - (3) Stopping the tool

    /// Repro: cancellation that lands before the start still started the tool.
    func testCancelledBeforeStartNeverStartsTheCommand() async throws {
        let s = try make()
        let cli = s.cli
        let t = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await cli.cli(["projects:list"]); return true } catch { return false }
        }
        let ran = await t.value
        XCTAssertFalse(ran)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(s.ran, "")
    }

    func testCancelledBeforeStartNeverStartsTheSignIn() async throws {
        let s = try make()
        let cli = s.cli
        let t = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await cli.signIn { _ in }; return true } catch { return false }
        }
        let ran = await t.value
        XCTAssertFalse(ran)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(s.ran, "")
    }

    /// A tool that ignores SIGTERM (and leaves a child holding its output) is
    /// killed after the grace period when cancelled.
    func testCancelStopsAToolThatIgnoresTerm() async throws {
        let s = try make(tool: { "#!/bin/sh\ntrap '' TERM\necho \"$*\" >> '\($0.path)/ran'\nsleep 8\n" }, stopGrace: 0.5)
        let cli = s.cli
        let t = Task { () -> Bool in
            do { _ = try await cli.cli(["projects:list"], grace: 0.5); return true } catch { return false }
        }
        // Cancel once the tool is running (its marker is written), not on a timer.
        for _ in 0..<500 where s.ran.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(s.ran.isEmpty, "the tool started")
        let cancelled = Date()
        t.cancel()
        let finished = await t.value
        XCTAssertFalse(finished)
        // Grace 0.5 s plus at most 2 s of draining, well before the tool's own 8 s.
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 4.5)
    }

    /// Repro: a logout that ignores SIGTERM outlived its deadline and was
    /// reported as signed out.
    func testLogoutDeadlineIsEnforcedAndNotConfirmed() async throws {
        let s = try make(tool: {
            "#!/bin/sh\ntrap '' TERM\necho \"$*\" >> '\($0.path)/ran'\necho '✔  Logged out from someone@example.com'\nsleep 8\n"
        }, logoutTimeout: 1, stopGrace: 0.5)
        try storeSignIn(s)
        let started = Date()
        let r = await s.cli.signOut()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(r.tool, .unconfirmed)
        XCTAssertFalse(r.clean)
        XCTAssertTrue(r.localRemoved)
    }

    // MARK: - (4) Removal is proven

    /// Repro: a self-referencing entry made the removal look done.
    func testSelfReferencingEntryIsRemovedOrReported() throws {
        let s = try make()
        try? FileManager.default.removeItem(at: s.cli.cliHome)
        try FileManager.default.createSymbolicLink(atPath: s.cli.cliHome.path, withDestinationPath: s.cli.cliHome.path)
        XCTAssertEqual(FirebaseCLI.presence(s.cli.cliHome), .present)
        XCTAssertTrue(s.cli.removeLocalFiles())
        XCTAssertEqual(FirebaseCLI.presence(s.cli.cliHome), .absent)
    }

    func testRemovalThatFailsIsNotReportedAsDone() throws {
        let s = try make()
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: s.cli.root.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.cli.root.path) }
        XCTAssertFalse(s.cli.removeLocalFiles())
    }

    func testUndeterminedPresenceIsNotAbsence() throws {
        let s = try make()
        try storeSignIn(s)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: s.cli.root.path)   // no search permission
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.cli.root.path) }
        XCTAssertEqual(FirebaseCLI.presence(s.cli.cliHome), .unknown)
        XCTAssertFalse(fm.fileExists(atPath: s.cli.cliHome.path), "fileExists cannot tell")
        XCTAssertFalse(FirebaseCLI.confirmedAbsent(s.cli.cliHome))
        XCTAssertTrue(s.cli.hasStoredSignIn)
        XCTAssertFalse(s.cli.removeLocalFiles())
    }
}
