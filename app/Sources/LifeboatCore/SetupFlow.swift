import AppKit
import CryptoKit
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
    /// Start is offered only once the startup cleanup is done and nothing of
    /// an earlier sign-in is left on this Mac.
    @Published public private(set) var ready = false
    @Published public private(set) var startupNote = ""
    @Published public private(set) var reminder = ""
    /// The reminder entries the welcome screen shows (what dismissing removes).
    private var shownReminder: [String] = []
    /// A startup sign-out or cleanup that did not finish, and a reminder that
    /// could not be saved: both stay visible until the app quits.
    @Published public private(set) var startupProblem: String?
    @Published public private(set) var saveProblem: String?

    // Shown on the later screens.
    @Published public private(set) var accountEmail = ""
    @Published public private(set) var projectID = ""
    @Published public private(set) var uid = ""
    @Published public private(set) var backupPath = ""
    @Published public private(set) var backupCounts = ""
    @Published public private(set) var pinnedBackup = ""
    @Published public private(set) var keptSidebar = ""
    @Published public private(set) var exportPath = ""
    /// SHA-256 and size of the export as written, checked again right before
    /// the delete.
    private var exportDigest = ""
    private var exportSize = 0
    @Published public private(set) var replacing = true
    @Published public private(set) var installProblem = ""
    @Published public private(set) var remoteCount = 0
    /// Set when the spaces are back on this Mac but the copy in the database
    /// still needs a look before Arc is opened. Never cleared by a later step.
    @Published public private(set) var cloudCheck: String?
    /// nil: not known (Arc not installed by this run).
    @Published public private(set) var updatesOff: Bool?
    @Published public private(set) var notes: [String] = []
    /// Sign-ups may be open in the project (from the moment the user is sent
    /// to switch on Email/Password until sign-ups are verified off).
    @Published public private(set) var signUpWarning: String?
    @Published public private(set) var signOutReport: SignOutReport?
    public let arcAppPath: String

    public let env: AppEnvironment
    public let log: Log
    let script: ScriptRunner
    public let firebase: FirebaseService
    let system: SystemActions

    private var runTask: Task<Void, Never>?
    private var cleanupTask: Task<SignOutReport, Never>?
    private var pending: CheckedContinuation<Choice, Never>?
    private var cancelRequested = false
    private var ended = false
    private var signUpMayBeOpen = false
    private var status: [String: String] = [:]
    private var configFile: URL { env.supportDir.appendingPathComponent("GoogleService-Info.plist") }
    private var reminderFile: URL { env.supportDir.appendingPathComponent("reminder.txt") }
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

    // MARK: - Startup, cleanup and quitting

    /// Before Start is offered: a reminder left by an earlier run is shown,
    /// a Google sign-in left by an earlier run (for example a crash) is signed
    /// out, and everything the Firebase tool keeps on this Mac is removed.
    /// Runs once, in its own task: closing the window cannot cut it short, and
    /// quitting waits for its warning and reminder (see stopForQuit).
    public func startUp() async {
        if let t = startupTask { return await t.value }
        startupPending = true
        let t = Task { @MainActor in
            await self.runStartUp()
            self.startupPending = false
        }
        startupTask = t
        await t.value
    }

    private var startupTask: Task<Void, Never>?
    private var startupPending = false

    private func runStartUp() async {
        shownReminder = readReminder()
        reminder = shownReminder.joined(separator: SetupFlow.entrySeparator)
        if firebase.hasStoredSignIn {
            log.write("A Google sign-in from an earlier run was found; signing out first")
            let r = await cleanUp()
            startupNote = r.clean
                ? "Lifeboat signed out of a Google sign-in left from an earlier run."
                : "A Google sign-in was left from an earlier run. " + SetupFlow.signOutText(r)
            if !r.clean { startupProblem = startupNote }
            ready = r.localRemoved
            persistUnresolved()
        } else {
            ready = firebase.removeLocalFiles()
            if !ready {
                startupNote = "Lifeboat could not remove files left by Google's Firebase tool in ~/Library/Application Support/Lifeboat/firebase. Delete that folder, then open Lifeboat again."
                startupProblem = startupNote
                persistUnresolved()
            }
        }
        log.write("Ready: \(ready)")
    }

    /// What is left to do survives quitting: added to the reminder shown at
    /// the next start (earlier, undismissed reminders are kept). No secrets:
    /// a project ID, paths, and what to check.
    func persistUnresolved() {
        let parts = unresolvedParts
        guard !parts.isEmpty else { return }
        var entries = readReminder()
        let head = "From a Lifeboat run\(projectID.isEmpty ? "" : " (project \(projectID))"):\n\n"
        // Entries on screen do not count: dismissing them must not take a new one along.
        let shown = Set(shownReminder)
        let kept = entries.filter { !shown.contains($0) }
        let new = parts.filter { p in !kept.contains { $0.contains(p) } }
        guard !new.isEmpty else { return }
        entries += new.map { head + $0 }
        do {
            try writeReminder(entries)
        } catch {
            let note = "Lifeboat could not save this for the next time you open it (\(error.localizedDescription)). Note it down."
            saveProblem = note
            if !notes.contains(note) { notes.append(note) }
            if runTask == nil, !startupNote.contains(note) {
                startupNote += (startupNote.isEmpty ? "" : "\n\n") + note
            }
            log.write("Could not save the reminder")
        }
    }

    /// Removes only the entries shown on the welcome screen; anything saved
    /// since (a startup sign-out that failed, a later run) stays.
    public func dismissReminder() {
        // One occurrence per entry shown, the earliest: entries added since come later.
        var rest = readReminder()
        for e in shownReminder { if let i = rest.firstIndex(of: e) { rest.remove(at: i) } }
        do {
            try writeReminder(rest)
            reminder = ""
            shownReminder = []
        } catch {
            log.write("Could not update the reminder")
        }
    }

    static let entrySeparator = "\n\n---\n\n"

    func readReminder() -> [String] {
        guard let t = try? String(contentsOf: reminderFile, encoding: .utf8) else { return [] }
        return t.components(separatedBy: SetupFlow.entrySeparator).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Atomic: the file is replaced whole, or left as it was.
    func writeReminder(_ entries: [String]) throws {
        if entries.isEmpty {
            var st = stat()
            if lstat(reminderFile.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.removeItem(at: reminderFile)
            }
            return
        }
        try FileManager.default.createDirectory(at: env.supportDir, withIntermediateDirectories: true)
        try Data(entries.joined(separator: SetupFlow.entrySeparator).utf8).write(to: reminderFile, options: .atomic)
    }

    /// Signs out and removes the tool's local files. One at a time: a second
    /// caller waits for the first. It runs on its own, so cancelling the run
    /// (Cancel, quitting) cannot stop it halfway; the tool's own time limit
    /// bounds it.
    func cleanUp() async -> SignOutReport {
        if let t = cleanupTask { return await t.value }
        let fb = firebase
        let t = Task.detached { await fb.signOut() }
        cleanupTask = t
        let r = await t.value
        cleanupTask = nil
        return r
    }

    public var quitPolicy: QuitPolicy {
        if cleanupTask != nil || startupPending { return .running }
        if ended || runTask == nil { return .idle }
        return cancelAllowed ? .running : .critical
    }

    /// Stops the run the way Cancel does (the script cleans up its own staging;
    /// the flow signs out), and returns when that, and any cleanup under way,
    /// is done.
    public func stopForQuit() async {
        log.write("Quit requested")
        if runTask != nil, !ended {
            cancel()
            await runTask?.value
        }
        if let t = cleanupTask { _ = await t.value }
        // The startup sign-out's warning and reminder are published before
        // quitting goes on. Bounded: after its cleanup (which the logout
        // deadline bounds), startup does not wait on anything.
        if let t = startupTask { await t.value }
    }

    /// Something the user still has to do, for the quit dialog.
    public var unresolved: String? {
        var parts = unresolvedParts
        if let s = saveProblem { parts.append(s) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Each kept as its own reminder entry. A failed startup sign-out stays
    /// for the whole session, whatever a later run's sign-out reports.
    var unresolvedParts: [String] {
        var parts: [String] = []
        if let s = startupProblem { parts.append(s) }
        if let c = cloudCheck { parts.append(c) }
        if let w = signUpWarning { parts.append(w) }
        if let r = signOutReport, !r.clean { parts.append(SetupFlow.signOutText(r)) }
        return parts
    }

    // MARK: - Buttons

    public func start(email: String, password: String, location: DatabaseLocation) {
        guard runTask == nil, ready else { return }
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
        case .remoteManual, .confirmRemoteClear, .finished: system.openURL(firestoreConsoleURL)
        default: break
        }
    }
    public func openRevokePage() { system.openURL(SignOutReport.revokeURL) }
    var firestoreConsoleURL: URL { URL(string: "https://console.firebase.google.com/project/\(projectID)/firestore")! }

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
                signUpMayBeOpen = false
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
            if signUpMayBeOpen {
                signUpWarning = "Sign-ups may still be on in your project \(projectID): anyone with Arc could create an account there. In the Firebase console, open Authentication, Settings, User actions, and turn off \"Enable create (sign-up)\". Or delete the project."
            }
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
        // From here the user may switch on Email/Password sign-in, which
        // allows sign-ups until Lifeboat has turned them off and checked.
        signUpMayBeOpen = true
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
                if r.values["installed_project"] == projectID {
                    // Every warning stays visible, including where a previous
                    // Arc is kept if it could not go to the Trash.
                    notes += r.warnings
                    updates = r.values["updates"] ?? ""
                    return
                }
                switch r.values["failed_stage"] {
                case "staging", "move_aside", "put_in_place":
                    // Nothing was changed. One possible cause: macOS blocks
                    // replacing another developer's app until Lifeboat is
                    // allowed in Privacy & Security > App Management.
                    log.write("Install stopped at \(r.values["failed_stage"]!); nothing changed")
                    installProblem = r.message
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
        if updates == "off" { updatesOff = true } else { try await turnOffUpdates() }
    }

    /// The install could not switch off updates (Arc was open): do only that.
    func turnOffUpdates() async throws {
        log.write("Updates were not switched off during install; doing it now")
        try await ensureArcClosed()
        screen = .working
        detail = "Switching off Arc's automatic updates…"
        let r = await script.run(["updates-off"]) { e in Task { @MainActor in self.show(e) } }
        updatesOff = r.succeeded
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
        keptSidebar = r.values["kept"] ?? ""

        // The spaces are back on this Mac. From here, whatever happens with
        // the copy in the database (a choice, Cancel, an error), the run ends
        // as "restored on this Mac", with what is left to check.
        do {
            if try await clearRemoteCopy() {
                _ = await ask(.openArcAgain)
            }
        } catch {
            setCloudCheck("Lifeboat stopped while handling that copy: \(SetupFlow.describe(error))")
        }
        return true
    }

    /// The copy Arc may have uploaded to the new database. Read it whole,
    /// save it, show it; delete exactly that, only once confirmed; then look
    /// again. true when the database holds no sidebar copy at the end.
    func clearRemoteCopy() async throws -> Bool {
        detail = "Reading the sidebar copy in your database…"
        let listing = try await firebase.listSidebarCopy(projectID: projectID, uid: uid)
        if let why = listing.uncertain {
            setCloudCheck("Lifeboat could not tell what is in the copy in your database (\(why)), so it deleted nothing.")
            _ = await ask(.remoteManual)
            return false
        }
        if listing.documents.isEmpty {
            log.write("The database holds no sidebar copy")
            return true
        }
        let export = try writeExport(listing.documents)
        exportPath = export.path
        remoteCount = listing.documents.count
        if await ask(.confirmRemoteClear) != .go {
            setCloudCheck("You kept the \(remoteCount) documents in your database.")
            _ = await ask(.remoteManual)
            return false
        }
        try await ensureArcClosed()
        // The saved copy must still be exactly what was written.
        if let problem = exportProblem() {
            setCloudCheck("The saved copy of the documents \(problem), so nothing was deleted.")
            _ = await ask(.remoteManual)
            return false
        }
        screen = .working
        detail = "Deleting \(remoteCount) documents…"
        var deleteError: Error?
        do {
            let (path, size, digest, sys) = (exportPath, exportSize, exportDigest, system)
            try await firebase.deleteSidebarDocuments(projectID: projectID, uid: uid, documents: listing.documents) {
                if Task.isCancelled { return "The run was stopped, so nothing was deleted." }
                if sys.arcRunning() != false { return "Arc was open again, so nothing was deleted." }
                return SetupFlow.exportProblem(path: path, size: size, digest: digest)
                    .map { "The saved copy of the documents \($0), so nothing was deleted." }
            }
        } catch {
            deleteError = error
        }
        // Whatever the answer was (it can be lost), look again.
        try await ensureArcClosed()
        screen = .working
        detail = "Checking your database again…"
        let after: RemoteListing
        do {
            after = try await firebase.listSidebarCopy(projectID: projectID, uid: uid)
        } catch {
            setCloudCheck("Lifeboat could not check whether the \(remoteCount) documents were deleted (\(SetupFlow.describe(error))).")
            _ = await ask(.remoteManual)
            return false
        }
        let listed = Set(listing.documents.map(\.name))
        let left = after.documents.filter { listed.contains($0.name) }.count
        let added = after.documents.filter { !listed.contains($0.name) }.count
        if deleteError != nil || after.uncertain != nil || left > 0 || added > 0 {
            var what: [String] = []
            if let e = deleteError { what.append("The delete did not go through as asked: \(SetupFlow.describe(e))") }
            if after.uncertain != nil { what.append("Lifeboat could not read the copy again.") }
            if left == remoteCount { what.append("None of the \(remoteCount) documents were deleted.") } else if left > 0 {
                what.append("\(remoteCount - left) of the \(remoteCount) documents were deleted, \(left) are still there.")
            } else if after.uncertain == nil {
                what.append(deleteError == nil ? "The \(remoteCount) documents were deleted."
                    : "Lifeboat did not get a clear answer to the delete; the \(remoteCount) documents now read as gone.")
            }
            if added > 0 { what.append("\(added) new documents appeared since (Arc open on another device?).") }
            setCloudCheck(what.joined(separator: " "))
            _ = await ask(.remoteManual)
            return false
        }
        log.write("The \(remoteCount) documents are gone and nothing new appeared")
        return true
    }

    /// Writes the documents, whole, into a new file in the private backup
    /// folder (created exclusively, readable only by you), notes its SHA-256,
    /// and reads it back before anything is deleted.
    func writeExport(_ docs: [RemoteDocument]) throws -> URL {
        let folder = URL(fileURLWithPath: pinnedBackup, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw Stop.failed("The backup folder is missing, so nothing was deleted.")
        }
        var objects: [Any] = []
        for d in docs { objects.append(try JSONSerialization.jsonObject(with: d.json)) }
        let export: [String: Any] = [
            "about": "Firestore documents in sync/sidebar/<UID>, as Lifeboat read them before deleting them (Firestore REST format).",
            "project": projectID,
            "collection": "sync/sidebar/\(uid)",
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "documents": objects,
        ]
        let data = try JSONSerialization.data(withJSONObject: export, options: [.prettyPrinted, .sortedKeys])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let stamp = f.string(from: Date())
        var url: URL?
        for n in 0..<20 {
            let candidate = folder.appendingPathComponent("firestore-sidebar-\(stamp)\(n == 0 ? "" : "-\(n)").json")
            let fd = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if fd < 0 {
                if errno == EEXIST { continue }
                throw Stop.failed("Could not save a copy of the documents, so nothing was deleted.")
            }
            let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            let synced = fsync(fd) == 0
            close(fd)
            guard written == data.count, synced else {
                throw Stop.failed("Could not save a copy of the documents, so nothing was deleted.")
            }
            url = candidate
            break
        }
        guard let url else { throw Stop.failed("Could not save a copy of the documents, so nothing was deleted.") }
        exportPath = url.path
        exportDigest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        exportSize = data.count
        // Read back: the same bytes, and the same documents.
        guard exportProblem() == nil,
              let o = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let list = o["documents"] as? [[String: Any]], list.count == docs.count,
              zip(list, docs).allSatisfy({ $0["name"] as? String == $1.name && $0["updateTime"] as? String == $1.updateTime }) else {
            throw Stop.failed("The saved copy of the documents did not read back, so nothing was deleted.")
        }
        log.write("Saved \(docs.count) documents to \(url.path)")
        return url
    }

    /// nil when the export is still the regular file, readable only by you,
    /// with exactly the bytes written; otherwise what is wrong with it.
    func exportProblem() -> String? {
        SetupFlow.exportProblem(path: exportPath, size: exportSize, digest: exportDigest)
    }

    nonisolated static func exportProblem(path: String, size: Int, digest: String) -> String? {
        guard !path.isEmpty, !digest.isEmpty else { return "is missing" }
        var st = stat()
        guard lstat(path, &st) == 0 else { return errno == ENOENT ? "is missing" : "cannot be checked" }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return "is no longer a plain file" }
        guard (st.st_mode & 0o777) == 0o600 else { return "has changed permissions" }
        guard Int(st.st_size) == size,
              let data = FileManager.default.contents(atPath: path) else { return "has changed" }
        let d = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return d == digest ? nil : "has changed"
    }

    func setCloudCheck(_ what: String) {
        var t = what + " Your spaces are back on this Mac, but don't open Arc yet: it could download the copy in your database over them. In the Firebase console, open Firestore, Data, sync, sidebar, \(uid), and look first."
        if !exportPath.isEmpty {
            if let p = exportProblem() {
                t += " The copy Lifeboat saved in \(exportPath) \(p): do not rely on it."
            } else {
                t += " A full copy of the documents that were there is saved in \(exportPath)."
            }
        }
        if !keptSidebar.isEmpty { t += " The sidebar Arc had before the restore is kept as \(keptSidebar)." }
        cloudCheck = t
        log.write("Cloud copy needs a check")
    }

    static func describe(_ e: Error) -> String {
        switch e {
        case FirebaseError.failed(let m), Stop.failed(let m): return m
        case FirebaseError.cancelled, Stop.cancelled, is CancellationError: return "stopped"
        default: return String(describing: e)
        }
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
        let r = await cleanUp()
        signOutReport = r
        log.write("Sign-out: \(r.clean ? "clean" : "NOT clean: \(r.tool), local files removed: \(r.localRemoved)")")
    }

    func end(_ s: Screen) {
        ended = true
        screen = s
        cancelAllowed = false
        switch s {
        case .failed: log.write("End: failed (the reason is shown on screen)")
        default: log.write("End: \(s)")
        }
        persistUnresolved()
        log.flush()
        onFinish?(s)
    }

    /// What the end screens say about the Google sign-out.
    public var signOutMessage: String {
        guard let r = signOutReport else { return "" }
        return SetupFlow.signOutText(r)
    }

    /// Two separate facts: what happened in the Google account, and what is
    /// left on this Mac.
    nonisolated public static func signOutText(_ r: SignOutReport) -> String {
        let revoke = "To be sure, remove \"Firebase CLI\" from the apps with access to your Google account: myaccount.google.com/permissions"
        let google: String
        switch r.tool {
        case .signedOut: google = "Lifeboat signed out of Google."
        case .notNeeded: google = "Lifeboat is not signed in to Google."
        case .unconfirmed: google = "Google's Firebase tool signed out but warned, so its access may still be listed in your Google account. " + revoke
        case .skippedUnverified: google = "Lifeboat did not run Google's Firebase tool to sign out, because the tool could not be verified. " + revoke
        case .failed: google = "Google's Firebase tool could not sign out. " + revoke
        }
        let mac = r.localRemoved
            ? "Nothing of the Firebase tool's sign-in is left on this Mac."
            : "Lifeboat could not remove the Firebase tool's files (its sign-in among them) from ~/Library/Application Support/Lifeboat/firebase. Delete that folder."
        return google + " " + mac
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
        let text = """
            screen=\(name)
            message=\(message)
            project=\(projectID)
            email=\(accountEmail)
            steps=\(steps)
            signout=\(so)
            cloud=\(cloudCheck ?? "")
            export=\(exportPath)
            updates=\(updatesOff.map { $0 ? "off" : "on" } ?? "unknown")
            notes=\(notes.joined(separator: " | "))
            log=\(log.file.path)

            """
        try? Data(text.utf8).write(to: f)
    }
}
