import XCTest
@testable import LifeboatCore

/// The flow with the fake Firebase and a stub script (no real Arc, no app
/// bundle): order of calls, waits, confirmations, and sign-out on every ending.
@MainActor
final class FlowTests: XCTestCase {
    /// A stand-in for the lifeboat script that prints the events the app reads.
    static let stub = """
    case "$1" in
      status)
        echo "@lifeboat status arc_installed=1"
        echo "@lifeboat status arc_original=1"
        echo "@lifeboat status arc_data=1"
        echo "@lifeboat status arc_running=closed"
        echo "@lifeboat status latest_backup="
        echo "@lifeboat status backup_spaces=3"
        echo "@lifeboat status backup_items=12" ;;
      backup)
        echo "@lifeboat step Backing up Arc"
        echo "@lifeboat result backup_path=$HOME/Arc-Lifeboat-Backup-x"
        echo "@lifeboat result backup_spaces=3"
        echo "@lifeboat result backup_items=12" ;;
      install)
        [ -f "$2" ] || { echo "@lifeboat error no config"; exit 1; }
        echo "@lifeboat result installed_project=x" ;;
      restore-sidebar)
        [ "$2" = "--yes" ] || { echo "@lifeboat error Needs confirmation"; exit 1; }
        echo "@lifeboat result restored_spaces=3" ;;
    esac
    echo "$*" >> "$HOME/calls"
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

    func makeFlow(mode: String) throws -> (SetupFlow, TestDir, Quiet) {
        let dir = try TestDir()
        try FileManager.default.createDirectory(atPath: dir.path + "/home", withIntermediateDirectories: true)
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

    /// Answers each question as it comes; stops at an end screen.
    func drive(_ flow: SetupFlow, answers: [SetupFlow.Screen: SetupFlow.Choice]) async {
        for _ in 0..<2000 {
            switch flow.screen {
            case .finished, .failed, .cancelled: return
            case let s where answers[s] != nil:
                let c = answers[s]!
                flow.choose(c)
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

    func testFullRunWithSpacesBroughtBack() async throws {
        let (flow, dir, sys) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: [.signInIntro: .go, .confirmReplaceArc: .go, .openArc: .alternate,
                                    .confirmRestore: .go, .openArcAgain: .go])
        XCTAssertEqual(flow.screen, .finished)
        let c = calls(dir).map { $0.split(separator: " ").first.map(String.init) ?? "" }
        XCTAssertEqual(c, ["prepare", "signIn", "createProject", "addFirebase", "addFirebase", "createAppleApp",
                           "downloadConfig", "enableFirestore", "createDatabase", "emailSignInEnabled",
                           "emailSignInEnabled", "emailSignInEnabled", "createAccount", "disableSignUp",
                           "deployRules", "clearSidebarCopy", "signOut"])
        let all = calls(dir).joined(separator: "\n")
        XCTAssertTrue(all.contains("createDatabase arc-lifeboat-"))
        XCTAssertTrue(all.contains(" eur3"))
        XCTAssertTrue(all.contains("pinned=true"))
        XCTAssertTrue(all.contains("password-length=11"))
        XCTAssertFalse(all.contains("password123"))
        XCTAssertTrue(all.contains("signOut wasSignedIn=true"))
        let scriptCalls = try String(contentsOfFile: dir.path + "/home/calls", encoding: .utf8)
        XCTAssertTrue(scriptCalls.contains("backup"))
        XCTAssertTrue(scriptCalls.contains("install "))
        XCTAssertTrue(scriptCalls.contains("restore-sidebar --yes"))
        // The terms page, then the exact providers page of the project.
        XCTAssertEqual(sys.opened.first, Firebase.consoleURL())
        XCTAssertEqual(sys.opened.last?.path.hasSuffix("/authentication/providers"), true)
        // The password never reaches the log.
        flow.log.flush()
        let logText = try String(contentsOf: flow.log.file, encoding: .utf8)
        XCTAssertFalse(logText.contains("password123"))
    }

    func testSpacesFineSkipsRestore() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .unitedStates)
        await drive(flow, answers: [.signInIntro: .go, .confirmReplaceArc: .go, .openArc: .go])
        XCTAssertEqual(flow.screen, .finished)
        let all = calls(dir).joined(separator: "\n")
        XCTAssertFalse(all.contains("clearSidebarCopy"))
        XCTAssertTrue(all.contains(" nam5"))
        XCTAssertEqual(calls(dir).last, "signOut wasSignedIn=true")
    }

    func testCancelAtSignInSignsOutAndChangesNothing() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: [.signInIntro: .cancel])
        XCTAssertEqual(flow.screen, .cancelled)
        XCTAssertEqual(calls(dir), ["prepare", "signOut wasSignedIn=false"])
        let scriptCalls = (try? String(contentsOfFile: dir.path + "/home/calls", encoding: .utf8)) ?? ""
        XCTAssertFalse(scriptCalls.contains("install"))
        XCTAssertFalse(scriptCalls.contains("backup"))
    }

    func testRefusingToReplaceArcStopsBeforeInstall() async throws {
        let (flow, dir, _) = try makeFlow(mode: "normal")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: [.signInIntro: .go, .confirmReplaceArc: .cancel])
        XCTAssertEqual(flow.screen, .cancelled)
        let scriptCalls = try String(contentsOfFile: dir.path + "/home/calls", encoding: .utf8)
        XCTAssertFalse(scriptCalls.contains("install"))
        XCTAssertEqual(calls(dir).last, "signOut wasSignedIn=true")
    }

    func testFailureSignsOut() async throws {
        let (flow, dir, _) = try makeFlow(mode: "fail-database")
        flow.start(email: "me@example.com", password: "password123", location: .europe)
        await drive(flow, answers: [.signInIntro: .go])
        XCTAssertEqual(flow.screen, .failed("Fake database failure."))
        XCTAssertEqual(flow.steps[.database], .failed)
        XCTAssertEqual(calls(dir).last, "signOut wasSignedIn=true")
        XCTAssertFalse(calls(dir).contains { $0.hasPrefix("createAccount") })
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
        XCTAssertFalse(calls(dir).contains { $0.hasPrefix("createAccount") })
        XCTAssertEqual(calls(dir).last, "signOut wasSignedIn=true")
    }
}
