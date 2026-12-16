import XCTest
@testable import LifeboatCore

/// Round-4 review reproductions.
extension CLITests {
    /// Repro: a sign-in refresh after the confirmation let the export change
    /// before the commit was sent. The refresh here is the real one (the tool
    /// runs `projects:list`), and the stand-in tool shrinks the export to two
    /// bytes while it runs.
    func testExportChangedDuringTheRefreshStopsTheCommit() async throws {
        let s = try make(tool: { dir in
            "#!/bin/sh\necho \"$*\" >> '\(dir.path)/ran'\nprintf 'xx' > '\(dir.path)/export.json'\nexit 0\n"
        }, respond: { _, url in
            url.hasSuffix(":commit") ? (200, CLITests.json(["commitTime": "x"])) : (500, Data())
        })
        // An expired token: the delete must refresh it first.
        try Data(#"{"tokens":{"access_token":"SYNTHETIC","expires_at":0}}"#.utf8).write(to: s.cli.configstore)
        let export = s.dir.path + "/export.json"
        let content = Data(#"{"documents":[{"name":"a"}]}"#.utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: export, contents: content, attributes: [.posixPermissions: 0o600]))
        let digest = try FirebaseCLI.sha256Hex(URL(fileURLWithPath: export))
        let doc = RemoteDocument(name: "\(CLITests.prefix)/a", updateTime: "2026-12-16T10:00:00.000001Z", json: Data())
        do {
            try await s.cli.deleteSidebarDocuments(projectID: CLITests.project, uid: CLITests.uid, documents: [doc]) {
                SetupFlow.exportProblem(path: export, size: content.count, digest: digest)
            }
            XCTFail("the commit must not be sent")
        } catch FirebaseError.failed(let m) {
            XCTAssertEqual(m, "has changed")
        }
        XCTAssertEqual(s.ran, "projects:list --json\n", "the refresh ran")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: export)).count, 2)
        XCTAssertFalse(s.requests.all.contains { $0.url.hasSuffix(":commit") }, "no commit was sent")
    }

    /// The same file, unchanged through the refresh: the commit goes out.
    func testUnchangedExportLetsTheCommitGo() async throws {
        let s = try make(respond: { _, url in
            url.hasSuffix(":commit") ? (200, CLITests.json(["commitTime": "x"])) : (500, Data())
        })
        try Data(#"{"tokens":{"access_token":"SYNTHETIC","expires_at":0}}"#.utf8).write(to: s.cli.configstore)
        let export = s.dir.path + "/export.json"
        let content = Data("{}".utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: export, contents: content, attributes: [.posixPermissions: 0o600]))
        let digest = try FirebaseCLI.sha256Hex(URL(fileURLWithPath: export))
        let doc = RemoteDocument(name: "\(CLITests.prefix)/a", updateTime: "2026-12-16T10:00:00.000001Z", json: Data())
        try await s.cli.deleteSidebarDocuments(projectID: CLITests.project, uid: CLITests.uid, documents: [doc]) {
            SetupFlow.exportProblem(path: export, size: content.count, digest: digest)
        }
        XCTAssertEqual(s.requests.all.filter { $0.url.hasSuffix(":commit") }.count, 1)
    }
}

@MainActor
extension FlowTests {
    /// The flow side of the same repro: the export shrinks to two bytes during
    /// the delete's own wait. No commit, and never "open Arc".
    func testExportChangedDuringTheDeleteNeverEndsOnOpenArc() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        let backup = dir.path + "/home/Arc-Lifeboat-Backup-x"
        (flow.firebase as! FakeFirebase).duringDelete = {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: backup)) ?? []
            for n in names where n.hasPrefix("firestore-sidebar-") {
                try? Data("xx".utf8).write(to: URL(fileURLWithPath: backup + "/" + n))
            }
        }
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertTrue(calls(dir).contains("deleteSidebarDocuments not sent"))
        XCTAssertFalse(seen.contains(.openArcAgain))
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("has changed, so nothing was deleted"))
        XCTAssertTrue(c.contains("None of the 2 documents were deleted"))
        XCTAssertTrue(c.contains("don't open Arc yet"))
    }
}

@MainActor
extension FlowTests {
    func waitFor(_ flow: SetupFlow, _ ok: (SetupFlow.Screen) -> Bool) async {
        for _ in 0..<3000 where !ok(flow.screen) { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    /// Repro: an older reminder is dismissed, then the run is cancelled at the
    /// sign-in introduction. The failed startup sign-out must survive in the
    /// quit summary and in the reminder at the next launch.
    func testDismissingAnOlderReminderKeepsTheNewStartupWarning() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,stale,logout-fails")
        let file = flow.env.supportDir.appendingPathComponent("reminder.txt")
        try FileManager.default.createDirectory(at: flow.env.supportDir, withIntermediateDirectories: true)
        try Data("An earlier warning about project arc-lifeboat-old.".utf8).write(to: file)
        await flow.startUp()
        XCTAssertTrue(flow.reminder.contains("arc-lifeboat-old"))
        XCTAssertFalse(flow.reminder.contains("permissions"), "the new warning is shown apart, not under the button")
        flow.dismissReminder()
        XCTAssertEqual(flow.reminder, "")
        XCTAssertFalse(reminderText(flow).contains("arc-lifeboat-old"), "what was shown is gone")
        XCTAssertTrue(reminderText(flow).contains("myaccount.google.com/permissions"), "what was added since stays")

        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await waitFor(flow) { $0 == .signInIntro }
        flow.cancel()
        await waitFor(flow) { s in switch s { case .finished, .failed, .cancelled: return true; default: return false } }
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(flow.quitPolicy, .idle)
        XCTAssertTrue(flow.unresolved?.contains("myaccount.google.com/permissions") == true, "the quit warning keeps it")
        XCTAssertTrue(reminderText(flow).contains("myaccount.google.com/permissions"), "the file keeps it")

        // A fresh launch, with no sign-in left this time.
        let log = Log(directory: flow.env.logDir)
        let next = SetupFlow(env: flow.env, log: log, script: ScriptRunner(env: flow.env, log: log),
                             firebase: FakeFirebase(logFile: flow.env.fakeFirebaseLog!, mode: "normal"), system: Quiet())
        await next.startUp()
        XCTAssertTrue(next.reminder.contains("myaccount.google.com/permissions"))
        XCTAssertFalse(next.reminder.contains("arc-lifeboat-old"))
    }

    /// An older entry with the same words as the new warning: dismissing the
    /// older one keeps the new one.
    func testDismissingAnOlderSameTextEntryKeepsTheNewOne() async throws {
        let (first, _, _) = try makeFlow(mode: "normal,stale,logout-fails")
        await first.startUp()
        let saved = reminderText(first)
        XCTAssertTrue(saved.contains("myaccount.google.com/permissions"))
        let log = Log(directory: first.env.logDir)
        let next = SetupFlow(env: first.env, log: log, script: ScriptRunner(env: first.env, log: log),
                             firebase: FakeFirebase(logFile: first.env.fakeFirebaseLog!, mode: "normal,stale,logout-fails"),
                             system: Quiet())
        await next.startUp()
        XCTAssertEqual(next.reminder, saved, "the older entry is the one shown")
        next.dismissReminder()
        XCTAssertTrue(reminderText(next).contains("myaccount.google.com/permissions"), "the new one stays")
    }

    /// Without dismissing: a later clean sign-out does not hide the startup one.
    func testALaterCleanSignOutKeepsTheStartupWarning() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,stale,logout-fails")
        await flow.startUp()
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await waitFor(flow) { $0 == .signInIntro }
        flow.cancel()
        await waitFor(flow) { s in switch s { case .finished, .failed, .cancelled: return true; default: return false } }
        XCTAssertTrue(flow.unresolved?.contains("myaccount.google.com/permissions") == true)
    }

    /// The reminder cannot be saved: the failure shows on the welcome screen
    /// and in the quit summary, not only in the end screen's notes.
    func testAnUnsavedStartupWarningIsVisible() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,stale,logout-fails")
        try FileManager.default.createDirectory(at: flow.env.supportDir.appendingPathComponent("reminder.txt"),
                                                withIntermediateDirectories: true)
        await flow.startUp()
        XCTAssertTrue(flow.startupNote.contains("could not save this for the next time"))
        XCTAssertTrue(flow.unresolved?.contains("could not save this for the next time") == true)
        XCTAssertTrue(flow.unresolved?.contains("myaccount.google.com/permissions") == true)
    }

    /// A removed export is reported as unavailable, never as saved.
    func testARemovedExportIsNotCalledSaved() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        let backup = dir.path + "/home/Arc-Lifeboat-Backup-x"
        (flow.firebase as! FakeFirebase).duringDelete = {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: backup)) ?? [] where n.hasPrefix("firestore-sidebar-") {
                try? FileManager.default.removeItem(atPath: backup + "/" + n)
            }
        }
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("is missing: do not rely on it"))
        XCTAssertFalse(c.contains("A full copy"))
    }
}

@MainActor
extension FlowTests {
    /// Round-5 repro: quitting while a slow startup sign-out fails returned
    /// before startup published its warning and saved the reminder.
    func testQuitDuringASlowFailedStartupSignOutKeepsTheWarning() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,stale,logout-fails,slow-logout")
        let startup = Task { await flow.startUp() }
        for _ in 0..<500 where flow.quitPolicy != .running { await Task.yield() }
        XCTAssertEqual(flow.quitPolicy, .running, "quitting during startup goes through stopForQuit")
        await flow.stopForQuit()
        XCTAssertTrue(flow.unresolved?.contains("myaccount.google.com/permissions") == true, "the quit warning has it")
        XCTAssertTrue(reminderText(flow).contains("myaccount.google.com/permissions"), "the reminder is saved")
        await startup.value
    }
}

@MainActor
extension FlowTests {
    /// The same quit race with a reminder that cannot be saved: the quit
    /// warning carries both the account guidance and the save failure.
    func testQuitDuringASlowFailedStartupSignOutWithAnUnwritableReminder() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,stale,logout-fails,slow-logout")
        try FileManager.default.createDirectory(at: flow.env.supportDir.appendingPathComponent("reminder.txt"),
                                                withIntermediateDirectories: true)
        let startup = Task { await flow.startUp() }
        for _ in 0..<500 where flow.quitPolicy != .running { await Task.yield() }
        XCTAssertEqual(flow.quitPolicy, .running)
        await flow.stopForQuit()
        let u = try XCTUnwrap(flow.unresolved, "the quit warning has something to show")
        XCTAssertTrue(u.contains("myaccount.google.com/permissions"))
        XCTAssertTrue(u.contains("could not save this for the next time"))
        await startup.value
    }
}
