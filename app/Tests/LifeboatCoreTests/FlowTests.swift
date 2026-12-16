import XCTest
@testable import LifeboatCore

/// The flow with the fake Firebase and a stub script (no real Arc, no app
/// bundle): order of calls, waits, confirmations, and sign-out on every ending.
@MainActor
final class FlowTests: XCTestCase {
    /// A stand-in for the lifeboat script that prints the events the app reads.
    /// Files in its HOME change what it does: install-mode, restore-fails,
    /// updates-off-fails.
    static let stub = """
    echo "$*" >> "$HOME/calls"
    case "$1" in
      status)
        echo "@lifeboat status arc_installed=1"
        echo "@lifeboat status arc_original=1"
        echo "@lifeboat status arc_data=1"
        echo "@lifeboat status arc_running=closed"
        echo "@lifeboat status latest_backup=$(cat "$HOME/latest" 2>/dev/null)"
        echo "@lifeboat status backup_spaces=3"
        echo "@lifeboat status backup_items=12" ;;
      backup)
        echo "@lifeboat step Backing up Arc"
        mkdir -p "$HOME/Arc-Lifeboat-Backup-x"
        echo "$HOME/Arc-Lifeboat-Backup-x" > "$HOME/latest"
        echo "@lifeboat result backup_path=$HOME/Arc-Lifeboat-Backup-x"
        echo "@lifeboat result backup_spaces=3"
        echo "@lifeboat result backup_items=12" ;;
      install)
        [ -f "$2" ] || { echo "@lifeboat error no config"; exit 1; }
        p=$(plutil -extract PROJECT_ID raw "$2")
        case "$(cat "$HOME/install-mode" 2>/dev/null)" in
          staging-once)
            : > "$HOME/install-mode"
            echo "@lifeboat result failed_stage=staging"
            echo "@lifeboat error Could not make a folder beside Arc"; exit 1 ;;
          staging)
            echo "@lifeboat result failed_stage=staging"
            echo "@lifeboat error Could not make a folder beside Arc"; exit 1 ;;
          put-back)
            echo "@lifeboat result failed_stage=put_back"
            echo "@lifeboat warn Your previous Arc is kept at $HOME/Arc.previous.app"
            echo "@lifeboat result previous_app=$HOME/Arc.previous.app"
            echo "@lifeboat error Could not put the previous Arc back"; exit 1 ;;
          trash-failed)
            echo "@lifeboat warn Your previous Arc is kept at $HOME/Arc.previous.app"
            echo "@lifeboat result previous_app=$HOME/Arc.previous.app"
            echo "@lifeboat result installed_project=$p"
            echo "@lifeboat result updates=off" ;;
          updates-skipped)
            echo "@lifeboat result installed_project=$p"
            echo "@lifeboat warn Arc is open, so its automatic updates were not switched off."
            echo "@lifeboat result updates=skipped" ;;
          *)
            echo "@lifeboat result installed_project=$p"
            echo "@lifeboat result updates=off" ;;
        esac ;;
      updates-off)
        [ -f "$HOME/updates-off-fails" ] && { echo "@lifeboat error Could not write Arc's settings"; exit 1; }
        echo "@lifeboat ok Updates off" ;;
      restore-sidebar)
        [ "$2" = "--yes" ] || { echo "@lifeboat error Needs confirmation"; exit 1; }
        [ -f "$HOME/restore-fails" ] && { echo "@lifeboat error Restore failed"; exit 1; }
        echo "@lifeboat result restored_spaces=3"
        echo "@lifeboat result kept=$HOME/StorableSidebar.json.before-lifeboat-x" ;;
    esac
    """

    final class Quiet: SystemActions, @unchecked Sendable {
        var opened: [URL] = []
        func arcRunning() -> Bool? { false }
        func quitArc() {}
        func openArc() {}
        func openURL(_ url: URL) { opened.append(url) }
        func installRosetta() async -> Bool { false }
        func openAppManagementSettings() {}
    }

    func makeFlow(mode: String, install: String? = nil, files: [String] = []) throws -> (SetupFlow, TestDir, Quiet) {
        let dir = try TestDir()
        let home = dir.path + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        if let install { try Data(install.utf8).write(to: URL(fileURLWithPath: home + "/install-mode")) }
        for f in files { FileManager.default.createFile(atPath: home + "/" + f, contents: nil) }
        let script = dir.url.appendingPathComponent("stub.sh")
        try Data(FlowTests.stub.utf8).write(to: script)
        var e = dir.scratchEnv()
        e["LIFEBOAT_SCRIPT"] = script.path
        e["LIFEBOAT_FAKE_FIREBASE_MODE"] = mode
        let env = try AppEnvironment.load(e, bundledScript: nil)
        let log = Log(directory: env.logDir)
        let sys = Quiet()
        let flow = SetupFlow(env: env, log: log, script: ScriptRunner(env: env, log: log),
                             firebase: FakeFirebase(logFile: env.fakeFirebaseLog!, mode: mode), system: sys)
        return (flow, dir, sys)
    }

    static let yes: [SetupFlow.Screen: SetupFlow.Choice] = [
        .signInIntro: .go, .confirmReplaceArc: .go, .openArc: .alternate, .confirmRestore: .go,
        .confirmRemoteClear: .go, .remoteManual: .go, .openArcAgain: .go, .appManagement: .go,
    ]

    func begin(_ flow: SetupFlow, _ location: DatabaseLocation = .europe) async {
        await flow.startUp()
        XCTAssertTrue(flow.ready)
        flow.start(email: "me@example.com", password: "password123", location: location)
    }

    /// Answers each question as it comes; stops at an end screen. Returns the
    /// screens that asked.
    @discardableResult
    func drive(_ flow: SetupFlow, answers: [SetupFlow.Screen: SetupFlow.Choice]) async -> [SetupFlow.Screen] {
        var seen: [SetupFlow.Screen] = []
        for _ in 0..<3000 {
            switch flow.screen {
            case .finished, .failed, .cancelled: return seen
            case let s where answers[s] != nil:
                if seen.last != s { seen.append(s) }
                flow.choose(answers[s]!)
            default: break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the flow did not end; screen \(flow.screen)")
        return seen
    }

    func calls(_ dir: TestDir) -> [String] {
        ((try? String(contentsOfFile: dir.path + "/fake.log", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
    func names(_ dir: TestDir) -> [String] { calls(dir).map { $0.split(separator: " ").first.map(String.init) ?? "" } }
    func scriptCalls(_ dir: TestDir) -> [String] {
        ((try? String(contentsOfFile: dir.path + "/home/calls", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    // MARK: - Whole runs

    func testFullRunWithSpacesBroughtBack() async throws {
        let (flow, dir, sys) = try makeFlow(mode: "normal")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(names(dir), ["prepare", "signIn", "createProject", "addFirebase", "addFirebase", "createAppleApp",
                                    "downloadConfig", "enableFirestore", "createDatabase", "emailSignIn",
                                    "emailSignIn", "emailSignIn", "disableSignUp", "createAccount",
                                    "deployRules", "listSidebarCopy", "deleteSidebarDocuments", "listSidebarCopy", "signOut"])
        let all = calls(dir).joined(separator: "\n")
        XCTAssertTrue(all.contains(" eur3"))
        XCTAssertTrue(all.contains("pinned=true"))
        XCTAssertFalse(all.contains("password123"))
        XCTAssertTrue(all.contains("sync/sidebar/FakeUid0123456789abcdefXYZ n=2 fakeA,fakeB"))
        XCTAssertEqual(flow.signOutReport, SignOutReport(tool: .signedOut, localRemoved: true))
        XCTAssertNil(flow.cloudCheck)
        XCTAssertTrue(seen.contains(.openArcAgain))
        XCTAssertEqual(flow.updatesOff, true)
        // The backup shown is the backup restored.
        let backup = dir.path + "/home/Arc-Lifeboat-Backup-x"
        XCTAssertEqual(flow.pinnedBackup, backup)
        XCTAssertTrue(scriptCalls(dir).contains("restore-sidebar --yes \(backup)"))
        // The documents were saved whole, privately, in the backup, before the delete.
        XCTAssertTrue(flow.exportPath.hasPrefix(backup + "/firestore-sidebar-"))
        let attrs = try FileManager.default.attributesOfItem(atPath: flow.exportPath)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let export = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: flow.exportPath))) as? [String: Any]
        let docs = export?["documents"] as? [[String: Any]]
        XCTAssertEqual(docs?.count, 2)
        XCTAssertEqual(((docs?[1]["fields"] as? [String: Any])?["title"] as? [String: Any])?["stringValue"] as? String, "Research")
        XCTAssertEqual(sys.opened.first, Firebase.consoleURL())
        flow.log.flush()
        XCTAssertFalse(try String(contentsOf: flow.log.file, encoding: .utf8).contains("password123"))
    }

    func testSpacesFineSkipsRestore() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        await begin(flow, .unitedStates)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(names(dir).contains("listSidebarCopy"))
        XCTAssertTrue(calls(dir).joined().contains(" nam5"))
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    // MARK: - The copy in the database

    func testEmptyRemoteDeletesNothing() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,remote-empty")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
        XCTAssertNil(flow.cloudCheck)
        XCTAssertTrue(seen.contains(.openArcAgain))
    }

    func testUncertainRemoteDeletesNothingAndWarns() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,remote-uncertain")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertTrue(seen.contains(.remoteManual))
        XCTAssertFalse(seen.contains(.confirmRemoteClear))
        XCTAssertFalse(seen.contains(.openArcAgain))
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("deleted nothing"))
        XCTAssertTrue(c.contains("don't open Arc yet"))
        XCTAssertTrue(c.contains("StorableSidebar.json.before-lifeboat-x"))
    }

    /// Same count as an empty default, but real spaces: the user keeps them.
    func testKeepingRemoteDeletesNothingAndKeepsTheWarning() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        await begin(flow)
        var a = FlowTests.yes
        a[.confirmRemoteClear] = .cancel
        let seen = await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(flow.remoteCount, 2)
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
        XCTAssertFalse(seen.contains(.openArcAgain))
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("You kept the 2 documents"))
        XCTAssertTrue(c.contains(flow.exportPath))
    }

    func testCancelAtTheManualStepKeepsTheWarning() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,remote-uncertain")
        await begin(flow)
        var a = FlowTests.yes
        a[.remoteManual] = .cancel
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertNotNil(flow.cloudCheck)
        XCTAssertNotNil(flow.unresolved)
    }

    func testRefusedDeleteDeletesNothingAndSaysWhereTheCopyIs() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,delete-conflict")
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(names(dir).filter { $0 == "listSidebarCopy" }.count, 2)
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("None of the 2 documents were deleted"))
        XCTAssertTrue(c.contains(flow.exportPath))
    }

    /// The answer to the delete is lost but it did happen: checked by reading again.
    /// The answer to the delete is lost: even if the copy then reads as gone, a
    /// delete without a clear answer never ends on "open Arc".
    func testLostAnswerNeverEndsOnOpenArc() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,delete-lost")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(seen.contains(.openArcAgain))
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("did not get a clear answer"))
        XCTAssertTrue(c.contains("don't open Arc yet"))
    }

    func testNewDocumentAfterTheDeleteIsReported() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,remote-new")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(seen.contains(.openArcAgain))
        XCTAssertTrue(try XCTUnwrap(flow.cloudCheck).contains("1 new documents appeared"))
    }

    func testReadErrorAfterTheRestoreIsAWarningNotSuccess() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,list-error")
        await begin(flow)
        let seen = await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(seen.contains(.openArcAgain))
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
        let c = try XCTUnwrap(flow.cloudCheck)
        XCTAssertTrue(c.contains("Fake listing failure"))
        XCTAssertTrue(c.contains("StorableSidebar.json.before-lifeboat-x"))
    }

    func testFailedLocalRestoreTouchesNothingRemote() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", files: ["restore-fails"])
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("Restore failed"))
        XCTAssertFalse(names(dir).contains("listSidebarCopy"))
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    // MARK: - Stopping

    func testCancelAtSignInSignsOutAndChangesNothing() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        await begin(flow)
        await drive(flow, answers: [.signInIntro: .cancel])
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(calls(dir), ["prepare", "signOut stored=false"])
        XCTAssertTrue(flow.signOutMessage.hasPrefix("Lifeboat is not signed in to Google."))
        XCTAssertFalse(scriptCalls(dir).contains { $0.hasPrefix("install") || $0.hasPrefix("backup") })
    }

    func testRefusingToReplaceArcStopsBeforeInstall() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        await begin(flow)
        var a = FlowTests.yes
        a[.confirmReplaceArc] = .cancel
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertFalse(scriptCalls(dir).contains { $0.hasPrefix("install") })
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    func testFailureSignsOut() async throws {
        let (flow, dir, _) = try makeFlow(mode: "fail-database")
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("Fake database failure."))
        XCTAssertEqual(flow.steps[.database], .failed)
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
        XCTAssertFalse(names(dir).contains("createAccount"))
    }

    func testCancelWhileWaitingForEmailSignIn() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        await begin(flow)
        for _ in 0..<2000 where flow.screen != .waitingEmailSignIn {
            if flow.screen == .signInIntro { flow.choose(.go) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(flow.screen, .waitingEmailSignIn)
        flow.cancel()
        for _ in 0..<500 where flow.screen != .cancelled { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertFalse(names(dir).contains("createAccount"))
        XCTAssertFalse(names(dir).contains("disableSignUp"))
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    /// Quitting while the sign-in runs: the run stops, signs out, and only then
    /// does stopForQuit return.
    func testQuitDuringSignInStopsAndSignsOut() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,slow-signin")
        XCTAssertEqual(flow.quitPolicy, .idle)
        await begin(flow)
        for _ in 0..<2000 where !names(dir).contains("signIn") {
            if flow.screen == .signInIntro { flow.choose(.go) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(flow.quitPolicy, .running)
        await flow.stopForQuit()
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
        XCTAssertFalse(flow.firebase.hasStoredSignIn)
        XCTAssertEqual(flow.quitPolicy, .idle)
    }

    /// Cancelling (Cancel or quitting) while the sign-out is awaited does not
    /// stop the sign-out, and the end screen has its real result.
    func testCancelWhileSignOutIsAwaited() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,slow-logout,slow-signin")
        await begin(flow)
        for _ in 0..<2000 where !names(dir).contains("signIn") {
            if flow.screen == .signInIntro { flow.choose(.go) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        flow.cancel()                                   // the run stops and starts signing out
        for _ in 0..<2000 where !names(dir).contains("signOut") { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(flow.quitPolicy, .running, "a sign-out under way keeps a quit waiting")
        // A second stop (a second quit) while the sign-out is awaited.
        async let first: Void = flow.stopForQuit()
        async let second: Void = flow.stopForQuit()
        _ = await (first, second)
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertFalse(calls(dir).contains("signOut interrupted"))
        XCTAssertEqual(calls(dir).filter { $0.hasPrefix("signOut") }, ["signOut stored=true"])
        XCTAssertEqual(flow.signOutReport, SignOutReport(tool: .signedOut, localRemoved: true))
        XCTAssertEqual(flow.quitPolicy, .idle)
    }

    // MARK: - Start-up

    func testEarlierSignInIsSignedOutBeforeStart() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,stale,slow-logout")
        XCTAssertTrue(flow.firebase.hasStoredSignIn)
        let t = Task { await flow.startUp() }
        for _ in 0..<500 where !names(dir).contains("signOut") { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(flow.ready)
        XCTAssertEqual(flow.quitPolicy, .running, "quitting waits for the startup sign-out")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(flow.screen, .welcome, "Start does nothing until the cleanup is done")
        await t.value
        XCTAssertTrue(flow.ready)
        XCTAssertEqual(flow.quitPolicy, .idle)
        XCTAssertFalse(flow.firebase.hasStoredSignIn)
        XCTAssertEqual(calls(dir), ["signOut stored=true"])
        XCTAssertTrue(flow.startupNote.contains("earlier run"))
    }

    func testLeftoverFilesThatCannotBeRemovedBlockStart() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,local-stuck")
        await flow.startUp()
        XCTAssertFalse(flow.ready)
        XCTAssertTrue(flow.startupNote.contains("Application Support/Lifeboat/firebase"))
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(calls(dir), [])
    }

    // MARK: - Reports

    func testFailedLogoutIsReportedAndRemembered() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,logout-fails")
        await begin(flow)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(flow.signOutReport?.clean, false)
        XCTAssertTrue(flow.signOutMessage.contains("could not sign out"))
        XCTAssertTrue(flow.signOutMessage.contains("myaccount.google.com/permissions"))
        // Kept for the next start, and shown there.
        let file = flow.env.supportDir.appendingPathComponent("reminder.txt")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("myaccount.google.com/permissions"))
        let again = SetupFlow(env: flow.env, log: flow.log, script: flow.script,
                              firebase: FakeFirebase(logFile: flow.env.fakeFirebaseLog!, mode: "normal"), system: Quiet())
        await again.startUp()
        XCTAssertTrue(again.reminder.contains("myaccount.google.com/permissions"))
        again.dismissReminder()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSignOutTextKeepsGoogleAndThisMacApart() {
        let notRemoved = SetupFlow.signOutText(SignOutReport(tool: .signedOut, localRemoved: false))
        XCTAssertTrue(notRemoved.hasPrefix("Lifeboat signed out of Google."))
        XCTAssertTrue(notRemoved.contains("could not remove"))
        let unconfirmed = SetupFlow.signOutText(SignOutReport(tool: .unconfirmed, localRemoved: true))
        XCTAssertTrue(unconfirmed.contains("may still be listed"))
        XCTAssertTrue(unconfirmed.contains("Nothing of the Firebase tool's sign-in is left on this Mac."))
    }

    func testEmailSignInErrorsStopBeforeTheAccount() async throws {
        let (flow, dir, _) = try makeFlow(mode: "email-error")
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("HTTP 403: fake"))
        XCTAssertEqual(names(dir).filter { $0 == "emailSignIn" }.count, 3)
        XCTAssertFalse(names(dir).contains("disableSignUp"))
        XCTAssertFalse(names(dir).contains("createAccount"))
    }

    func testSignUpsLeftOnGetInstructions() async throws {
        let (flow, dir, _) = try makeFlow(mode: "fail-signup")
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("Fake sign-up switch failure."))
        XCTAssertFalse(names(dir).contains("createAccount"))
        XCTAssertTrue(flow.signUpWarning?.contains("Enable create (sign-up)") == true)
        XCTAssertNotNil(flow.unresolved)
    }

    // MARK: - Install stages

    func testInstallBlockedThenAllowedRetries() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "staging-once")
        await begin(flow)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(scriptCalls(dir).filter { $0.hasPrefix("install ") }.count, 2)
        XCTAssertEqual(flow.installProblem, "Could not make a folder beside Arc")
    }

    func testInstallBlockedAndNotAllowedCancels() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "staging")
        await begin(flow)
        var a = FlowTests.yes
        a[.appManagement] = .cancel
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(scriptCalls(dir).filter { $0.hasPrefix("install ") }.count, 1)
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    func testPutBackFailureShowsWhereThePreviousArcIs() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "put-back")
        await begin(flow)
        await drive(flow, answers: FlowTests.yes)
        guard case .failed(let m) = flow.screen else { return XCTFail("screen \(flow.screen)") }
        XCTAssertTrue(m.contains(dir.path + "/home/Arc.previous.app"))
        XCTAssertEqual(scriptCalls(dir).filter { $0.hasPrefix("install ") }.count, 1)
    }

    func testPreviousArcKeptAfterASuccessfulInstallIsShown() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "trash-failed")
        await begin(flow)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertTrue(flow.notes.contains { $0.contains(dir.path + "/home/Arc.previous.app") })
    }

    func testUpdatesSkippedAreSwitchedOffAfterwards() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "updates-skipped")
        await begin(flow)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertTrue(scriptCalls(dir).contains("updates-off"))
        XCTAssertEqual(flow.updatesOff, true)
    }

    func testUpdatesThatStayOnAreNotReportedOff() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal", install: "updates-skipped", files: ["updates-off-fails"])
        await begin(flow)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(flow.updatesOff, false)
        XCTAssertTrue(flow.notes.contains { $0.contains("could not be switched off") })
    }
}
