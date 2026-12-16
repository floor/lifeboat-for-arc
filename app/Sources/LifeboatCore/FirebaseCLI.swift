import Foundation
import CryptoKit

/// The real FirebaseService: Google's official Firebase CLI (standalone binary,
/// pinned version and SHA-256) plus a few Google REST calls made with the CLI's
/// own sign-in. The CLI runs with its own private HOME inside Lifeboat's support
/// folder, so its sign-in never mixes with a Firebase CLI the user may have.
/// Tokens are only ever read in memory, never logged or copied.
///
/// UNTESTED against Google: tests use FakeFirebase. See README.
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
    var binary: URL { root.appendingPathComponent("bin/firebase") }
    var cliHome: URL { root.appendingPathComponent("home", isDirectory: true) }
    var work: URL { root.appendingPathComponent("work", isDirectory: true) }
    var configstore: URL { cliHome.appendingPathComponent(".config/configstore/firebase-tools.json") }

    private let lock = NSLock()
    private var current: PTYProcess?

    public init(supportDir: URL, log: Log) {
        self.root = supportDir.appendingPathComponent("firebase", isDirectory: true)
        self.log = log
    }

    // MARK: - Tools

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        if FirebaseCLI.needsRosetta() { throw FirebaseError.rosettaNeeded }
        if FileManager.default.fileExists(atPath: binary.path), (try? FirebaseCLI.verify(binary)) == true {
            log.write("Firebase CLI \(FirebaseCLI.version) already present and verified")
            progress(1)
            return
        }
        log.write("Downloading the Firebase CLI \(FirebaseCLI.version) from \(FirebaseCLI.downloadURL)")
        let tmp = try await Downloader(progress: progress, expected: FirebaseCLI.size).download(FirebaseCLI.downloadURL)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard try FirebaseCLI.verify(tmp) else {
            throw FirebaseError.failed("The Firebase tool did not match its published checksum, so it was not used.")
        }
        try? FileManager.default.removeItem(at: binary)
        try FileManager.default.moveItem(at: tmp, to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        log.write("Firebase CLI verified (size and SHA-256)")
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

    /// Runs the CLI. `quiet` keeps its output out of the log (config files).
    func cli(_ args: [String], directory: URL? = nil, quiet: Bool = false) async throws -> Output {
        log.write("$ firebase \(args.joined(separator: " "))")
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
        if Task.isCancelled { throw FirebaseError.cancelled }
        let o = Output(code: code, stdout: String(decoding: outData.data, as: UTF8.self),
                       stderr: String(decoding: errData.data, as: UTF8.self))
        log.write("  (exit \(code))" + (quiet ? "" : " " + FirebaseCLI.short(o.stdout + o.stderr)))
        return o
    }

    static func short(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > 600 ? String(one.prefix(600)) + "…" : one
    }

    /// Runs with --json; returns "result" or throws with the CLI's error text.
    func cliJSON(_ args: [String], directory: URL? = nil) async throws -> Any? {
        let o = try await cli(args + ["--json"], directory: directory)
        let obj = o.stdout.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        if o.code == 0, obj?["status"] as? String == "success" { return obj?["result"] }
        let msg = (obj?["error"] as? String) ?? FirebaseCLI.short(o.stderr.isEmpty ? o.stdout : o.stderr)
        throw FirebaseError.failed(msg.isEmpty ? "The Firebase tool stopped (exit \(o.code))." : msg)
    }

    // MARK: - Sign-in

    public func signIn(onURL: @escaping @Sendable (URL) -> Void) async throws -> String {
        let pty = PTYProcess(executable: binary, arguments: ["login"], environment: cliEnvironment, directory: work)
        lock.withLock { current = pty }
        defer { lock.withLock { current = nil } }
        let state = LoginState()
        let log = self.log
        let code = try await pty.run { chunk in
            let text = FirebaseCLI.stripANSI(chunk)
            let (answers, url) = state.feed(text)
            for a in answers { pty.send(a) }
            if let url { onURL(url) }
            for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                log.write("  login: \(line)")
            }
        }
        if Task.isCancelled { throw FirebaseError.cancelled }
        guard code == 0, let email = state.email else {
            throw FirebaseError.failed("The Google sign-in did not finish.")
        }
        return email
    }

    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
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
                               "--non-interactive"], quiet: true)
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

    public func emailSignInEnabled(projectID: String) async throws -> Bool {
        let url = URL(string: "https://identitytoolkit.googleapis.com/admin/v2/projects/\(projectID)/config")!
        let (status, json) = try await rest("GET", url, body: nil, project: projectID)
        guard status == 200, let email = ((json?["signIn"] as? [String: Any])?["email"] as? [String: Any]) else { return false }
        return email["enabled"] as? Bool == true && email["passwordRequired"] as? Bool != false
    }

    public func createAccount(projectID: String, email: String, password: String) async throws -> String {
        let url = URL(string: "https://identitytoolkit.googleapis.com/v1/projects/\(projectID)/accounts")!
        let (status, json) = try await rest("POST", url, body: ["email": email, "password": password], project: projectID)
        guard status == 200, let uid = json?["localId"] as? String, Firebase.isValidUID(uid) else {
            throw FirebaseError.failed(FirebaseCLI.apiError("Creating your account", status, json))
        }
        return uid
    }

    public func disableSignUp(projectID: String) async throws {
        let url = URL(string: "https://identitytoolkit.googleapis.com/admin/v2/projects/\(projectID)/config?updateMask=client.permissions.disabledUserSignup")!
        let body: [String: Any] = ["client": ["permissions": ["disabledUserSignup": true]]]
        let (status, json) = try await rest("PATCH", url, body: body, project: projectID)
        guard status == 200 else { throw FirebaseError.failed(FirebaseCLI.apiError("Turning off sign-ups", status, json)) }
        let check = URL(string: "https://identitytoolkit.googleapis.com/admin/v2/projects/\(projectID)/config")!
        let (s2, j2) = try await rest("GET", check, body: nil, project: projectID)
        let off = ((j2?["client"] as? [String: Any])?["permissions"] as? [String: Any])?["disabledUserSignup"] as? Bool
        guard s2 == 200, off == true else { throw FirebaseError.failed("Sign-ups did not read back as off.") }
    }

    public func deployRules(projectID: String, rules: String) async throws {
        let dir = work.appendingPathComponent("rules-\(projectID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{ "firestore": { "rules": "firestore.rules" } }"#.utf8).write(to: dir.appendingPathComponent("firebase.json"))
        try Data(rules.utf8).write(to: dir.appendingPathComponent("firestore.rules"))
        _ = try await cliJSON(["deploy", "--only", "firestore:rules", "--project", projectID, "--non-interactive"], directory: dir)
    }

    public func clearSidebarCopy(projectID: String, uid: String) async throws {
        guard Firebase.isValidUID(uid) else { throw FirebaseError.failed("Unexpected account UID.") }
        _ = try await cliJSON(["firestore:delete", "sync/sidebar/\(uid)", "--recursive", "--force",
                               "--project", projectID, "--non-interactive"])
    }

    public func signOut() async {
        let p = lock.withLock { current }
        p?.terminate()
        if FileManager.default.fileExists(atPath: binary.path), FileManager.default.fileExists(atPath: configstore.path) {
            _ = try? await cli(["logout", "--non-interactive"])
        }
        // Forget everything the CLI kept: tokens, account, debug logs.
        try? FileManager.default.removeItem(at: configstore)
        if let items = try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            for i in items where i.lastPathComponent.hasSuffix(".log") || i.lastPathComponent.hasPrefix("rules-") {
                try? FileManager.default.removeItem(at: i)
            }
        }
        log.write("Signed out of Google; the Firebase tool's sign-in was removed.")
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
        _ = try await cli(["projects:list", "--json"], quiet: true)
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
        // Only the method, the address without query, and the status are logged.
        log.write("  \(method) \(url.host ?? "")\(url.path) -> \(status)")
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
        return "\(what) failed: \(m)"
    }
}

final class DataBox: @unchecked Sendable { var data = Data() }

/// Reads `firebase login` output: answers its two yes/no questions with "no"
/// (no Gemini, no usage reporting), notes the sign-in URL and the account.
final class LoginState: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var answeredGemini = false
    private var answeredUsage = false
    private var sentURL = false
    private(set) var email: String?

    func feed(_ chunk: String) -> ([String], URL?) {
        lock.lock(); defer { lock.unlock() }
        text += chunk
        var answers: [String] = []
        if !answeredGemini, text.contains("Enable Gemini in Firebase features?") {
            answeredGemini = true
            answers.append("n\r")
        }
        if !answeredUsage, text.contains("Allow Firebase to collect CLI") {
            answeredUsage = true
            answers.append("n\r")
        }
        var url: URL?
        if !sentURL, let r = text.range(of: #"https://accounts\.google\.com/[^\s]+"#, options: .regularExpression) {
            sentURL = true
            url = URL(string: String(text[r]))
        }
        if email == nil, let r = text.range(of: #"Logged in as [^\s]+"#, options: .regularExpression) {
            email = String(text[r].dropFirst("Logged in as ".count))
        }
        return (answers, url)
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
