import AppKit
import Foundation

/// The whole Lifeboat run, as one sequence. The window shows `screen`; the
/// buttons call `choose`, `cancel`, or the small actions (quit Arc, open a page
/// again). In autopilot (scratch tests only) the same choices are made by code.
@MainActor
public final class SetupFlow: ObservableObject {
    public enum Screen: Hashable {
        case welcome
        case working
        case rosetta
        case signInIntro
        case waitingTerms
        case waitingEmailSignIn
        case quitArc
        case confirmReplaceArc
        case appManagement
        case openArc
        case confirmRestore
        case confirmRemoteClear
        case remoteManual
        case openArcAgain
        case finished
        case failed(String)
        case cancelled
    }

    public enum Choice { case go, cancel, alternate }

    public enum Step: Int, CaseIterable, Identifiable {
        case check, tools, signIn, project, database, account, backup, install
        public var id: Int { rawValue }
        public var title: String {
            switch self {
            case .check: return "Check this Mac"
            case .tools: return "Get Google's Firebase tool"
            case .signIn: return "Sign in to Google"
            case .project: return "Create your Firebase project"
            case .database: return "Create your database"
            case .account: return "Create your Arc account, locked to you"
            case .backup: return "Back up Arc"
            case .install: return "Install Arc, connected to your project"
            }
        }
    }

    public enum StepState: Equatable { case pending, running, done, skipped, failed }

    /// What quitting means right now.
    public enum QuitPolicy { case idle, running, critical }

    @Published public private(set) var screen: Screen = .welcome
    @Published public private(set) var steps: [Step: StepState] = [:]
    @Published public private(set) var detail = ""
    @Published public private(set) var progress: Double?
    @Published public private(set) var cancelAllowed = true
    @Published public private(set) var signInURL: URL?
    @Published public private(set) var waitNote = ""
    @Published public private(set) var startupNote = ""

    // Shown on the later screens.
    @Published public private(set) var accountEmail = ""
    @Published public private(set) var projectID = ""
    @Published public private(set) var uid = ""
    @Published public private(set) var backupPath = ""
    @Published public private(set) var backupCounts = ""
    @Published public private(set) var pinnedBackup = ""
    @Published public private(set) var replacing = true
    @Published public private(set) var remoteCount = 0
    @Published public private(set) var remoteNote = ""
    @Published public private(set) var notes: [String] = []
    @Published public private(set) var signOutReport: SignOutReport?
    public let arcAppPath: String

    public let env: AppEnvironment
    public let log: Log
    let script: ScriptRunner
    public let firebase: FirebaseService
    let system: SystemActions

    private var runTask: Task<Void, Never>?
    private var pending: CheckedContinuation<Choice, Never>?
    private var cancelRequested = false
    private var ended = false
    private var status: [String: String] = [:]
    private var configFile: URL { env.supportDir.appendingPathComponent("GoogleService-Info.plist") }
    /// Polling is fast in scratch use.
    private var pollScale: Double { env.scratch ? 0.02 : 1 }

    public var onFinish: ((Screen) -> Void)?
    /// Autopilot only: asks the app to quit ("quit") or close the window ("close").
    public var autopilotQuit: ((String) -> Void)?

    public init(env: AppEnvironment, log: Log, script: ScriptRunner, firebase: FirebaseService, system: SystemActions) {
        self.env = env
        self.log = log
        self.script = script
        self.firebase = firebase
        self.system = system
        self.arcAppPath = env.arcAppPath
        for s in Step.allCases { steps[s] = .pending }
    }

    enum Stop: Error { case cancelled, failed(String) }

    // MARK: - Startup and quitting

    /// A Google sign-in left by an earlier run (for example a crash) is signed
    /// out before anything else.
    public func recoverEarlierSignIn() async {
        guard firebase.hasStoredSignIn else { return }
        log.write("A Google sign-in from an earlier run was found; signing out first")
        let r = await firebase.signOut()
        signOutReport = r
        startupNote = r.clean
            ? "Lifeboat signed out of a Google sign-in left from an earlier run."
            : "A Google sign-in was left from an earlier run. " + SetupFlow.signOutText(r)
    }

    public var quitPolicy: QuitPolicy {
        if ended || runTask == nil { return .idle }
        return cancelAllowed ? .running : .critical
    }

    /// Stops the run the way Cancel does (the script cleans up its own staging;
    /// the flow signs out), and returns when that is done.
    public func stopForQuit() async {
        log.write("Quit requested")
        guard runTask != nil, !ended else { return }
        cancel()
        await runTask?.value
    }

    // MARK: - Buttons

    public func start(email: String, password: String, location: DatabaseLocation) {
        guard runTask == nil else { return }
        accountEmail = email
        log.write("Start: database location \(location.rawValue)\(env.scratch ? " (scratch, fake Firebase)" : "")")
        runTask = Task { await self.run(password: password, location: location) }
    }

    public func choose(_ c: Choice) {
        let p = pending
        pending = nil
        p?.resume(returning: c)
    }

    public func cancel() {
        guard cancelAllowed, !ended else { return }
        log.write("Cancel")
        cancelRequested = true
        choose(.cancel)
        runTask?.cancel()
    }

    public func quitArcNow() { system.quitArc() }
    public func openArcNow() { system.openArc() }
    public func openAgain() {
        switch screen {
        case .waitingTerms: system.openURL(Firebase.consoleURL())
        case .waitingEmailSignIn: system.openURL(Firebase.providersURL(projectID: projectID))
        case .signInIntro, .working: if let u = signInURL { system.openURL(u) }
        case .appManagement: system.openAppManagementSettings()
        case .remoteManual: system.openURL(URL(string: "https://console.firebase.google.com/project/\(projectID)/firestore")!)
        default: break
        }
    }
    public func openRevokePage() { system.openURL(SignOutReport.revokeURL) }

    // MARK: - The run

    func run(password: String, location: DatabaseLocation) async {
        var password = password
        do {
            try await checkMac()
            try await getTools()
            if await ask(.signInIntro) != .go { throw Stop.cancelled }
            try await step(.signIn) {
                detail = "Sign in to Google in the browser window that opened."
                _ = try await firebase.signIn { url in
                    Task { @MainActor in self.signInURL = url }
                }
                log.write("Signed in to Google")
            }
            try await step(.project) { try await createProject() }
            try await step(.database) {
                detail = "Switching on Firestore…"
                try await firebase.enableFirestore(projectID: projectID)
                detail = "Creating the database in \(location.label)…"
                try await firebase.createDatabase(projectID: projectID, location: location)
            }
            try await step(.account) {
                try await waitForEmailSignIn()
                // Sign-ups go off before the account exists, so there is no
                // moment in which anyone could create another one.
                detail = "Turning off sign-ups…"
                try await firebase.disableSignUp(projectID: projectID)
                detail = "Creating your account…"
                uid = try await firebase.createAccount(projectID: projectID, email: accountEmail, password: password)
                password = ""
                log.write("Account created")
                detail = "Locking the database to your account…"
                try await firebase.deployRules(projectID: projectID, rules: Firebase.rules(uid: uid))
            }
            try await backUp()
            try await install()
            try await afterInstall()
            await signOut()
            end(.finished)
        } catch {
            password = ""
            markRunningStep(.failed)
            await signOut()
            switch error {
            case Stop.cancelled, FirebaseError.cancelled, is CancellationError:
                end(.cancelled)
            case Stop.failed(let m), FirebaseError.failed(let m):
                end(.failed(m))
            default:
                end(.failed(String(describing: error)))
            }
        }
    }

    func checkMac() async throws {
        try await step(.check) {
            let r = await script.run(["status"]) { e in Task { @MainActor in self.show(e) } }
            guard r.succeeded else { throw Stop.failed(r.message) }
            status = r.values
            log.write("Arc installed=\(status["arc_installed"] ?? "?") original=\(status["arc_original"] ?? "?") data=\(status["arc_data"] ?? "?")")
        }
        let installed = status["arc_installed"] == "1"
        let original = status["arc_original"] == "1"
        let hasBackup = !(status["latest_backup"] ?? "").isEmpty
        replacing = installed
        if installed && !original && !hasBackup {
            throw Stop.failed("""
                Your Arc app has already been changed, so Lifeboat cannot make the backup it needs \
                before it changes anything. Lifeboat needs the original Arc app in Applications.
                """)
        }
    }

    func getTools() async throws {
        try await step(.tools) {
            while true {
                do {
                    detail = "Downloading Google's Firebase tool (about 300 MB)…"
                    try await firebase.prepare { p in Task { @MainActor in self.progress = p } }
                    progress = nil
                    return
                } catch FirebaseError.rosettaNeeded {
                    progress = nil
                    if await ask(.rosetta) != .go { throw Stop.cancelled }
                    screen = .working
                    detail = "Installing Rosetta…"
                    if !(await system.installRosetta()) { throw Stop.failed("Rosetta was not installed.") }
                }
            }
        }
    }

    func createProject() async throws {
        projectID = Firebase.newProjectID()
        var tries = 0
        while true {
            detail = "Creating project \(projectID)…"
            do {
                try await firebase.createProject(id: projectID, displayName: "Arc Lifeboat")
                break
            } catch FirebaseError.projectIDTaken where tries < 3 {
                tries += 1
                projectID = Firebase.newProjectID()
            } catch FirebaseError.termsNotAccepted {
                try await waitForTerms()
                break
            }
        }
        log.write("Project \(projectID)")
        detail = "Registering Arc in your project…"
        let appID = try await firebase.createAppleApp(projectID: projectID, bundleID: AppEnvironment.arcBundleID)
        try FileManager.default.createDirectory(at: env.supportDir, withIntermediateDirectories: true)
        try await firebase.downloadConfig(projectID: projectID, appID: appID, to: configFile)
        try checkConfig()
    }

    func checkConfig() throws {
        guard let d = try? Data(contentsOf: configFile),
              let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any],
              p["BUNDLE_ID"] as? String == AppEnvironment.arcBundleID,
              p["PROJECT_ID"] as? String == projectID else {
            throw Stop.failed("The config Firebase returned is not for Arc in your project.")
        }
    }

    /// Google lets the Firebase terms be accepted only in the console.
    func waitForTerms() async throws {
        system.openURL(Firebase.consoleURL())
        waitNote = ""
        try await waitUntil(.waitingTerms, every: 10, giveUpAfter: 30 * 60) {
            do {
                try await self.firebase.addFirebase(projectID: self.projectID)
                return true
            } catch FirebaseError.termsNotAccepted {
                return false
            } catch FirebaseError.cancelled {
                throw Stop.cancelled
            } catch {
                self.waitNote = "Still waiting. Last answer from Google: \(error)"
                return false
            }
        }
    }

    /// Google lets the Email/Password provider be switched on only in the
    /// console. "Off" means wait; a failed request three times in a row stops.
    func waitForEmailSignIn() async throws {
        var errors = 0
        let check: () async throws -> Bool = {
            switch await self.firebase.emailSignIn(projectID: self.projectID) {
            case .on: return true
            case .off: errors = 0; return false
            case .error(let m):
                errors += 1
                if errors >= 3 { throw Stop.failed(m) }
                return false
            }
        }
        if try await check() { return }
        system.openURL(Firebase.providersURL(projectID: projectID))
        try await waitUntil(.waitingEmailSignIn, every: 5, giveUpAfter: 30 * 60, check)
    }

    func backUp() async throws {
        try await ensureArcClosed()
        let installed = status["arc_installed"] == "1"
        let original = status["arc_original"] == "1"
        let hasData = status["arc_data"] == "1"
        if !installed && !hasData {
            steps[.backup] = .skipped
            log.write("No Arc app and no Arc data: nothing to back up")
            return
        }
        if installed && !original {
            steps[.backup] = .skipped
            backupPath = status["latest_backup"] ?? ""
            log.write("Arc already changed; using the earlier backup (checked again by install)")
            return
        }
        try await step(.backup) {
            let r = await script.run(["backup"]) { e in Task { @MainActor in self.show(e) } }
            guard r.succeeded else { throw Stop.failed(r.message) }
            backupPath = r.values["backup_path"] ?? ""
            backupCounts = "\(r.values["backup_spaces"] ?? "?") spaces, \(r.values["backup_items"] ?? "?") items"
        }
    }

    func install() async throws {
        if await ask(.confirmReplaceArc) != .go { throw Stop.cancelled }
        var updates = ""
        try await step(.install) {
            while true {
                try await ensureArcClosed()
                screen = .working
                cancelAllowed = false   // never stop in the middle of replacing the app
                let r = await script.run(["install", configFile.path]) { e in Task { @MainActor in self.show(e) } }
                cancelAllowed = true
                notes += r.warnings.filter { !$0.hasPrefix("Your previous Arc is kept at") }
                if r.values["installed_project"] == projectID {
                    updates = r.values["updates"] ?? ""
                    return
                }
                switch r.values["failed_stage"] {
                case "staging", "move_aside", "put_in_place":
                    // Nothing was changed. macOS may block replacing another
                    // developer's app until Lifeboat is allowed in Privacy &
                    // Security > App Management.
                    log.write("Install stopped at \(r.values["failed_stage"]!); nothing changed")
                    if await ask(.appManagement) == .go { continue }
                    throw Stop.cancelled
                case "put_back":
                    let kept = r.values["previous_app"] ?? ""
                    throw Stop.failed(r.message + (kept.isEmpty ? "" : "\n\nYour previous Arc is kept at:\n\(kept)\nMove it back to Applications and name it Arc.app."))
                default:
                    throw Stop.failed(r.message)
                }
            }
        }
        try? FileManager.default.removeItem(at: configFile)
        if updates != "off" { try await turnOffUpdates() }
    }

    /// The install could not switch off updates (Arc was open): do only that.
    func turnOffUpdates() async throws {
        log.write("Updates were not switched off during install; doing it now")
        try await ensureArcClosed()
        screen = .working
        detail = "Switching off Arc's automatic updates…"
        let r = await script.run(["updates-off"]) { e in Task { @MainActor in self.show(e) } }
        if !r.succeeded {
            notes.append("Arc's automatic updates could not be switched off (\(r.message)). Never accept an Arc update.")
        }
    }

    func afterInstall() async throws {
        while true {
            switch await ask(.openArc) {
            case .go, .cancel:
                return   // finishing signs out
            case .alternate:
                if try await bringBackSpaces() { return }
            }
        }
    }

    /// true when done, false when the user stepped back.
    func bringBackSpaces() async throws -> Bool {
        try await ensureArcClosed()
        // The backup shown is the backup restored: its path is passed on.
        let st = await script.run(["status"])
        pinnedBackup = st.values["latest_backup"] ?? ""
        guard !pinnedBackup.isEmpty, let s = st.values["backup_spaces"], let i = st.values["backup_items"] else {
            throw Stop.failed("No backup that checks out was found, so the sidebar was not changed.")
        }
        backupCounts = "\(s) spaces, \(i) items"
        if await ask(.confirmRestore) != .go { return false }
        try await ensureArcClosed()
        screen = .working
        detail = "Bringing back your spaces…"
        cancelAllowed = false
        let r = await script.run(["restore-sidebar", "--yes", pinnedBackup]) { e in Task { @MainActor in self.show(e) } }
        cancelAllowed = true
        guard r.succeeded else { throw Stop.failed(r.message) }

        // The copy Arc may have uploaded to the new database. Look first;
        // delete only what was listed, shown and confirmed.
        detail = "Looking at the sidebar copy in your database…"
        let listing = try await firebase.listSidebarCopy(projectID: projectID, uid: uid)
        if let why = listing.uncertain {
            remoteNote = "Lifeboat left the copy in your database alone: \(why)"
            _ = await ask(.remoteManual)
            return true
        }
        if !listing.documents.isEmpty {
            remoteCount = listing.documents.count
            if await ask(.confirmRemoteClear) == .go {
                screen = .working
                detail = "Deleting \(remoteCount) documents…"
                try await firebase.deleteSidebarDocuments(projectID: projectID, uid: uid, documents: listing.documents)
            } else {
                remoteNote = "You chose to leave the \(remoteCount) documents in your database."
                _ = await ask(.remoteManual)
                return true
            }
        }
        _ = await ask(.openArcAgain)
        return true
    }

    // MARK: - Helpers

    func ensureArcClosed() async throws {
        if system.arcRunning() == false { return }
        try await waitUntil(.quitArc, every: 1, giveUpAfter: nil) { self.system.arcRunning() == false }
        screen = .working
    }

    func step(_ s: Step, _ body: () async throws -> Void) async throws {
        if cancelRequested || Task.isCancelled { throw Stop.cancelled }
        screen = .working
        steps[s] = .running
        log.write("== \(s.title)")
        try await body()
        steps[s] = .done
        detail = ""
    }

    func markRunningStep(_ state: StepState) {
        for (k, v) in steps where v == .running { steps[k] = state }
    }

    func show(_ e: ScriptEvent) {
        switch e.kind {
        case .step, .ok: detail = e.text
        default: break
        }
    }

    func ask(_ s: Screen) async -> Choice {
        if cancelRequested { return .cancel }
        screen = s
        log.write("Screen: \(s)")
        let c = await withCheckedContinuation { (c: CheckedContinuation<Choice, Never>) in
            pending = c
            autopilotAnswer(s)
        }
        log.write("Choice: \(c)")
        screen = .working
        return c
    }

    func waitUntil(_ s: Screen, every seconds: Double, giveUpAfter: Double?, _ done: () async throws -> Bool) async throws {
        screen = s
        log.write("Screen: \(s)")
        let start = Date()
        while true {
            if cancelRequested || Task.isCancelled { throw Stop.cancelled }
            if try await done() { screen = .working; return }
            if let g = giveUpAfter, Date().timeIntervalSince(start) > g { throw Stop.failed("Waited too long. Run Lifeboat again.") }
            try? await Task.sleep(nanoseconds: UInt64(seconds * pollScale * 1_000_000_000))
        }
    }

    /// Always asks the Firebase tool to sign out, even if sign-in did not
    /// finish: it may have stored a sign-in before it stopped.
    func signOut() async {
        let r = await firebase.signOut()
        signOutReport = r
        log.write("Sign-out: \(r.clean ? "clean" : "NOT clean: \(r.tool), removed from this Mac: \(r.localRemoved)")")
    }

    func end(_ s: Screen) {
        ended = true
        screen = s
        cancelAllowed = false
        log.write("End: \(s)")
        log.flush()
        onFinish?(s)
    }

    /// What the end screens say about the Google sign-out.
    public var signOutMessage: String {
        guard let r = signOutReport else { return "" }
        return SetupFlow.signOutText(r)
    }

    nonisolated public static func signOutText(_ r: SignOutReport) -> String {
        let revoke = "To be sure, remove \"Firebase CLI\" from the apps with access to your Google account: myaccount.google.com/permissions"
        switch (r.tool, r.localRemoved) {
        case (.signedOut, true): return "Lifeboat has signed out of Google."
        case (.notNeeded, true): return "Lifeboat is not signed in to Google."
        case (.skippedUnverified, true):
            return "Lifeboat removed its Google sign-in from this Mac, but did not run Google's Firebase tool to sign out, because the tool could not be verified. " + revoke
        case (.failed, true):
            return "Lifeboat removed its Google sign-in from this Mac, but Google's Firebase tool could not sign out. " + revoke
        default:
            return "Lifeboat could not remove its Google sign-in from this Mac (in ~/Library/Application Support/Lifeboat). " + revoke
        }
    }

    // MARK: - Autopilot (scratch tests only)

    func autopilotAnswer(_ s: Screen) {
        guard env.scratch, let mode = env.autopilot else { return }
        let c: Choice
        switch s {
        case .signInIntro:
            if mode == "quit-during-sign-in" || mode == "close-during-sign-in" {
                c = .go
                let how = mode.hasPrefix("quit") ? "quit" : "close"
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    self.log.write("(autopilot) \(how) while signing in")
                    self.autopilotQuit?(how)
                }
            } else {
                c = mode == "cancel-at-sign-in" ? .cancel : .go
            }
        case .openArc: c = mode == "spaces-ok" ? .go : .alternate
        case .confirmRemoteClear: c = mode == "leave-remote" ? .cancel : .go
        case .rosetta, .appManagement: c = .cancel
        default: c = .go
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self.log.write("(autopilot) \(c)")
            self.choose(c)
        }
    }

    /// Autopilot result for the test: final screen and what was set up.
    public func writeAutopilotResult() {
        guard env.scratch, let f = env.autopilotResult else { return }
        let name: String
        var message = ""
        switch screen {
        case .finished: name = "finished"
        case .cancelled: name = "cancelled"
        case .failed(let m): name = "failed"; message = m.replacingOccurrences(of: "\n", with: " ")
        default: name = "other"
        }
        let steps = Step.allCases.map { "\($0)=\(String(describing: self.steps[$0] ?? .pending))" }.joined(separator: " ")
        let so = signOutReport.map { "\($0.tool) removed=\($0.localRemoved)" } ?? "none"
        let text = "screen=\(name)\nmessage=\(message)\nproject=\(projectID)\nemail=\(accountEmail)\nsteps=\(steps)\nsignout=\(so)\nnotes=\(notes.joined(separator: " | "))\nlog=\(log.file.path)\n"
        try? Data(text.utf8).write(to: f)
    }
}
