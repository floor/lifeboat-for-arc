import AppKit
import LifeboatCore
import SwiftUI

@main
struct LifeboatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var holder = FlowHolder()

    var body: some Scene {
        Window("Lifeboat", id: "main") {
            RootView(holder: holder)
                .frame(width: 600, height: 560)
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// macOS saves window positions in the app's preferences, in the real
    /// ~/Library/Preferences whatever HOME says. Test runs must leave nothing
    /// there, so in scratch mode windows do not save their frame.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["LIFEBOAT_SCRATCH_ROOT"] != nil else { return }
        let forget: (NSWindow) -> Void = { $0.setFrameAutosaveName(""); $0.isRestorable = false }
        NSApp.windows.forEach(forget)
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { n in
            if let w = n.object as? NSWindow { forget(w) }
        }
    }
}

/// Builds the flow once, or holds the reason it refused to start.
@MainActor
final class FlowHolder: ObservableObject {
    let flow: SetupFlow?
    let problem: String?

    init() {
        let bundled = Bundle.main.url(forResource: "lifeboat", withExtension: nil)
        do {
            let env = try AppEnvironment.load(bundledScript: bundled)
            let log = Log(directory: env.logDir)
            log.write("Lifeboat \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") started\(env.scratch ? " in scratch mode" : "")")
            let firebase: FirebaseService
            if env.scratch, let fakeLog = env.fakeFirebaseLog {
                firebase = FakeFirebase(logFile: fakeLog, mode: env.fakeFirebaseMode)
            } else {
                firebase = FirebaseCLI(supportDir: env.supportDir, log: log)
            }
            let flow = SetupFlow(env: env, log: log, script: ScriptRunner(env: env, log: log),
                                 firebase: firebase, system: MacSystem(env: env, log: log))
            if env.autopilot != nil {
                flow.onFinish = { _ in
                    flow.writeAutopilotResult()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
                }
            }
            self.flow = flow
            self.problem = nil
        } catch {
            self.flow = nil
            self.problem = String(describing: error)
            if ProcessInfo.processInfo.environment["LIFEBOAT_AUTOPILOT"] != nil {
                // A refused test run must not wait for a click.
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                DispatchQueue.main.async { exit(3) }
            }
        }
    }
}

struct RootView: View {
    @ObservedObject var holder: FlowHolder

    var body: some View {
        if let flow = holder.flow {
            FlowView(flow: flow)
        } else {
            VStack(spacing: 16) {
                Text("Lifeboat cannot start").font(.title2.bold())
                Text(holder.problem ?? "").textSelection(.enabled)
                Button("Quit") { NSApp.terminate(nil) }
            }
            .padding(32)
        }
    }
}
