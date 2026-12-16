import Foundation

/// Test double for FirebaseService: no network, no Google. Every call is
/// appended to a log file (one line per call, never the password) so tests can
/// check the order. Modes (LIFEBOAT_FAKE_FIREBASE_MODE), comma-separated:
///   normal            terms not accepted on the first addFirebase; email
///                     sign-in off for the first two checks; two documents in
///                     the remote sidebar copy
///   remote-empty      the remote sidebar copy is empty
///   remote-uncertain  the remote sidebar copy has nested data
///   fail-database     createDatabase fails
///   fail-signin       signIn fails
///   slow-signin       signIn waits (up to a minute) until cancelled
///   stale             a stored sign-in from an earlier run exists at start
///   logout-fails      signOut cannot sign the tool out
///   email-error       the sign-in config cannot be read
public final class FakeFirebase: FirebaseService, @unchecked Sendable {
    let logFile: URL
    let modes: Set<String>
    private let lock = NSLock()
    private var addFirebaseCalls = 0
    private var emailChecks = 0
    private var stored: Bool
    public let uid = "FakeUid0123456789abcdefXYZ"

    public init(logFile: URL, mode: String) {
        self.logFile = logFile
        self.modes = Set(mode.split(separator: ",").map { String($0) })
        self.stored = modes.contains("stale")
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
    }

    func has(_ m: String) -> Bool { modes.contains(m) }

    func record(_ s: String) {
        lock.withLock {
            guard let h = try? FileHandle(forWritingTo: logFile) else { return }
            defer { try? h.close() }
            h.seekToEndOfFile()
            h.write(Data((s + "\n").utf8))
        }
    }

    func pause() async throws {
        try await Task.sleep(nanoseconds: 50_000_000)
        if Task.isCancelled { throw FirebaseError.cancelled }
    }

    public var hasStoredSignIn: Bool { lock.withLock { stored } }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        record("prepare")
        progress(1)
        try await pause()
    }

    public func signIn(onURL: @escaping @Sendable (URL) -> Void) async throws -> String {
        record("signIn")
        lock.withLock { stored = true }   // the tool stores a sign-in as soon as it starts
        if has("slow-signin") {
            for _ in 0..<600 { try await pause() }
        }
        try await pause()
        if has("fail-signin") { throw FirebaseError.failed("Fake sign-in failure.") }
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
        if has("normal") && n == 1 { throw FirebaseError.termsNotAccepted }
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
        if has("fail-database") { throw FirebaseError.failed("Fake database failure.") }
    }

    public func emailSignIn(projectID: String) async -> EmailSignInState {
        let n = lock.withLock { emailChecks += 1; return emailChecks }
        record("emailSignIn \(projectID) #\(n)")
        try? await pause()
        if has("email-error") { return .error("HTTP 403: fake") }
        return (!has("normal") || n > 2) ? .on : .off
    }

    public func disableSignUp(projectID: String) async throws {
        record("disableSignUp \(projectID)")
        try await pause()
    }

    public func createAccount(projectID: String, email: String, password: String) async throws -> String {
        record("createAccount \(projectID) \(email) password-length=\(password.count)")
        try await pause()
        return uid
    }

    public func deployRules(projectID: String, rules: String) async throws {
        let pinned = rules.contains("request.auth.uid == \"\(uid)\"")
        record("deployRules \(projectID) pinned=\(pinned)")
        try await pause()
    }

    func docs(_ projectID: String, _ uid: String) -> [RemoteDocument] {
        let base = "projects/\(projectID)/databases/(default)/documents/sync/sidebar/\(uid)"
        return [RemoteDocument(name: "\(base)/fakeA", updateTime: "2026-12-16T10:00:00.000001Z"),
                RemoteDocument(name: "\(base)/fakeB", updateTime: "2026-12-16T10:00:00.000002Z")]
    }

    public func listSidebarCopy(projectID: String, uid: String) async throws -> RemoteListing {
        record("listSidebarCopy \(projectID) sync/sidebar/\(uid)")
        try await pause()
        if has("remote-uncertain") { return RemoteListing(documents: docs(projectID, uid), uncertain: "A document has nested data.") }
        if has("remote-empty") { return RemoteListing(documents: [], uncertain: nil) }
        return RemoteListing(documents: docs(projectID, uid), uncertain: nil)
    }

    public func deleteSidebarDocuments(projectID: String, uid: String, documents: [RemoteDocument]) async throws {
        let names = documents.map { ($0.name as NSString).lastPathComponent }.joined(separator: ",")
        record("deleteSidebarDocuments \(projectID) sync/sidebar/\(uid) n=\(documents.count) \(names)")
        try await pause()
    }

    public func signOut() async -> SignOutReport {
        let was = lock.withLock { () -> Bool in let w = stored; stored = false; return w }
        record("signOut stored=\(was)")
        if !was { return SignOutReport(tool: .notNeeded, localRemoved: true) }
        if has("logout-fails") { return SignOutReport(tool: .failed("fake logout failure"), localRemoved: true) }
        return SignOutReport(tool: .signedOut, localRemoved: true)
    }

    public func forgetStoredSignInNow() {
        lock.withLock { stored = false }
        record("forgetStoredSignInNow")
    }
}
