import AppKit
import LifeboatCore
import SwiftUI

@main
struct LifeboatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var holder = FlowHolder.shared

    var body: some Scene {
        Window("Lifeboat", id: "main") {
            RootView(holder: holder)
                .frame(width: 600, height: 580)
                .background(WindowCloseGuard())
        }
        .windowResizability(.contentSize)
    }
}

/// Quitting (Cmd-Q, the menu, closing the window, logging out) always goes
/// through applicationShouldTerminate, which stops the run safely and signs
/// out before the app ends.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let flow = FlowHolder.shared.flow else { return .terminateNow }
        // A quit is already waiting for the run to stop: this one waits too.
        if FlowHolder.quitting { return .terminateCancel }
        let autopilot = flow.env.autopilot != nil
        switch flow.quitPolicy {
        case .idle:
            // Anything left to do (a failed startup sign-out, a cloud check)
            // is shown before the app goes; it is also kept for the next start.
            if !autopilot, let u = flow.unresolved {
                let a = NSAlert()
                a.messageText = "Before you go"
                a.informativeText = u
                a.addButton(withTitle: "Quit")
                a.runModal()
            }
            return .terminateNow
        case .critical:
            if !autopilot {
                let a = NSAlert()
                a.messageText = "Lifeboat is replacing Arc right now"
                a.informativeText = "Quitting now could leave Arc half replaced. Lifeboat will let you quit as soon as this step is done."
                a.addButton(withTitle: "OK")
                a.runModal()
            }
            return .terminateCancel
        case .running:
            if !autopilot {
                let a = NSAlert()
                a.messageText = "Stop Lifeboat and quit?"
                a.informativeText = "Lifeboat stops what it is doing, signs out of Google, and then quits. Nothing that is done is undone."
                a.addButton(withTitle: "Stop and Quit")
                a.addButton(withTitle: "Keep Going")
                if a.runModal() != .alertFirstButtonReturn { return .terminateCancel }
            }
            FlowHolder.quitting = true
            Task { @MainActor in
                await flow.stopForQuit()
                if autopilot {
                    flow.writeAutopilotResult()
                } else if let u = flow.unresolved {
                    // Shown before the app goes (it is also kept for the next start).
                    let a = NSAlert()
                    a.messageText = "Before you go"
                    a.informativeText = u
                    a.addButton(withTitle: "Quit")
                    a.runModal()
                }
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    /// Last step, whatever the state: remove everything the Firebase tool
    /// keeps on this Mac (sign-in, settings, cache, debug logs). The next
    /// start checks again.
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        guard let flow = FlowHolder.shared.flow else { return }
        let removed = flow.firebase.removeLocalFiles()
        flow.log.write("Quitting: the Firebase tool's local files removed: \(removed)")
        flow.log.flush()
    }
}

/// Builds the flow once, or holds the reason it refused to start.
@MainActor
final class FlowHolder: ObservableObject {
    static let shared = FlowHolder()
    /// A quit is under way (it ends the app itself once the run has stopped).
    static var quitting = false
    let flow: SetupFlow?
    let problem: String?

    private init() {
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
                    if !FlowHolder.quitting {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
                    }
                }
                flow.autopilotQuit = { how in
                    // Like a click or Cmd-Q: from the run loop, not from inside a queued task.
                    RunLoop.main.perform(inModes: [.common]) {
                        if how == "close" { NSApp.windows.first { $0.isVisible }?.performClose(nil) } else { NSApp.terminate(nil) }
                    }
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

/// Closing the window means quitting: the close is turned into a quit request,
/// which asks to confirm while a step is running and cleans up before the app
/// ends. The window's own delegate keeps everything else.
struct WindowCloseGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = GuardView()
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class GuardView: NSView {
        private var proxy: CloseProxy?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window, !(w.delegate is CloseProxy) else { return }
            let p = CloseProxy(original: w.delegate)
            proxy = p
            w.delegate = p
            if ProcessInfo.processInfo.environment["LIFEBOAT_SCRATCH_ROOT"] != nil {
                w.setFrameAutosaveName("")
                w.isRestorable = false
            }
        }
    }

    final class CloseProxy: NSObject, NSWindowDelegate {
        weak var original: NSWindowDelegate?
        init(original: NSWindowDelegate?) { self.original = original }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            // Quits only if applicationShouldTerminate agrees. Asked from the run
            // loop, so the run can still be stopped while the quit waits.
            RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
            return false
        }
        override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
        }
        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if original?.responds(to: aSelector) == true { return original }
            return super.forwardingTarget(for: aSelector)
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
