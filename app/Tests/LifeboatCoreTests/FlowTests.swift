import XCTest
@testable import LifeboatCore

/// The flow with the fake Firebase and a stub script (no real Arc, no app
/// bundle): order of calls, waits, confirmations, and sign-out on every ending.
@MainActor
final class FlowTests: XCTestCase {
    /// A stand-in for the lifeboat script that prints the events the app reads.
    /// Files in its HOME change what it does: install-mode, restore-fails.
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
          updates-skipped)
            echo "@lifeboat result installed_project=$p"
            echo "@lifeboat warn Arc is open, so its automatic updates were not switched off."
            echo "@lifeboat result updates=skipped" ;;
          *)
            echo "@lifeboat result installed_project=$p"
            echo "@lifeboat result updates=off" ;;
        esac ;;
      updates-off)
        echo "@lifeboat ok Updates off" ;;
      restore-sidebar)
        [ "$2" = "--yes" ] || { echo "@lifeboat error Needs confirmation"; exit 1; }
        [ -f "$HOME/restore-fails" ] && { echo "@lifeboat error Restore failed"; exit 1; }
        echo "@lifeboat result restored_spaces=3" ;;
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

    func makeFlow(mode: String, install: String? = nil, restoreFails: Bool = false) throws -> (SetupFlow, TestDir, Quiet) {
        let dir = try TestDir()
        let home = dir.path + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        if let install { try Data(install.utf8).write(to: URL(fileURLWithPath: home + "/install-mode")) }
        if restoreFails { FileManager.default.createFile(atPath: home + "/restore-fails", contents: nil) }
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

    /// Answers each question as it comes; stops at an end screen.
    func drive(_ flow: SetupFlow, answers: [SetupFlow.Screen: SetupFlow.Choice]) async {
        for _ in 0..<3000 {
            switch flow.screen {
            case .finished, .failed, .cancelled: return
            case let s where answers[s] != nil:
                flow.choose(answers[s]!)
            default: break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("the flow did not end; screen \(flow.screen)")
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

    func testFullRunWithSpacesBroughtBack() async throws {
        let (flow, dir, sys) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(names(dir), ["prepare", "signIn", "createProject", "addFirebase", "addFirebase", "createAppleApp",
                                    "downloadConfig", "enableFirestore", "createDatabase", "emailSignIn",
                                    "emailSignIn", "emailSignIn", "disableSignUp", "createAccount",
                                    "deployRules", "listSidebarCopy", "deleteSidebarDocuments", "signOut"])
        let all = calls(dir).joined(separator: "\n")
        XCTAssertTrue(all.contains("createDatabase arc-lifeboat-"))
        XCTAssertTrue(all.contains(" eur3"))
        XCTAssertTrue(all.contains("pinned=true"))
        XCTAssertTrue(all.contains("password-length=11"))
        XCTAssertFalse(all.contains("password123"))
        XCTAssertTrue(all.contains("sync/sidebar/FakeUid0123456789abcdefXYZ n=2 fakeA,fakeB"))
        XCTAssertTrue(all.contains("signOut stored=true"))
        XCTAssertEqual(flow.signOutReport, SignOutReport(tool: .signedOut, localRemoved: true))
        XCTAssertEqual(flow.signOutMessage, "Lifeboat has signed out of Google.")
        // The backup shown is the backup restored.
        let backup = dir.path + "/home/Arc-Lifeboat-Backup-x"
        XCTAssertEqual(flow.pinnedBackup, backup)
        XCTAssertTrue(scriptCalls(dir).contains("restore-sidebar --yes \(backup)"))
        XCTAssertTrue(scriptCalls(dir).contains { $0.hasPrefix("install ") })
        XCTAssertFalse(scriptCalls(dir).contains("updates-off"))
        // The terms page, then the exact providers page of the project.
        XCTAssertEqual(sys.opened.first, Firebase.consoleURL())
        XCTAssertEqual(sys.opened.last?.path.hasSuffix("/authentication/providers"), true)
        flow.log.flush()
        let logText = try String(contentsOf: flow.log.file, encoding: .utf8)
        XCTAssertFalse(logText.contains("password123"))
    }

    func testSpacesFineSkipsRestore() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .unitedStates)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertFalse(names(dir).contains("listSidebarCopy"))
        XCTAssertTrue(calls(dir).joined().contains(" nam5"))
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    func testEmptyRemoteDeletesNothing() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,remote-empty")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertTrue(names(dir).contains("listSidebarCopy"))
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
    }

    func testUncertainRemoteDeletesNothingAndExplains() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,remote-uncertain")
        var seen: [SetupFlow.Screen] = []
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        for _ in 0..<3000 {
            if case .finished = flow.screen { break }
            if let c = FlowTests.yes[flow.screen] {
                if seen.last != flow.screen { seen.append(flow.screen) }
                flow.choose(c)
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertTrue(seen.contains(.remoteManual))
        XCTAssertFalse(seen.contains(.confirmRemoteClear))
        XCTAssertTrue(flow.remoteNote.contains("nested data"))
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
    }

    func testLeavingRemoteDeletesNothing() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        var a = FlowTests.yes
        a[.confirmRemoteClear] = .cancel
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(flow.remoteCount, 2)
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
    }

    func testFailedLocalRestoreTouchesNothingRemote() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", restoreFails: true)
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("Restore failed"))
        XCTAssertFalse(names(dir).contains("listSidebarCopy"))
        XCTAssertFalse(names(dir).contains("deleteSidebarDocuments"))
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    func testCancelAtSignInSignsOutAndChangesNothing() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: [.signInIntro: .cancel])
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(calls(dir), ["prepare", "signOut stored=false"])
        XCTAssertEqual(flow.signOutMessage, "Lifeboat is not signed in to Google.")
        XCTAssertFalse(scriptCalls(dir).contains { $0.hasPrefix("install") || $0.hasPrefix("backup") })
    }

    func testRefusingToReplaceArcStopsBeforeInstall() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        var a = FlowTests.yes
        a[.confirmReplaceArc] = .cancel
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertFalse(scriptCalls(dir).contains { $0.hasPrefix("install") })
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    func testFailureSignsOut() async throws {
        let (flow, dir, _) = try makeFlow(mode: "fail-database")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("Fake database failure."))
        XCTAssertEqual(flow.steps[.database], .failed)
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
        XCTAssertFalse(names(dir).contains("createAccount"))
    }

    func testCancelWhileWaitingForEmailSignIn() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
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

    func testEmailSignInErrorsStopBeforeTheAccount() async throws {
        let (flow, dir, _) = try makeFlow(mode: "email-error")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: FlowTests.yes)
        XCTAssertEqual(flow.screen, .failed("HTTP 403: fake"))
        XCTAssertEqual(names(dir).filter { $0 == "emailSignIn" }.count, 3)
        XCTAssertFalse(names(dir).contains("disableSignUp"))
        XCTAssertFalse(names(dir).contains("createAccount"))
    }

    func testInstallBlockedThenAllowedRetries() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "staging-once")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(scriptCalls(dir).filter { $0.hasPrefix("install ") }.count, 2)
    }

    func testInstallBlockedAndNotAllowedCancels() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "staging")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        var a = FlowTests.yes
        a[.appManagement] = .cancel
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(scriptCalls(dir).filter { $0.hasPrefix("install ") }.count, 1)
        XCTAssertEqual(calls(dir).last, "signOut stored=true")
    }

    func testPutBackFailureShowsWhereThePreviousArcIs() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "put-back")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: FlowTests.yes)
        guard case .failed(let m) = flow.screen else { return XCTFail("screen \(flow.screen)") }
        XCTAssertTrue(m.contains(dir.path + "/home/Arc.previous.app"))
        XCTAssertEqual(scriptCalls(dir).filter { $0.hasPrefix("install ") }.count, 1)
    }

    func testUpdatesSkippedAreSwitchedOffAfterwards() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal", install: "updates-skipped")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        let s = scriptCalls(dir)
        XCTAssertEqual(s.filter { $0.hasPrefix("install ") }.count, 1)
        XCTAssertTrue(s.contains("updates-off"))
        XCTAssertEqual(flow.notes, ["Arc is open, so its automatic updates were not switched off."])
    }

    func testFailedLogoutIsReportedNotHidden() async throws {
        let (flow, _, _) = try makeFlow(mode: "normal,logout-fails")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        var a = FlowTests.yes
        a[.openArc] = .go
        await drive(flow, answers: a)
        XCTAssertEqual(flow.screen, .finished)
        XCTAssertEqual(flow.signOutReport?.clean, false)
        XCTAssertTrue(flow.signOutMessage.contains("could not sign out"))
        XCTAssertTrue(flow.signOutMessage.contains("myaccount.google.com/permissions"))
    }

    func testFailedLocalRemovalIsReported() {
        let t = SetupFlow.signOutText(SignOutReport(tool: .signedOut, localRemoved: false))
        XCTAssertTrue(t.contains("could not remove"))
        XCTAssertTrue(t.contains("myaccount.google.com/permissions"))
    }

    func testEarlierSignInIsSignedOutAtStart() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,stale")
        XCTAssertTrue(flow.firebase.hasStoredSignIn)
        await flow.recoverEarlierSignIn()
        XCTAssertFalse(flow.firebase.hasStoredSignIn)
        XCTAssertEqual(calls(dir), ["signOut stored=true"])
        XCTAssertTrue(flow.startupNote.contains("earlier run"))
    }

    /// Quitting while the sign-in runs: the run stops, signs out, and only then
    /// does stopForQuit return.
    func testQuitDuringSignInStopsAndSignsOut() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal,slow-signin")
        XCTAssertEqual(flow.quitPolicy, .idle)
        flow.start(email: "me@example.com", password: "password123", location: .europe)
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
}
