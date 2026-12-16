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

    var binary: URL { root.appendingPathComponent("bin/firebase") }
    var cliHome: URL { root.appendingPathComponent("home", isDirectory: true) }
    var work: URL { root.appendingPathComponent("work", isDirectory: true) }
    var configstore: URL { cliHome.appendingPathComponent(".config/configstore/firebase-tools.json") }

    private let lock = NSLock()
    private var current: PTYProcess?
    private var verifiedStamp: FileStamp?

    public init(supportDir: URL, log: Log,
                pinSHA256: String = FirebaseCLI.sha256, pinSize: Int64 = FirebaseCLI.size,
                download: (@Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> URL)? = nil,
                willLaunch: @escaping @Sendable ([String]) -> Void = { _ in }) {
        self.root = supportDir.appendingPathComponent("firebase", isDirectory: true)
        self.log = log
        self.pinSHA256 = pinSHA256
        self.pinSize = pinSize
        self.download = download ?? { url, progress in
            try await Downloader(progress: progress, expected: FirebaseCLI.size).download(url)
        }
        self.willLaunch = willLaunch
    }

    // MARK: - Tools

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: cliHome, withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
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
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        guard isVerified() else { throw FirebaseError.failed("Google's Firebase tool could not be checked after download.") }
        log.write("Firebase CLI verified (size and SHA-256)")
    }

    struct FileStamp: Equatable { let size: Int64; let modified: Date; let inode: UInt64 }

    func stamp(_ url: URL) -> FileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              (a[.type] as? FileAttributeType) == .typeRegular,
              let size = (a[.size] as? NSNumber)?.int64Value,
              let mod = a[.modificationDate] as? Date,
              let ino = (a[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
        return FileStamp(size: size, modified: mod, inode: ino)
    }

    /// The file on disk matches the pin. Hashed again whenever the file changed.
    func isVerified() -> Bool {
        guard let s = stamp(binary) else { return false }
        if lock.withLock({ verifiedStamp }) == s { return true }
        guard (try? FirebaseCLI.verify(binary, sha256: pinSHA256, size: pinSize)) == true else { return false }
        lock.withLock { verifiedStamp = s }
        return true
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

    struct Output { let code: Int32; let stdout: String; let stderr: String }

    /// Runs the CLI, only if verified. Logged: the command and the exit status;
    /// the output stays in memory.
    func cli(_ args: [String], directory: URL? = nil) async throws -> Output {
        try requireVerified()
        log.write("$ firebase \(args.first ?? "")")
        willLaunch(args)
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        p.environment = cliEnvironment
        p.currentDirectoryURL = directory ?? work
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let outData = DataBox(), errData = DataBox()
        let g = DispatchGroup()
        for (pipe, box) in [(out, outData), (err, errData)] {
            g.enter()
            DispatchQueue.global().async {
                box.data = pipe.fileHandleForReading.readDataToEndOfFile()
                g.leave()
            }
        }
        let code: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
                p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
                do {
                    try p.run()
                } catch {
                    p.terminationHandler = nil
                    c.resume(returning: 127)
                }
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            g.notify(queue: .global()) { c.resume() }
        }
        log.write("  (exit \(code))")
        if Task.isCancelled { throw FirebaseError.cancelled }
        return Output(code: code, stdout: String(decoding: outData.data, as: UTF8.self),
                      stderr: String(decoding: errData.data, as: UTF8.self))
    }

    /// Runs with --json; returns "result" or throws with the CLI's error text
    /// (which is logged, masked).
    func cliJSON(_ args: [String], directory: URL? = nil) async throws -> Any? {
        let o = try await cli(args + ["--json"], directory: directory)
        let obj = o.stdout.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        if o.code == 0, obj?["status"] as? String == "success" { return obj?["result"] }
        let raw = (obj?["error"] as? String) ?? "The Firebase tool stopped (exit \(o.code))."
        let msg = String(Log.redact(raw).prefix(400))
        log.write("  error: \(msg)")
        throw FirebaseError.failed(msg)
    }

    // MARK: - Sign-in

    public func signIn(onURL: @escaping @Sendable (URL) -> Void) async throws -> String {
        try requireVerified()
        log.write("Google sign-in: starting the Firebase tool's browser sign-in")
        willLaunch(["login"])
        let pty = PTYProcess(executable: binary, arguments: ["login"], environment: cliEnvironment, directory: work)
        lock.withLock { current = pty }
        defer { lock.withLock { current = nil } }
        let monitor = LoginMonitor()
        let log = self.log
        let code = try await pty.run { chunk in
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
            let email = (json?["signIn"] as? [String: Any])?["email"] as? [String: Any]
            let on = email?["enabled"] as? Bool == true && email?["passwordRequired"] as? Bool != false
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

    static let maxDocuments = 1000

    func sidebarPrefix(_ projectID: String, _ uid: String) -> String {
        "projects/\(projectID)/databases/(default)/documents/sync/sidebar/\(uid)"
    }

    public func listSidebarCopy(projectID: String, uid: String) async throws -> RemoteListing {
        guard Firebase.isValidUID(uid) else { throw FirebaseError.failed("Unexpected account UID.") }
        let prefix = sidebarPrefix(projectID, uid)
        var docs: [RemoteDocument] = []
        var token: String?
        repeat {
            var c = URLComponents(string: "https://firestore.googleapis.com/v1/\(prefix)")!
            c.queryItems = [URLQueryItem(name: "pageSize", value: "300"), URLQueryItem(name: "showMissing", value: "true")]
                + (token.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? [])
            let (status, json) = try await rest("GET", c.url!, body: nil, project: projectID)
            guard status == 200 else { throw FirebaseError.failed(FirebaseCLI.apiError("Listing the sidebar in your database", status, json)) }
            for d in (json?["documents"] as? [[String: Any]]) ?? [] {
                guard let name = d["name"] as? String, name.hasPrefix(prefix + "/"),
                      !name.dropFirst(prefix.count + 1).contains("/") else {
                    return RemoteListing(documents: [], uncertain: "The database answered with a document outside sync/sidebar/<UID>.")
                }
                guard let updated = d["updateTime"] as? String else {
                    // showMissing: a "missing" document only holds nested data.
                    return RemoteListing(documents: [], uncertain: "A document there holds nested data.")
                }
                docs.append(RemoteDocument(name: name, updateTime: updated))
            }
            if docs.count > FirebaseCLI.maxDocuments {
                return RemoteListing(documents: [], uncertain: "There are more than \(FirebaseCLI.maxDocuments) documents.")
            }
            token = json?["nextPageToken"] as? String
        } while token != nil
        for d in docs {
            let url = URL(string: "https://firestore.googleapis.com/v1/\(d.name):listCollectionIds")!
            let (status, json) = try await rest("POST", url, body: ["pageSize": 1], project: projectID)
            guard status == 200 else { throw FirebaseError.failed(FirebaseCLI.apiError("Checking a document", status, json)) }
            if let ids = json?["collectionIds"] as? [String], !ids.isEmpty {
                return RemoteListing(documents: [], uncertain: "A document there holds nested data.")
            }
        }
        return RemoteListing(documents: docs, uncertain: nil)
    }

    public func deleteSidebarDocuments(projectID: String, uid: String, documents: [RemoteDocument]) async throws {
        let prefix = sidebarPrefix(projectID, uid)
        for d in documents {
            guard Firebase.isValidUID(uid), d.name.hasPrefix(prefix + "/"), !d.name.dropFirst(prefix.count + 1).contains("/") else {
                throw FirebaseError.failed("Refusing to delete a document outside sync/sidebar/<UID>.")
            }
        }
        var deleted = 0
        for d in documents {
            var c = URLComponents(string: "https://firestore.googleapis.com/v1/\(d.name)")!
            // Only if unchanged since it was listed and shown to the user.
            c.queryItems = [URLQueryItem(name: "currentDocument.updateTime", value: d.updateTime)]
            let (status, json) = try await rest("DELETE", c.url!, body: nil, project: projectID)
            guard status == 200 else {
                throw FirebaseError.failed(FirebaseCLI.apiError("Deleting document \(deleted + 1) of \(documents.count) (it may have changed since it was listed; nothing after it was deleted)", status, json))
            }
            deleted += 1
        }
        log.write("Deleted \(deleted) listed documents in sync/sidebar/<UID>")
    }

    // MARK: - Sign-out

    public var hasStoredSignIn: Bool { FileManager.default.fileExists(atPath: configstore.path) }

    public func signOut() async -> SignOutReport {
        lock.withLock { current }?.terminate()
        guard hasStoredSignIn else {
            log.write("Sign-out: no stored sign-in")
            return SignOutReport(tool: .notNeeded, localRemoved: true)
        }
        var tool: SignOutReport.Tool
        if isVerified() {
            do {
                let o = try await cli(["logout", "--non-interactive"])
                tool = o.code == 0 ? .signedOut : .failed("The Firebase tool could not sign out (exit \(o.code)).")
            } catch {
                tool = .failed("The Firebase tool could not sign out.")
            }
        } else {
            tool = .skippedUnverified
            log.write("Sign-out: the Firebase tool is not verified, so it was not run")
        }
        let removed = forgetLocal()
        log.write("Sign-out: tool \(tool), stored sign-in removed: \(removed)")
        return SignOutReport(tool: tool, localRemoved: removed)
    }

    public func forgetStoredSignInNow() { _ = forgetLocal() }

    /// Removes the stored sign-in and the tool's debug logs; true when the
    /// sign-in file is gone afterwards.
    func forgetLocal() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: configstore.path) { try? fm.removeItem(at: configstore) }
        if let items = try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            for i in items where i.lastPathComponent.hasSuffix(".log") || i.lastPathComponent.hasPrefix("rules-") {
                try? fm.removeItem(at: i)
            }
        }
        return !fm.fileExists(atPath: configstore.path)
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

    func rest(_ method: String, _ url: URL, body: [String: Any]?, project: String) async throws -> (Int, [String: Any]?) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        req.setValue(project, forHTTPHeaderField: "X-Goog-User-Project")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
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

/// Reads `firebase login` output, kept whole in memory (prompts split across
/// reads are still recognised). It answers the tool's two yes/no questions
/// with "no" (no Gemini, no usage reporting), notes the sign-in URL and the
/// account, and spots the remote-login fallback, which Lifeboat does not use.
/// It reports fixed milestones for the log; the output itself is never logged.
final class LoginMonitor: @unchecked Sendable {
    struct Update {
        var answers: [String] = []
        var url: URL?
        var milestones: [String] = []
        var remoteFallback = false
    }

    private let lock = NSLock()
    private var text = ""
    private var answeredGemini = false
    private var answeredUsage = false
    private var sentURL = false
    private(set) var email: String?
    private(set) var fellBackToRemote = false

    func feed(_ chunk: String) -> Update {
        lock.withLock {
            text += FirebaseCLI.stripANSI(chunk)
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
            if !sentURL, let r = text.range(of: #"https://accounts\.google\.com/[^\s]+"#, options: .regularExpression) {
                // Only use a URL that is complete (followed by a line break).
                if text[r.upperBound...].contains("\n") {
                    sentURL = true
                    u.url = URL(string: String(text[r]))
                    u.milestones.append("the sign-in page is ready")
                }
            }
            if !fellBackToRemote, text.contains("firebase login <authorizationCode>")
                || text.contains("Take note of your session ID") || text.contains("on any device and follow the instructions") {
                fellBackToRemote = true
                u.remoteFallback = true
                u.milestones.append("the tool offered a remote sign-in instead; stopping it")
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
