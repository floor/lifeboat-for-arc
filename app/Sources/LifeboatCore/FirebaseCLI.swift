import Foundation
import CryptoKit

/// The real FirebaseService: Google's official Firebase CLI (standalone binary,
/// pinned version and SHA-256) plus a few Google REST calls made with the CLI's
/// own sign-in. The CLI runs with its own private HOME inside Lifeboat's support
/// folder, so its sign-in never mixes with a Firebase CLI the user may have.
///
/// Rules:
/// - The CLI is never started unless the file on disk matches the pin. That
///   includes sign-out: an unverified tool is not run, and the user is told how
///   to remove its access in their Google account.
/// - Nothing the CLI prints during sign-in is logged; only fixed milestones.
/// - The access token is read in memory only, never logged or copied.
///
/// UNTESTED against Google: tests use FakeFirebase. See app/README.md.
public final class FirebaseCLI: FirebaseService, @unchecked Sendable {
    // firebase.tools/bin/macos/v15.40.0 redirects to the GitHub release asset
    // firebase-tools-macos of firebase/firebase-tools v15.40.0, whose published
    // digest is this SHA-256. The binary is x86_64 only and not code-signed.
    public static let version = "15.40.0"
    public static let downloadURL = URL(string: "https://firebase.tools/bin/macos/v15.40.0")!
    public static let sha256 = "f6c443fad8fc6c9c332306b1ebf58e01f45a0e50adc02f3703cb137642012f74"
    public static let size: Int64 = 308_016_799

    let log: Log
    let root: URL          // <support>/firebase
    let pinSHA256: String
    let pinSize: Int64
    let download: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL
    /// Called right before any start of the CLI (tests count launches).
    let willLaunch: @Sendable ([String]) -> Void
    /// Sends one REST request (tests replace it; no network then).
    let transport: @Sendable (URLRequest) async throws -> (Int, Data)
    /// How long the tool may take to sign out, and how long it then has
    /// between SIGTERM and SIGKILL.
    let logoutTimeout: Double
    let stopGrace: Double

    var binary: URL { root.appendingPathComponent("bin/firebase") }
    var cliHome: URL { root.appendingPathComponent("home", isDirectory: true) }
    var work: URL { root.appendingPathComponent("work", isDirectory: true) }
    var configstore: URL { cliHome.appendingPathComponent(".config/configstore/firebase-tools.json") }

    private let lock = NSLock()
    private var current: PTYProcess?

    public init(supportDir: URL, log: Log,
                pinSHA256: String = FirebaseCLI.sha256, pinSize: Int64 = FirebaseCLI.size,
                download: (@Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL)? = nil,
                willLaunch: @escaping @Sendable ([String]) -> Void = { _ in },
                transport: (@Sendable (URLRequest) async throws -> (Int, Data))? = nil,
                logoutTimeout: Double = 60, stopGrace: Double = 5) {
        self.root = supportDir.appendingPathComponent("firebase", isDirectory: true)
        self.log = log
        self.pinSHA256 = pinSHA256
        self.pinSize = pinSize
        self.download = download ?? { url, progress in
            try await Downloader(progress: progress, expected: FirebaseCLI.size).download(url)
        }
        self.willLaunch = willLaunch
        self.logoutTimeout = logoutTimeout
        self.stopGrace = stopGrace
        self.transport = transport ?? { req in
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
    }

    // MARK: - Tools

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: cliHome, withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        for d in [root, binary.deletingLastPathComponent(), cliHome, work] {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
        }
        if isVerified() {
            if FirebaseCLI.needsRosetta() { throw FirebaseError.rosettaNeeded }
            log.write("Firebase CLI \(FirebaseCLI.version) already present and verified")
            progress(1)
            return
        }
        // A file that does not match is removed first, so nothing can run it later.
        if fm.fileExists(atPath: binary.path) {
            log.write("The Firebase CLI on disk does not match the pin; removing it")
            try fm.removeItem(at: binary)
        }
        if FirebaseCLI.needsRosetta() { throw FirebaseError.rosettaNeeded }
        log.write("Downloading the Firebase CLI \(FirebaseCLI.version) from \(FirebaseCLI.downloadURL)")
        let tmp = try await download(FirebaseCLI.downloadURL, progress)
        defer { try? fm.removeItem(at: tmp) }
        guard (try? FirebaseCLI.verify(tmp, sha256: pinSHA256, size: pinSize)) == true else {
            throw FirebaseError.failed("Google's Firebase tool did not match its published checksum, so it was not used.")
        }
        try fm.moveItem(at: tmp, to: binary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        guard isVerified() else { throw FirebaseError.failed("Google's Firebase tool could not be checked after download.") }
        log.write("Firebase CLI verified (size and SHA-256)")
    }

    /// The file on disk matches the pin: size and SHA-256, computed again on
    /// every call (no shortcut on size, date or inode).
    func isVerified() -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: binary.path),
              (a[.type] as? FileAttributeType) == .typeRegular else { return false }
        return (try? FirebaseCLI.verify(binary, sha256: pinSHA256, size: pinSize)) == true
    }

    func requireVerified() throws {
        guard isVerified() else {
            throw FirebaseError.failed("Google's Firebase tool is missing or does not match its published checksum, so Lifeboat did not run it.")
        }
    }

    /// Size and SHA-256 must match the pinned release.
    public static func verify(_ file: URL, sha256: String = FirebaseCLI.sha256, size: Int64 = FirebaseCLI.size) throws -> Bool {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard (attrs[.size] as? NSNumber)?.int64Value == size else { return false }
        return try sha256Hex(file) == sha256
    }

    public static func sha256Hex(_ file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let d = try h.read(upToCount: 4 << 20) ?? Data()
            if d.isEmpty { break }
            hasher.update(data: d)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Apple silicon without Rosetta cannot run the x86_64-only CLI.
    public static func needsRosetta() -> Bool {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard machine == "arm64" else { return false }
        return !FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
    }

    var cliEnvironment: [String: String] {
        [
            "HOME": cliHome.path,
            "XDG_CONFIG_HOME": cliHome.appendingPathComponent(".config").path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "NO_UPDATE_NOTIFIER": "1",
            "LANG": "en_US.UTF-8",
            "TERM": "xterm-256color",
        ]
    }

    // MARK: - Running the CLI

    struct Output {
        let code: Int32
        let stdout: String
        let stderr: String
        /// The deadline passed and the tool was stopped (its result is unknown).
        var timedOut = false
    }

    /// Runs the CLI, only if the file verifies right now. Logged: the command
    /// and the exit status; the output stays in memory.
    ///
    /// `cancellable: true`: a cancellation, even one that lands while the tool
    /// is being checked or started, means it is not started or is stopped.
    /// `cancellable: false` (sign-out): it keeps running when the calling task
    /// is cancelled. In both cases the deadline stops it: SIGTERM, then SIGKILL
    /// after `grace`; reading its output is bounded too, and the process is
    /// reaped before this returns.
    func cli(_ args: [String], directory: URL? = nil, cancellable: Bool = true,
             timeout: Double = 600, grace: Double = 5) async throws -> Output {
        let child = ChildGuard(grace: grace)
        return try await withTaskCancellationHandler {
            if cancellable, Task.isCancelled { throw FirebaseError.cancelled }
            try requireVerified()
            log.write("$ firebase \(args.first ?? "")")
            let p = Process()
            p.executableURL = binary
            p.arguments = args
            p.environment = cliEnvironment
            p.currentDirectoryURL = directory ?? work
            p.standardInput = FileHandle.nullDevice
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            let outDrain = PipeDrain(out), errDrain = PipeDrain(err)
            let timer = DispatchWorkItem { child.expire() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            defer { timer.cancel() }
            let launches = willLaunch
            let code: Int32? = await withCheckedContinuation { (c: CheckedContinuation<Int32?, Never>) in
                p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
                do {
                    launches(args)
                    if try !child.start(p) {
                        p.terminationHandler = nil
                        c.resume(returning: nil)
                    }
                } catch {
                    p.terminationHandler = nil
                    c.resume(returning: 127)
                }
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
            }
            let drainEnd = DispatchTime.now() + 2   // one bound for both pipes
            let o = Output(code: code ?? -1,
                           stdout: String(decoding: outDrain.finish(until: drainEnd), as: UTF8.self),
                           stderr: String(decoding: errDrain.finish(until: drainEnd), as: UTF8.self),
                           timedOut: child.timedOut)
            guard code != nil else {
                log.write("  (not started: stopped first)")
                throw FirebaseError.cancelled
            }
            log.write("  (exit \(o.code)\(o.timedOut ? ", stopped at the time limit" : ""))")
            if cancellable, Task.isCancelled || (child.stopped && !o.timedOut) { throw FirebaseError.cancelled }
            return o
        } onCancel: {
            if cancellable { child.stop() }
        }
    }

    /// Runs with --json; returns "result" or throws with the CLI's error text
    /// (which is logged, masked).
    func cliJSON(_ args: [String], directory: URL? = nil) async throws -> Any? {
        let o = try await cli(args + ["--json"], directory: directory)
        let obj = o.stdout.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        if o.code == 0, obj?["status"] as? String == "success" { return obj?["result"] }
        let raw = (obj?["error"] as? String) ?? "The Firebase tool stopped (exit \(o.code))."
        let msg = String(Log.redact(raw).prefix(400))
        // The tool's own words are shown on screen, never written to the log.
        log.write("  the tool reported an error")
        throw FirebaseError.failed(msg)
    }

    // MARK: - Sign-in

    public func signIn(onURL: @escaping @Sendable (URL) -> Void) async throws -> String {
        if Task.isCancelled { throw FirebaseError.cancelled }
        log.write("Google sign-in: starting the Firebase tool's browser sign-in")
        let pty = PTYProcess(executable: binary, arguments: ["login"], environment: cliEnvironment,
                             directory: work, grace: stopGrace)
        lock.withLock { current = pty }
        defer { lock.withLock { current = nil } }
        let monitor = LoginMonitor()
        let log = self.log
        let launches = willLaunch
        let verify = { [self] in try requireVerified() }
        let code = try await pty.run(beforeStart: { try verify(); launches(["login"]) }) { chunk in
            let r = monitor.feed(chunk)
            for a in r.answers { pty.send(a) }
            if let url = r.url { onURL(url) }
            // Only fixed milestones are logged, never the tool's own output.
            for m in r.milestones { log.write("Google sign-in: \(m)") }
            if r.remoteFallback { pty.terminate() }
        }
        log.write("Google sign-in: the tool ended (exit \(code))")
        if Task.isCancelled { throw FirebaseError.cancelled }
        if monitor.fellBackToRemote {
            throw FirebaseError.failed("Google's Firebase tool could not use this Mac's browser for the sign-in, so Lifeboat stopped it.")
        }
        guard code == 0, let email = monitor.email else {
            throw FirebaseError.failed("The Google sign-in did not finish.")
        }
        return email
    }

    // MARK: - Project

    public func createProject(id: String, displayName: String) async throws {
        do {
            _ = try await cliJSON(["projects:create", id, "--display-name", displayName, "--non-interactive"])
        } catch FirebaseError.failed(let msg) {
            let m = msg.lowercased()
            if m.contains("already exists") || m.contains("409") { throw FirebaseError.projectIDTaken }
            // The Google Cloud project is made first; adding Firebase to it is
            // refused (403) until the Firebase terms are accepted in the console.
            if m.contains("add firebase") || m.contains("terms") || m.contains("403") { throw FirebaseError.termsNotAccepted }
            throw FirebaseError.failed(msg)
        }
    }

    public func addFirebase(projectID: String) async throws {
        do {
            _ = try await cliJSON(["projects:addfirebase", projectID, "--non-interactive"])
        } catch FirebaseError.failed(let msg) {
            let m = msg.lowercased()
            if m.contains("already") { return }
            if m.contains("add firebase") || m.contains("terms") || m.contains("403") || m.contains("permission") {
                throw FirebaseError.termsNotAccepted
            }
            throw FirebaseError.failed(msg)
        }
    }

    public func createAppleApp(projectID: String, bundleID: String) async throws -> String {
        let r = try await cliJSON(["apps:create", "IOS", "Arc", "--bundle-id", bundleID,
                                   "--project", projectID, "--non-interactive"])
        guard let appID = (r as? [String: Any])?["appId"] as? String else {
            throw FirebaseError.failed("Firebase did not return an app ID.")
        }
        return appID
    }

    public func downloadConfig(projectID: String, appID: String, to file: URL) async throws {
        try? FileManager.default.removeItem(at: file)
        let o = try await cli(["apps:sdkconfig", "IOS", appID, "--project", projectID, "--out", file.path,
                               "--non-interactive"])
        guard o.code == 0, FileManager.default.fileExists(atPath: file.path) else {
            throw FirebaseError.failed("Could not download the app's GoogleService-Info.plist.")
        }
    }

    // MARK: - Database and account (REST with the CLI's sign-in)

    public func enableFirestore(projectID: String) async throws {
        let url = URL(string: "https://serviceusage.googleapis.com/v1/projects/\(projectID)/services/firestore.googleapis.com:enable")!
        let (status, json) = try await rest("POST", url, body: [:], project: projectID)
        guard (200..<300).contains(status) else { throw FirebaseError.failed(FirebaseCLI.apiError("Enabling Firestore", status, json)) }
        try await waitForOperation(json, base: "https://serviceusage.googleapis.com/v1/", project: projectID)
    }

    public func createDatabase(projectID: String, location: DatabaseLocation) async throws {
        do {
            _ = try await cliJSON(["firestore:databases:create", "(default)", "--location", location.rawValue,
                                   "--project", projectID, "--non-interactive"])
        } catch FirebaseError.failed(let msg) where msg.lowercased().contains("already exists") {
            log.write("The database already exists.")
        }
    }

    var configURL: (String) -> URL {
        { URL(string: "https://identitytoolkit.googleapis.com/admin/v2/projects/\($0)/config")! }
    }

    public func emailSignIn(projectID: String) async -> EmailSignInState {
        do {
            let (status, json) = try await rest("GET", configURL(projectID), body: nil, project: projectID)
            // 404: Authentication not set up yet in the console, which is
            // what the user is about to do.
            if status == 404 { return .off }
            guard status == 200 else { return .error(FirebaseCLI.apiError("Reading the sign-in settings", status, json)) }
            // A 200 that cannot be read is an error, not "off".
            let unreadable = EmailSignInState.error("The sign-in settings could not be read.")
            guard let json else { return unreadable }
            guard let signIn = json["signIn"] else { return .off }
            guard let si = signIn as? [String: Any] else { return unreadable }
            guard let emailAny = si["email"] else { return .off }
            guard let email = emailAny as? [String: Any] else { return unreadable }
            if let e = email["enabled"], !(e is Bool) { return unreadable }
            let on = email["enabled"] as? Bool == true && email["passwordRequired"] as? Bool != false
            return on ? .on : .off
        } catch {
            return .error("Reading the sign-in settings failed: \(error.localizedDescription)")
        }
    }

    public func disableSignUp(projectID: String) async throws {
        let url = URL(string: configURL(projectID).absoluteString + "?updateMask=client.permissions.disabledUserSignup")!
        let body: [String: Any] = ["client": ["permissions": ["disabledUserSignup": true]]]
        let (status, json) = try await rest("PATCH", url, body: body, project: projectID)
        guard status == 200 else { throw FirebaseError.failed(FirebaseCLI.apiError("Turning off sign-ups", status, json)) }
        let (s2, j2) = try await rest("GET", configURL(projectID), body: nil, project: projectID)
        let off = ((j2?["client"] as? [String: Any])?["permissions"] as? [String: Any])?["disabledUserSignup"] as? Bool
        guard s2 == 200, off == true else { throw FirebaseError.failed("Sign-ups did not read back as off.") }
    }

    public func createAccount(projectID: String, email: String, password: String) async throws -> String {
        let url = URL(string: "https://identitytoolkit.googleapis.com/v1/projects/\(projectID)/accounts")!
        let (status, json) = try await rest("POST", url, body: ["email": email, "password": password], project: projectID)
        guard status == 200, let uid = json?["localId"] as? String, Firebase.isValidUID(uid) else {
            throw FirebaseError.failed(FirebaseCLI.apiError("Creating your account", status, json))
        }
        return uid
    }

    public func deployRules(projectID: String, rules: String) async throws {
        let dir = work.appendingPathComponent("rules-\(projectID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "firestore": { "rules": "firestore.rules" } }"#.utf8).write(to: dir.appendingPathComponent("firebase.json"))
        try Data(rules.utf8).write(to: dir.appendingPathComponent("firestore.rules"))
        _ = try await cliJSON(["deploy", "--only", "firestore:rules", "--project", projectID, "--non-interactive"], directory: dir)
    }

    // MARK: - The remote sidebar copy

    /// One commit holds at most 500 writes.
    static let maxDocuments = 500
    static let maxPages = 20

    /// A resource-name segment, safe inside a URL path (document IDs may hold
    /// "?", "#", "%" and other delimiters).
    static func segment(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"))!
    }

    static func isValidProjectID(_ s: String) -> Bool {
        s.range(of: #"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"#, options: .regularExpression) != nil
    }

    func sidebarPrefix(_ projectID: String, _ uid: String) -> String {
        "projects/\(projectID)/databases/(default)/documents/sync/sidebar/\(uid)"
    }

    func documentsURL(_ projectID: String, _ path: [String], suffix: String = "", query: [(String, String)] = []) -> URL {
        var s = "https://firestore.googleapis.com/v1/projects/\(FirebaseCLI.segment(projectID))/databases/(default)/documents"
        if !path.isEmpty { s += "/" + path.map(FirebaseCLI.segment).joined(separator: "/") }
        s += suffix
        if !query.isEmpty { s += "?" + query.map { "\($0.0)=\(FirebaseCLI.segment($0.1))" }.joined(separator: "&") }
        return URL(string: s)!
    }

    /// The document ID when `name` is a document directly in the collection.
    func directChild(_ name: String, of prefix: String) -> String? {
        guard name.hasPrefix(prefix + "/") else { return nil }
        let id = String(name.dropFirst(prefix.count + 1))
        return id.isEmpty || id.contains("/") ? nil : id
    }

    public func listSidebarCopy(projectID: String, uid: String) async throws -> RemoteListing {
        guard Firebase.isValidUID(uid), FirebaseCLI.isValidProjectID(projectID) else {
            throw FirebaseError.failed("Unexpected project or account.")
        }
        func unsure(_ why: String) -> RemoteListing { RemoteListing(documents: [], uncertain: why) }
        let prefix = sidebarPrefix(projectID, uid)
        var docs: [RemoteDocument] = []
        var names = Set<String>()
        var tokens = Set<String>()
        var token: String?
        var pages = 0
        repeat {
            pages += 1
            if pages > FirebaseCLI.maxPages { return unsure("The database answered with too many pages.") }
            var q = [("pageSize", "300"), ("showMissing", "true")]
            if let token { q.append(("pageToken", token)) }
            let (status, json) = try await rest("GET", documentsURL(projectID, ["sync", "sidebar", uid], query: q), body: nil, project: projectID)
            guard status == 200 else { throw FirebaseError.failed(FirebaseCLI.apiError("Reading the sidebar in your database", status, json)) }
            guard let json else { return unsure("An answer from the database could not be read.") }
            // A ListDocumentsResponse holds "documents" and/or "nextPageToken"
            // (an empty object is a legal empty page), nothing else.
            guard FirestoreShape.only(json, ["documents", "nextPageToken"]) else {
                return unsure("An answer from the database was not understood.")
            }
            if let raw = json["documents"] {
                guard let list = raw as? [Any] else { return unsure("An answer from the database could not be read.") }
                for item in list {
                    guard let d = item as? [String: Any], let name = d["name"] as? String else {
                        return unsure("A document could not be read.")
                    }
                    guard directChild(name, of: prefix) != nil else {
                        return unsure("The database answered with a document outside sync/sidebar/<UID>.")
                    }
                    // With showMissing, a document with only a name holds nested data.
                    if Set(d.keys) == ["name"] { return unsure("A document there holds nested data.") }
                    guard FirestoreShape.isDocument(d), let updated = d["updateTime"] as? String else {
                        return unsure("A document was not understood.")
                    }
                    guard names.insert(name).inserted else { return unsure("The database listed a document twice.") }
                    let data = try JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
                    docs.append(RemoteDocument(name: name, updateTime: updated, json: data))
                }
            }
            if docs.count > FirebaseCLI.maxDocuments {
                return unsure("There are more than \(FirebaseCLI.maxDocuments) documents.")
            }
            if let raw = json["nextPageToken"] {
                guard let t = raw as? String else { return unsure("An answer from the database could not be read.") }
                if t.isEmpty {
                    token = nil
                } else {
                    guard tokens.insert(t).inserted else { return unsure("The database repeated a page.") }
                    token = t
                }
            } else {
                token = nil
            }
        } while token != nil
        for d in docs {
            let url = documentsURL(projectID, ["sync", "sidebar", uid, d.id], suffix: ":listCollectionIds")
            let (status, json) = try await rest("POST", url, body: ["pageSize": 1], project: projectID)
            guard status == 200 else { throw FirebaseError.failed(FirebaseCLI.apiError("Checking a document", status, json)) }
            guard let json else { return unsure("An answer from the database could not be read.") }
            guard FirestoreShape.only(json, ["collectionIds", "nextPageToken"]) else {
                return unsure("An answer from the database was not understood.")
            }
            var ids: [String] = []
            if let raw = json["collectionIds"] {
                guard let l = raw as? [String] else { return unsure("An answer from the database could not be read.") }
                ids = l
            }
            if let more = json["nextPageToken"] {
                guard let m = more as? String else { return unsure("An answer from the database could not be read.") }
                if !m.isEmpty { return unsure("A document there holds nested data.") }
            }
            if !ids.isEmpty { return unsure("A document there holds nested data.") }
        }
        return RemoteListing(documents: docs, uncertain: nil)
    }

    public func deleteSidebarDocuments(projectID: String, uid: String, documents: [RemoteDocument],
                                       lastCheck: @escaping @Sendable () -> String?) async throws {
        guard Firebase.isValidUID(uid), FirebaseCLI.isValidProjectID(projectID) else {
            throw FirebaseError.failed("Unexpected project or account.")
        }
        let prefix = sidebarPrefix(projectID, uid)
        guard !documents.isEmpty, documents.count <= FirebaseCLI.maxDocuments,
              Set(documents.map(\.name)).count == documents.count,
              documents.allSatisfy({ directChild($0.name, of: prefix) != nil && !$0.updateTime.isEmpty }) else {
            throw FirebaseError.failed("Refusing to delete: the list is not exactly documents in sync/sidebar/<UID>.")
        }
        // One atomic commit: every delete only if that document is unchanged
        // since it was read, and either all of them happen or none.
        let writes: [[String: Any]] = documents.map {
            ["delete": $0.name, "currentDocument": ["updateTime": $0.updateTime]]
        }
        let (status, json) = try await rest("POST", documentsURL(projectID, [], suffix: ":commit"),
                                            body: ["writes": writes], project: projectID, lastCheck: lastCheck)
        guard status == 200 else {
            throw FirebaseError.failed(FirebaseCLI.apiError("Deleting the \(documents.count) documents (none were deleted)", status, json))
        }
        log.write("Deleted the \(documents.count) listed documents in sync/sidebar/<UID> (one commit)")
    }

    // MARK: - Sign-out and local files

    /// Unless the sign-in file is proven absent, a sign-in may be stored.
    public var hasStoredSignIn: Bool { !FirebaseCLI.confirmedAbsent(configstore) }

    enum Presence { case absent, present, unknown }

    /// lstat, without following links: absent only on ENOENT.
    static func presence(_ url: URL) -> Presence {
        var st = stat()
        if lstat(url.path, &st) == 0 { return .present }
        return errno == ENOENT ? .absent : .unknown
    }

    /// Proven gone: lstat says ENOENT, and the folder that held it (if it
    /// exists) can be listed and does not show it.
    static func confirmedAbsent(_ url: URL) -> Bool {
        guard presence(url) == .absent else { return false }
        let parent = url.deletingLastPathComponent()
        switch presence(parent) {
        case .absent: return true
        case .unknown: return false
        case .present:
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return false }
            return !names.contains(url.lastPathComponent)
        }
    }

    public func signOut() async -> SignOutReport {
        lock.withLock { current }?.terminate()
        var tool = SignOutReport.Tool.notNeeded
        if hasStoredSignIn {
            if isVerified() {
                do {
                    // Not stopped by a cancelled run; bounded in time.
                    let o = try await cli(["logout", "--non-interactive"], cancellable: false,
                                          timeout: logoutTimeout, grace: stopGrace)
                    tool = o.timedOut ? .unconfirmed
                        : FirebaseCLI.logoutResult(code: o.code, output: o.stdout + "\n" + o.stderr)
                } catch {
                    tool = .failed("Google's Firebase tool could not be started to sign out.")
                }
            } else {
                tool = .skippedUnverified
                log.write("Sign-out: the Firebase tool is not verified, so it was not run")
            }
        }
        let removed = removeLocalFiles()
        log.write("Sign-out: tool \(tool), local files removed: \(removed)")
        return SignOutReport(tool: tool, localRemoved: removed)
    }

    /// The tool prints success even when revoking its access failed (it
    /// warns, then says "Logged out"). Only a clean "Logged out" with no
    /// warning counts as signed out.
    static func logoutResult(code: Int32, output: String) -> SignOutReport.Tool {
        guard code == 0 else { return .failed("Google's Firebase tool could not sign out (exit \(code)).") }
        let o = stripANSI(output).lowercased()
        let warned = ["warn", "⚠", "invalid refresh token", "did not need to deauthorize", "unable", "could not", "error"]
            .contains { o.contains($0) }
        return (o.contains("logged out") && !warned) ? .signedOut : .unconfirmed
    }

    /// Removes the tool's private home (sign-in, settings, cache) and work
    /// folder (debug logs, rules), whatever the sign-in state. True when
    /// neither is left.
    public func removeLocalFiles() -> Bool {
        for d in [cliHome, work] where FirebaseCLI.presence(d) != .absent {
            // removeItem does not follow a link at this path: it removes the link.
            do { try FileManager.default.removeItem(at: d) } catch {
                log.write("Could not remove \(d.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return FirebaseCLI.confirmedAbsent(cliHome) && FirebaseCLI.confirmedAbsent(work)
    }

    // MARK: - REST

    /// The CLI keeps a short-lived access token in its own configstore. It is
    /// read here, in memory only; when it is close to expiry a harmless CLI
    /// command refreshes it first.
    func accessToken() async throws -> String {
        func read() -> (String, Double)? {
            guard let d = try? Data(contentsOf: configstore),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let t = o["tokens"] as? [String: Any], let a = t["access_token"] as? String else { return nil }
            return (a, (t["expires_at"] as? Double) ?? 0)
        }
        let now = Date().timeIntervalSince1970 * 1000
        if let (t, exp) = read(), exp - now > 300_000 { return t }
        _ = try await cli(["projects:list", "--json"])
        guard let (t, _) = read() else { throw FirebaseError.failed("Not signed in to Google.") }
        return t
    }

    func rest(_ method: String, _ url: URL, body: [String: Any]?, project: String,
              lastCheck: (@Sendable () -> String?)? = nil) async throws -> (Int, [String: Any]?) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        req.setValue(project, forHTTPHeaderField: "X-Goog-User-Project")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        // After every await above (the sign-in refresh among them), and with
        // none before the send: the caller's last check.
        if let lastCheck, let problem = lastCheck() {
            log.write("  \(method) \(url.host ?? "") not sent: the last check failed")
            throw FirebaseError.failed(problem)
        }
        let (status, data) = try await transport(req)
        // Only the method, the host and the status are logged.
        log.write("  \(method) \(url.host ?? "") -> \(status)")
        return (status, try? JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func waitForOperation(_ op: [String: Any]?, base: String, project: String) async throws {
        guard var op, op["done"] as? Bool != true, let name = op["name"] as? String else { return }
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let (status, json) = try await rest("GET", URL(string: base + name)!, body: nil, project: project)
            guard status == 200, let j = json else { continue }
            op = j
            if op["done"] as? Bool == true {
                if let e = op["error"] as? [String: Any] { throw FirebaseError.failed((e["message"] as? String) ?? "Operation failed.") }
                return
            }
        }
        throw FirebaseError.failed("Google did not finish in time. Try again.")
    }

    static func apiError(_ what: String, _ status: Int, _ json: [String: Any]?) -> String {
        let m = ((json?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
        return "\(what) failed: \(Log.redact(m).prefix(300))"
    }
}

final class DataBox: @unchecked Sendable { var data = Data() }

/// Reads `firebase login` output, kept whole in memory (prompts, escapes and
/// line endings split across reads are still recognised). It answers the
/// tool's two yes/no questions with "no" (no Gemini, no usage reporting), notes
/// the sign-in URL and the account, and spots the remote-login fallback, which
/// Lifeboat does not use. It reports fixed milestones for the log; the output
/// itself is never logged.
final class LoginMonitor: @unchecked Sendable {
    struct Update {
        var answers: [String] = []
        var url: URL?
        var milestones: [String] = []
        var remoteFallback = false
    }

    private let lock = NSLock()
    private var raw = ""
    private var answeredGemini = false
    private var answeredUsage = false
    private var sentURL = false
    private(set) var email: String?
    private(set) var fellBackToRemote = false

    /// The text so far without terminal formatting, with plain line endings.
    static func normalize(_ s: String) -> String {
        FirebaseCLI.stripANSI(s)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    func feed(_ chunk: String) -> Update {
        lock.withLock {
            raw += chunk
            // Formatting is stripped from the whole text, so an escape split
            // across two reads is still removed.
            let text = LoginMonitor.normalize(raw)
            var u = Update()
            if !answeredGemini, text.contains("Enable Gemini in Firebase features?") {
                answeredGemini = true
                u.answers.append("n\r")
                u.milestones.append("answered the Gemini question with no")
            }
            if !answeredUsage, text.contains("Allow Firebase to collect CLI") {
                answeredUsage = true
                u.answers.append("n\r")
                u.milestones.append("answered the usage-reporting question with no")
            }
            if !fellBackToRemote, text.contains("firebase login <authorizationCode>")
                || text.contains("Take note of your session ID") || text.contains("on any device and follow the instructions") {
                fellBackToRemote = true
                u.remoteFallback = true
                u.milestones.append("the tool offered a remote sign-in instead; stopping it")
            }
            if !sentURL, !fellBackToRemote,
               let r = text.range(of: #"https://accounts\.google\.com/[^\s\u{1B}]+"#, options: .regularExpression),
               text[r.upperBound...].contains("\n") {
                // Only a complete URL (followed by a line break) is used.
                sentURL = true
                u.url = URL(string: String(text[r]))
                u.milestones.append("the sign-in page is ready")
            }
            if email == nil, let r = text.range(of: #"Logged in as [^\s]+"#, options: .regularExpression) {
                email = String(text[r].dropFirst("Logged in as ".count))
                u.milestones.append("signed in")
            }
            return u
        }
    }
}

extension FirebaseCLI {
    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
    }
}

/// URLSession download with progress.
final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: @Sendable (Double) -> Void
    let expected: Int64
    private var continuation: CheckedContinuation<URL, Error>?

    init(progress: @escaping @Sendable (Double) -> Void, expected: Int64) {
        self.progress = progress
        self.expected = expected
    }

    func download(_ url: URL) async throws -> URL {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                continuation = c
                session.downloadTask(with: url).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expected
        progress(min(1, Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file must be moved before this method returns.
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("lifeboat-firebase-\(UUID().uuidString)")
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw FirebaseError.failed("Download failed (HTTP \(http.statusCode)).")
            }
            try FileManager.default.moveItem(at: location, to: keep)
            continuation?.resume(returning: keep)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}

/// Strict reading of Firestore REST answers: only the shapes Google documents
/// are accepted; anything else is "not understood".
enum FirestoreShape {
    static func isTimestamp(_ v: Any?) -> Bool {
        guard let s = v as? String else { return false }
        return s.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?Z$"#, options: .regularExpression) != nil
    }

    static func isBool(_ v: Any) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    static func isNumber(_ v: Any) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) != CFBooleanGetTypeID()
    }

    static func only(_ d: [String: Any], _ keys: Set<String>) -> Bool { Set(d.keys).isSubset(of: keys) }

    /// One Firestore Value: exactly one of the documented kinds, with the
    /// documented JSON type.
    static func isValue(_ v: Any, depth: Int = 0) -> Bool {
        guard depth < 32, let d = v as? [String: Any], d.count == 1, let (k, x) = d.first else { return false }
        switch k {
        case "nullValue": return x is NSNull || (x as? String) == "NULL_VALUE"
        case "booleanValue": return isBool(x)
        case "integerValue":
            return (x as? String)?.range(of: #"^-?[0-9]{1,19}$"#, options: .regularExpression) != nil
        case "doubleValue":
            return isNumber(x) || ["NaN", "Infinity", "-Infinity"].contains(x as? String ?? "")
        case "timestampValue": return isTimestamp(x)
        case "stringValue", "bytesValue", "referenceValue": return x is String
        case "geoPointValue":
            guard let g = x as? [String: Any], only(g, ["latitude", "longitude"]) else { return false }
            return g.values.allSatisfy(isNumber)
        case "arrayValue":
            guard let a = x as? [String: Any], only(a, ["values"]) else { return false }
            guard let raw = a["values"] else { return true }
            guard let list = raw as? [Any] else { return false }
            return list.allSatisfy { isValue($0, depth: depth + 1) }
        case "mapValue":
            guard let m = x as? [String: Any], only(m, ["fields"]) else { return false }
            guard let raw = m["fields"] else { return true }
            return isFields(raw, depth: depth + 1)
        default: return false
        }
    }

    static func isFields(_ v: Any, depth: Int = 0) -> Bool {
        guard let f = v as? [String: Any] else { return false }
        return f.values.allSatisfy { isValue($0, depth: depth) }
    }

    /// A Document: name, fields, createTime, updateTime, nothing else.
    static func isDocument(_ v: Any) -> Bool {
        guard let d = v as? [String: Any], only(d, ["name", "fields", "createTime", "updateTime"]),
              d["name"] is String, isTimestamp(d["createTime"]), isTimestamp(d["updateTime"]) else { return false }
        if let f = d["fields"] { return isFields(f) }
        return true
    }
}
