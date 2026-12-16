import Foundation

/// Test double for FirebaseService: no network, no Google. Every call is
/// appended to a log file (one line per call, never the password) so tests can
/// check the order. Modes (LIFEBOAT_FAKE_FIREBASE_MODE), comma-separated:
///   normal            terms not accepted on the first addFirebase; email
///                     sign-in off for the first two checks; two documents in
///                     the remote sidebar copy (with real-looking spaces)
///   remote-empty      the remote sidebar copy is empty
///   remote-uncertain  the remote sidebar copy has nested data
///   list-error        reading the remote copy fails
///   delete-conflict   the delete commit is refused (a document changed)
///   delete-lost       the delete commit's answer is lost (it did happen)
///   remote-new        a new document appears right after the delete
///   reread-uncertain  reading the copy again (after the delete) is not understood
///   fail-database     createDatabase fails
///   fail-signup       turning off sign-ups fails
///   fail-signin       signIn fails
///   slow-signin       signIn waits (up to a minute) until cancelled
///   slow-logout       signOut takes a second (and is not cancellable)
///   stale             a stored sign-in from an earlier run exists at start
///   logout-fails      signOut cannot sign the tool out
///   local-stuck       the tool's local files cannot be removed
///   email-error       the sign-in config cannot be read
public final class FakeFirebase: FirebaseService, @unchecked Sendable {
    let logFile: URL
    let modes: Set<String>
    private let lock = NSLock()
    private var addFirebaseCalls = 0
    private var emailChecks = 0
    private var stored: Bool
    private var remote: [RemoteDocument]?
    private var listCalls = 0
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
        if has("fail-signup") { throw FirebaseError.failed("Fake sign-up switch failure.") }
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

    static func doc(_ base: String, _ id: String, _ t: String, title: String) -> RemoteDocument {
        let d: [String: Any] = [
            "name": "\(base)/\(id)", "createTime": t, "updateTime": t,
            "fields": ["title": ["stringValue": title], "device": ["stringValue": "another Mac"]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
        return RemoteDocument(name: "\(base)/\(id)", updateTime: t, json: data)
    }

    /// The remote copy: two documents holding real-looking spaces (from
    /// another device), until deleted.
    func current(_ projectID: String, _ uid: String) -> [RemoteDocument] {
        lock.withLock {
            if remote == nil {
                let base = "projects/\(projectID)/databases/(default)/documents/sync/sidebar/\(uid)"
                remote = has("remote-empty") ? [] : [
                    FakeFirebase.doc(base, "fakeA", "2026-12-16T10:00:00.000001Z", title: "Work"),
                    FakeFirebase.doc(base, "fakeB", "2026-12-16T10:00:00.000002Z", title: "Research"),
                ]
            }
            return remote!
        }
    }

    public func listSidebarCopy(projectID: String, uid: String) async throws -> RemoteListing {
        record("listSidebarCopy \(projectID) sync/sidebar/\(uid)")
        try await pause()
        if has("list-error") { throw FirebaseError.failed("Fake listing failure.") }
        let n = lock.withLock { listCalls += 1; return listCalls }
        if has("reread-uncertain"), n > 1 { return RemoteListing(documents: [], uncertain: "An answer from the database was not understood.") }
        let docs = current(projectID, uid)
        if has("remote-uncertain") { return RemoteListing(documents: [], uncertain: "A document there holds nested data.") }
        return RemoteListing(documents: docs, uncertain: nil)
    }

    /// Tests: runs during the delete's own wait (like a sign-in refresh),
    /// before the last check.
    public var duringDelete: (@Sendable () -> Void)?

    public func deleteSidebarDocuments(projectID: String, uid: String, documents: [RemoteDocument],
                                       lastCheck: @escaping @Sendable () -> String?) async throws {
        let names = documents.map(\.id).joined(separator: ",")
        record("deleteSidebarDocuments \(projectID) sync/sidebar/\(uid) n=\(documents.count) \(names)")
        try await pause()
        duringDelete?()
        if let problem = lastCheck() {
            record("deleteSidebarDocuments not sent")
            throw FirebaseError.failed(problem)
        }
        if has("delete-conflict") { throw FirebaseError.failed("Fake conflict: a document changed (none were deleted).") }
        let gone = Set(documents.map(\.name))
        lock.withLock {
            remote = (remote ?? []).filter { !gone.contains($0.name) }
            if has("remote-new") {
                let base = "projects/\(projectID)/databases/(default)/documents/sync/sidebar/\(uid)"
                remote!.append(FakeFirebase.doc(base, "fakeNew", "2026-12-16T10:05:00.000000Z", title: "Space 1"))
            }
        }
        if has("delete-lost") { throw FirebaseError.failed("Fake lost answer.") }
    }

    public func signOut() async -> SignOutReport {
        let was = lock.withLock { () -> Bool in let w = stored; stored = false; return w }
        record("signOut stored=\(was)")
        if has("slow-logout") {
            // Like the real tool: a cancelled task would stop it, and report failure.
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch {
                record("signOut interrupted")
                return SignOutReport(tool: .failed("interrupted"), localRemoved: !has("local-stuck"))
            }
        }
        let local = !has("local-stuck")
        if !was { return SignOutReport(tool: .notNeeded, localRemoved: local) }
        if has("logout-fails") { return SignOutReport(tool: .failed("fake logout failure"), localRemoved: local) }
        return SignOutReport(tool: .signedOut, localRemoved: local)
    }

    public func removeLocalFiles() -> Bool { !has("local-stuck") }
}
