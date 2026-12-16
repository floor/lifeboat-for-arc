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

    @Published public private(set) var screen: Screen = .welcome
    @Published public private(set) var steps: [Step: StepState] = [:]
    @Published public private(set) var detail = ""
    @Published public private(set) var progress: Double?
    @Published public private(set) var cancelAllowed = true
    @Published public private(set) var signInURL: URL?
    @Published public private(set) var waitNote = ""

    // Shown on the last screens.
    @Published public private(set) var accountEmail = ""
    @Published public private(set) var projectID = ""
    @Published public private(set) var backupPath = ""
    @Published public private(set) var backupCounts = ""
    @Published public private(set) var replacing = true
    public let arcAppPath: String

    public let env: AppEnvironment
    public let log: Log
    let script: ScriptRunner
    let firebase: FirebaseService
    let system: SystemActions

    private var runTask: Task<Void, Never>?
    private var pending: CheckedContinuation<Choice, Never>?
    private var cancelRequested = false
    private var signedIn = false
    private var uid = ""
    private var status: [String: String] = [:]
    private var configFile: URL { env.supportDir.appendingPathComponent("GoogleService-Info.plist") }
    /// Polling is fast in scratch use.
    private var pollScale: Double { env.scratch ? 0.02 : 1 }

    public var onFinish: ((Screen) -> Void)?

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
        guard cancelAllowed else { return }
        log.write("Cancel pressed")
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
        default: break
        }
    }

    // MARK: - The run

    func run(password: String, location: DatabaseLocation) async {
        var password = password
        do {
            try await checkMac()
            try await getTools()
            if await ask(.signInIntro) != .go { throw Stop.cancelled }
            try await step(.signIn) {
                detail = "Sign in to Google in the browser window that opened."
                let email = try await firebase.signIn { url in
                    Task { @MainActor in self.signInURL = url }
                }
                signedIn = true
                log.write("Signed in to Google")
                _ = email
            }
            try await step(.project) { try await createProject() }
            try await step(.database) {
                detail = "Switching on Firestore…"
                try await firebase.enableFirestore(projectID: projectID)
                detail = "Creating the database in \(location.label)…"
                try await firebase.createDatabase(projectID: projectID, location: location)
            }
            try await step(.account) {
                if try await !firebase.emailSignInEnabled(projectID: projectID) {
                    try await waitForEmailSignIn()
                }
                detail = "Creating your account…"
                uid = try await firebase.createAccount(projectID: projectID, email: accountEmail, password: password)
                password = ""
                log.write("Account created (UID \(uid))")
                detail = "Turning off sign-ups…"
                try await firebase.disableSignUp(projectID: projectID)
                detail = "Locking the database to your account…"
                try await firebase.deployRules(projectID: projectID, rules: Firebase.rules(uid: uid))
            }
            try await backUp()
            try await install()
            try await afterInstall()
            await signOutIfNeeded()
            end(.finished)
        } catch {
            password = ""
            await signOutIfNeeded()
            switch error {
            case Stop.cancelled, FirebaseError.cancelled, is CancellationError:
                markRunningStep(.failed)
                end(.cancelled)
            case Stop.failed(let m), FirebaseError.failed(let m):
                markRunningStep(.failed)
                end(.failed(m))
            default:
                markRunningStep(.failed)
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

    /// Google lets the Email/Password provider be switched on only in the console.
    func waitForEmailSignIn() async throws {
        system.openURL(Firebase.providersURL(projectID: projectID))
        try await waitUntil(.waitingEmailSignIn, every: 5, giveUpAfter: 30 * 60) {
            (try? await self.firebase.emailSignInEnabled(projectID: self.projectID)) == true
        }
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
            cancelAllowed = true   // the script discards an unfinished backup
            let r = await script.run(["backup"]) { e in Task { @MainActor in self.show(e) } }
            guard r.succeeded else { throw Stop.failed(r.message) }
            backupPath = r.values["backup_path"] ?? ""
            backupCounts = "\(r.values["backup_spaces"] ?? "?") spaces, \(r.values["backup_items"] ?? "?") items"
        }
    }

    func install() async throws {
        if await ask(.confirmReplaceArc) != .go { throw Stop.cancelled }
        try await step(.install) {
            while true {
                try await ensureArcClosed()
                screen = .working
                cancelAllowed = false   // never stop in the middle of replacing the app
                let r = await script.run(["install", configFile.path]) { e in Task { @MainActor in self.show(e) } }
                cancelAllowed = true
                if r.succeeded { return }
                if r.message.contains("Could not move the current Arc aside") {
                    // macOS may block changing another developer's app until the
                    // user allows Lifeboat in Privacy & Security > App Management.
                    if await ask(.appManagement) == .go { continue }
                    throw Stop.cancelled
                }
                throw Stop.failed(r.message)
            }
        }
        try? FileManager.default.removeItem(at: configFile)
    }

    func afterInstall() async throws {
        while true {
            switch await ask(.openArc) {
            case .go:
                return
            case .cancel:
                return   // nothing left to undo; finishing signs out
            case .alternate:
                if try await bringBackSpaces() { return }
            }
        }
    }

    /// true when done, false when the user stepped back.
    func bringBackSpaces() async throws -> Bool {
        try await ensureArcClosed()
        let r0 = await script.run(["status"])
        if let s = r0.values["backup_spaces"], let i = r0.values["backup_items"] { backupCounts = "\(s) spaces, \(i) items" }
        if await ask(.confirmRestore) != .go { return false }
        try await ensureArcClosed()
        screen = .working
        detail = "Bringing back your spaces…"
        cancelAllowed = false
        let r = await script.run(["restore-sidebar", "--yes"]) { e in Task { @MainActor in self.show(e) } }
        cancelAllowed = true
        guard r.succeeded else { throw Stop.failed(r.message) }
        detail = "Clearing the empty sidebar Arc uploaded to your database…"
        try await firebase.clearSidebarCopy(projectID: projectID, uid: uid)
        log.write("Cleared sync/sidebar/<UID> in the project")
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

    func signOutIfNeeded() async {
        // Always ask the Firebase tool to sign out, even if sign-in did not
        // finish: it may have stored a sign-in before it stopped.
        await firebase.signOut()
        signedIn = false
    }

    func end(_ s: Screen) {
        screen = s
        cancelAllowed = false
        log.write("End: \(s)")
        log.flush()
        onFinish?(s)
    }

    // MARK: - Autopilot (scratch tests only)

    func autopilotAnswer(_ s: Screen) {
        guard env.scratch, let mode = env.autopilot else { return }
        let c: Choice
        switch s {
        case .signInIntro: c = mode == "cancel-at-sign-in" ? .cancel : .go
        case .openArc: c = mode == "spaces-ok" ? .go : .alternate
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
        case .failed(let m): name = "failed"; message = m
        default: name = "other"
        }
        let steps = Step.allCases.map { "\($0)=\(String(describing: self.steps[$0] ?? .pending))" }.joined(separator: " ")
        let text = "screen=\(name)\nmessage=\(message)\nproject=\(projectID)\nemail=\(accountEmail)\nsteps=\(steps)\nlog=\(log.file.path)\n"
        try? Data(text.utf8).write(to: f)
    }
}
