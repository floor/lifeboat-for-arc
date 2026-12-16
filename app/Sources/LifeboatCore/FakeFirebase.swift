import Foundation

/// Test double for FirebaseService: no network, no Google. Every call is
/// appended to a log file (one line per call, never the password) so tests can
/// check the order. Modes (LIFEBOAT_FAKE_FIREBASE_MODE):
///   normal            terms not accepted on the first addFirebase; email
///                     sign-in off for the first two checks
///   fail-database     createDatabase fails
///   fail-signin       signIn fails
public final class FakeFirebase: FirebaseService, @unchecked Sendable {
    let logFile: URL
    let mode: String
    private let lock = NSLock()
    private var addFirebaseCalls = 0
    private var emailChecks = 0
    private var signedIn = false
    public private(set) var uid = "FakeUid0123456789abcdefXYZ"

    public init(logFile: URL, mode: String) {
        self.logFile = logFile
        self.mode = mode
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
    }

    func record(_ s: String) {
        lock.lock(); defer { lock.unlock() }
        guard let h = try? FileHandle(forWritingTo: logFile) else { return }
        defer { try? h.close() }
        h.seekToEndOfFile()
        h.write(Data((s + "\n").utf8))
    }

    func pause() async throws {
        try await Task.sleep(nanoseconds: 50_000_000)
        if Task.isCancelled { throw FirebaseError.cancelled }
    }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        record("prepare")
        progress(1)
        try await pause()
    }

    public func signIn(onURL: @escaping @Sendable (URL) -> Void) async throws -> String {
        record("signIn")
        try await pause()
        if mode == "fail-signin" { throw FirebaseError.failed("Fake sign-in failure.") }
        lock.withLock { signedIn = true }
        return "someone@example.com"
    }

    public func createProject(id: String, displayName: String) async throws {
        record("createProject \(id) \(displayName)")
        try await pause()
        try await addFirebase(projectID: id)
    }

    public func addFirebase(projectID: String) async throws {
        let n = lock.withLock { addFirebaseCalls += 1; return addFirebaseCalls }
        record("addFirebase \(projectID) #\(n)")
        try await pause()
        if mode == "normal" && n == 1 { throw FirebaseError.termsNotAccepted }
    }

    public func createAppleApp(projectID: String, bundleID: String) async throws -> String {
        record("createAppleApp \(projectID) \(bundleID)")
        try await pause()
        return "1:000000000000:ios:fake"
    }

    public func downloadConfig(projectID: String, appID: String, to file: URL) async throws {
        record("downloadConfig \(projectID) \(appID)")
        try await pause()
        let plist: [String: Any] = [
            "BUNDLE_ID": AppEnvironment.arcBundleID,
            "PROJECT_ID": projectID,
            "API_KEY": "synthetic",
            "GOOGLE_APP_ID": appID,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: file)
    }

    public func enableFirestore(projectID: String) async throws {
        record("enableFirestore \(projectID)")
        try await pause()
    }

    public func createDatabase(projectID: String, location: DatabaseLocation) async throws {
        record("createDatabase \(projectID) \(location.rawValue)")
        try await pause()
        if mode == "fail-database" { throw FirebaseError.failed("Fake database failure.") }
    }

    public func emailSignInEnabled(projectID: String) async throws -> Bool {
        let n = lock.withLock { emailChecks += 1; return emailChecks }
        record("emailSignInEnabled \(projectID) #\(n)")
        try await pause()
        return mode != "normal" || n > 2
    }

    public func createAccount(projectID: String, email: String, password: String) async throws -> String {
        record("createAccount \(projectID) \(email) password-length=\(password.count)")
        try await pause()
        return uid
    }

    public func disableSignUp(projectID: String) async throws {
        record("disableSignUp \(projectID)")
        try await pause()
    }

    public func deployRules(projectID: String, rules: String) async throws {
        let pinned = rules.contains("request.auth.uid == \"\(uid)\"")
        record("deployRules \(projectID) pinned=\(pinned)")
        try await pause()
    }

    public func clearSidebarCopy(projectID: String, uid: String) async throws {
        record("clearSidebarCopy \(projectID) sync/sidebar/\(uid)")
        try await pause()
    }

    public func signOut() async {
        let was = lock.withLock { let w = signedIn; signedIn = false; return w }
        record("signOut wasSignedIn=\(was)")
    }
}
