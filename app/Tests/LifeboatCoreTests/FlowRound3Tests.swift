import XCTest
@testable import LifeboatCore

/// Round-3 reproductions at the flow level: the export is checked again right
/// before the delete, and every warning path keeps a persistent reminder.
@MainActor
extension FlowTests {
    // MARK: - (1) The saved copy must be intact when the delete starts

    /// Runs to the delete confirmation, changes the export with `tamper`, then
    /// confirms. Nothing may be deleted.
    func runWithTamperedExport(_ tamper: (String) throws -> Void) async throws -> (SetupFlow, TestDir) {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        await begin(flow)
        var tampered = false
        for _ in 0..<3000 {
            switch flow.screen {
            case .finished, .failed, .cancelled: return (flow, dir)
            case .confirmRemoteClear where !tampered:
                tampered = true
                try tamper(flow.exportPath)
                flow.choose(.go)
            case let s where FlowTests.yes[s] != nil:
                flow.choose(FlowTests.yes[s]!)
            default: break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("did not end")
        return (flow, dir)
    }

    func assertNothingDeleted(_ flow: SetupFlow, _ dir: TestDir, _ line: UInt = #line) {
        XCTAssertEqual(flow.screen, .finished, line: line)
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"), line: line)
        let c = flow.cloudCheck ?? ""
        XCTAssertTrue(c.contains("nothing was deleted"), c, line: line)
        XCTAssertTrue(c.contains("don't open Arc yet"), line: line)
    }

    /// Repro: the export replaced with "{}" while the prompt was open.
    func testExportReplacedWhileAskingStopsTheDelete() async throws {
        let (flow, dir) = try await runWithTamperedExport { try Data("{}".utf8).write(to: URL(fileURLWithPath: $0)) }
        assertNothingDeleted(flow, dir)
    }

    func testExportTruncatedStopsTheDelete() async throws {
        let (flow, dir) = try await runWithTamperedExport { p in
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: p))
            try h.truncate(atOffset: 10)
            try h.close()
        }
        assertNothingDeleted(flow, dir)
    }

    func testExportRemovedStopsTheDelete() async throws {
        let (flow, dir) = try await runWithTamperedExport { try FileManager.default.removeItem(atPath: $0) }
        assertNothingDeleted(flow, dir)
        XCTAssertTrue(flow.cloudCheck!.contains("is missing"))
    }

    /// Same names and times, one field changed, same length.
    func testExportFieldChangedStopsTheDelete() async throws {
        let (flow, dir) = try await runWithTamperedExport { p in
            let text = try String(contentsOfFile: p, encoding: .utf8)
            XCTAssertTrue(text.contains("Research"))
            try Data(text.replacingOccurrences(of: "Research", with: "Researcx").utf8).write(to: URL(fileURLWithPath: p))
        }
        assertNothingDeleted(flow, dir)
    }

    func testExportPermissionsChangedStopsTheDelete() async throws {
        let (flow, dir) = try await runWithTamperedExport {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: $0)
        }
        assertNothingDeleted(flow, dir)
    }

    // MARK: - (2) A malformed answer after a lost commit answer

    func testUnreadableRereadAfterLostAnswerKeepsTheWarning() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,delete-lost,reread-uncertain")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(seen.contains(.openArcAgain))
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("could not read the copy again"))
        XCTAssertTrue(c.contains("don't open Arc yet"))
    }

    // MARK: - (4) Every warning is kept for the next start

    func reminderText(_ flow: SetupFlow) -> String {
        (try? String(contentsOf: flow.env.supportDir.appendingPathComponent("reminder.txt"), encoding: .utf8)) ?? ""
    }

    /// Repro: quitting while waiting for Email/Password gave no warning.
    func testQuitWhileWaitingForTheProviderWarnsAboutSignUps() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal")
        await begin(flow)
        for _ in 0..<2000 where flow.screen != .waitingEmailSignIn {
            if flow.screen == .signInIntro { flow.choose(.go) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await flow.stopForQuit()
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertTrue(flow.signUpWarning?.contains("Enable create (sign-up)") == true)
        XCTAssertTrue(flow.unresolved?.contains("Sign-ups may still be on") == true)
        XCTAssertTrue(reminderText(flow).contains("Sign-ups may still be on"))
    }

    func testVerifiedSignUpsOffLeaveNoWarning() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,remote-empty")
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertNil(flow.signUpWarning)
        XCTAssertNil(flow.unresolved)
        XCTAssertEqual(reminderText(flow), "")
    }

    /// Repro: a failed startup sign-out was shown but not kept, and quitting was silent.
    func testFailedStartupSignOutIsKept() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,stale,logout-fails")
        await flow.startUp()
        XCTAssertEqual(flow.quitPolicy, .idle)
        XCTAssertNotNil(flow.unresolved, "the quit dialog has something to show")
        XCTAssertTrue(reminderText(flow).contains("myaccount.google.com/permissions"))
    }

    func testEarlierRemindersAreKeptUntilDismissed() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,logout-fails")
        let file = flow.env.supportDir.appendingPathComponent("reminder.txt")
        try FileManager.default.createDirectory(at: flow.env.supportDir, withIntermediateDirectories: true)
        try Data("An earlier warning about project arc-lifeboat-old.".utf8).write(to: file)
        await begin(flow)
        XCTAssertTrue(flow.reminder.contains("arc-lifeboat-old"))
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        let text = reminderText(flow)
        XCTAssertTrue(text.contains("arc-lifeboat-old"))
        XCTAssertTrue(text.contains("could not sign out"))
    }

    func testAReminderThatCannotBeSavedIsReported() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,logout-fails")
        // A folder where the reminder file should be: the write fails.
        try FileManager.default.createDirectory(at: flow.env.supportDir.appendingPathComponent("reminder.txt"),
                                                withIntermediateDirectories: true)
        await begin(flow)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertTrue(flow.notes.contains { $0.contains("could not save this for the next time") })
    }
}
