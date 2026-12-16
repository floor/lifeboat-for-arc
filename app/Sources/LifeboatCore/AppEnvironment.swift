import Foundation

/// Where Lifeboat reads and writes, and whether this is a scratch (test) run.
///
/// Normal use: no LIFEBOAT_* variable is set; the real Arc, the real home
/// folder and the real Firebase CLI are used, and every LIFEBOAT_* variable is
/// removed from the script's environment.
///
/// Scratch use (tests only): the same overrides as tests/run.sh, plus
/// LIFEBOAT_FAKE_FIREBASE=1 and LIFEBOAT_SCRATCH_ROOT. Scratch use fails closed:
/// every path must resolve inside the scratch root, "Arc" must be the fake
/// process, and the fake Firebase layer is mandatory. Mixing scratch paths with
/// the real Firebase layer, or the fake Firebase layer with real paths, is refused.
public struct AppEnvironment: Sendable {
    public let scratch: Bool
    public let home: URL
    public let logDir: URL
    public let supportDir: URL
    public let scriptURL: URL
    public let arcAppPath: String
    public let arcProcessName: String
    /// Environment for the lifeboat script.
    public let scriptEnvironment: [String: String]
    /// Set in scratch use only.
    public let fakeFirebaseLog: URL?
    public let fakeFirebaseMode: String
    public let autopilot: String?
    public let autopilotResult: URL?

    public static let appName = "Lifeboat"
    public static let arcBundleID = "company.thebrowser.Browser"
    static let toolPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    public enum Problem: Error, CustomStringConvertible {
        case unsafe(String)
        public var description: String {
            switch self { case .unsafe(let s): return "Refusing to start (test settings): \(s)" }
        }
    }

    static let scratchKeys = ["LIFEBOAT_APP", "LIFEBOAT_DATA", "LIFEBOAT_PREFS_DOMAIN", "LIFEBOAT_PROCESS",
                              "LIFEBOAT_TRASH_DIR", "LIFEBOAT_SCRATCH_ROOT", "LIFEBOAT_FAKE_FIREBASE",
                              "LIFEBOAT_FAKE_FIREBASE_LOG", "LIFEBOAT_FAKE_FIREBASE_MODE", "LIFEBOAT_AUTOPILOT",
                              "LIFEBOAT_AUTOPILOT_RESULT", "LIFEBOAT_SCRIPT", "LIFEBOAT_RELEASE_ZIP"]

    public static func load(_ env: [String: String] = ProcessInfo.processInfo.environment,
                            bundledScript: URL?) throws -> AppEnvironment {
        let anyScratch = scratchKeys.contains { env[$0] != nil }
        if !anyScratch {
            return try real(env, bundledScript: bundledScript)
        }
        return try scratch(env, bundledScript: bundledScript)
    }

    static func real(_ env: [String: String], bundledScript: URL?) throws -> AppEnvironment {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard let script = bundledScript else { throw Problem.unsafe("the lifeboat script is missing from the app") }
        var child = env.filter { !$0.key.hasPrefix("LIFEBOAT_") }
        child["PATH"] = toolPath
        child["HOME"] = home.path
        child["LIFEBOAT_EVENTS"] = "1"
        return AppEnvironment(
            scratch: false, home: home,
            logDir: home.appendingPathComponent("Library/Logs/\(appName)", isDirectory: true),
            supportDir: home.appendingPathComponent("Library/Application Support/\(appName)", isDirectory: true),
            scriptURL: script, arcAppPath: "/Applications/Arc.app", arcProcessName: "Arc",
            scriptEnvironment: child, fakeFirebaseLog: nil, fakeFirebaseMode: "normal",
            autopilot: nil, autopilotResult: nil)
    }

    static func scratch(_ env: [String: String], bundledScript: URL?) throws -> AppEnvironment {
        guard env["LIFEBOAT_FAKE_FIREBASE"] == "1" else {
            throw Problem.unsafe("LIFEBOAT_* overrides need LIFEBOAT_FAKE_FIREBASE=1 (never the real Firebase with test paths)")
        }
        guard let rootRaw = env["LIFEBOAT_SCRATCH_ROOT"], !rootRaw.isEmpty else {
            throw Problem.unsafe("LIFEBOAT_SCRATCH_ROOT is not set")
        }
        let root = try ScratchGuard.resolveRoot(rootRaw)
        let g = ScratchGuard(root: root)
        let required = ["HOME", "TMPDIR", "LIFEBOAT_APP", "LIFEBOAT_DATA", "LIFEBOAT_TRASH_DIR", "LIFEBOAT_FAKE_FIREBASE_LOG"]
        for key in required {
            guard let v = env[key], !v.isEmpty else { throw Problem.unsafe("\(key) is not set") }
            try g.check(v, key)
        }
        guard let prefs = env["LIFEBOAT_PREFS_DOMAIN"], prefs.hasPrefix("/") else {
            throw Problem.unsafe("LIFEBOAT_PREFS_DOMAIN must be a scratch path")
        }
        try g.check(prefs + ".plist", "LIFEBOAT_PREFS_DOMAIN")
        guard let proc = env["LIFEBOAT_PROCESS"], proc.hasPrefix("LbFake") else {
            throw Problem.unsafe("LIFEBOAT_PROCESS must be the fake process")
        }
        if let r = env["LIFEBOAT_AUTOPILOT_RESULT"] { try g.check(r, "LIFEBOAT_AUTOPILOT_RESULT") }
        // No downloads in test runs: the Arc release must be a local file.
        guard let zip = env["LIFEBOAT_RELEASE_ZIP"], zip.hasPrefix("/"),
              FileManager.default.fileExists(atPath: zip) else {
            throw Problem.unsafe("LIFEBOAT_RELEASE_ZIP must name a local copy of the Arc release")
        }
        var scriptURL = bundledScript
        if let s = env["LIFEBOAT_SCRIPT"] {
            // A replacement script (unit tests) must sit inside the scratch folder.
            try g.check(s, "LIFEBOAT_SCRIPT")
            scriptURL = URL(fileURLWithPath: s)
        }
        guard let script = scriptURL else { throw Problem.unsafe("no lifeboat script") }

        let home = URL(fileURLWithPath: env["HOME"]!, isDirectory: true)
        var child = env.filter { !["LIFEBOAT_SCRATCH_ROOT", "LIFEBOAT_FAKE_FIREBASE", "LIFEBOAT_FAKE_FIREBASE_LOG",
                                   "LIFEBOAT_FAKE_FIREBASE_MODE", "LIFEBOAT_AUTOPILOT", "LIFEBOAT_AUTOPILOT_RESULT",
                                   "LIFEBOAT_SCRIPT"].contains($0.key) }
        child["PATH"] = toolPath
        child["LIFEBOAT_EVENTS"] = "1"
        return AppEnvironment(
            scratch: true, home: home,
            logDir: home.appendingPathComponent("Library/Logs/\(appName)", isDirectory: true),
            supportDir: home.appendingPathComponent("Library/Application Support/\(appName)", isDirectory: true),
            scriptURL: script, arcAppPath: env["LIFEBOAT_APP"]!, arcProcessName: proc,
            scriptEnvironment: child,
            fakeFirebaseLog: URL(fileURLWithPath: env["LIFEBOAT_FAKE_FIREBASE_LOG"]!),
            fakeFirebaseMode: env["LIFEBOAT_FAKE_FIREBASE_MODE"] ?? "normal",
            autopilot: env["LIFEBOAT_AUTOPILOT"],
            autopilotResult: env["LIFEBOAT_AUTOPILOT_RESULT"].map { URL(fileURLWithPath: $0) })
    }
}

/// The same rules as tests/lib.sh: a path must be absolute, have no . or ..
/// parts, not end in a symlink, and resolve (deepest existing folder, symlinks
/// followed) to somewhere inside the scratch root.
public struct ScratchGuard: Sendable {
    public let root: String

    public init(root: String) { self.root = root }

    public static func realPath(_ p: String) -> String? {
        guard let r = realpath(p, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    public static func resolveRoot(_ raw: String) throws -> String {
        guard raw.hasPrefix("/"), let r = realPath(raw), r != "/" else {
            throw AppEnvironment.Problem.unsafe("LIFEBOAT_SCRATCH_ROOT is not an existing absolute folder")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: r, isDirectory: &isDir), isDir.boolValue else {
            throw AppEnvironment.Problem.unsafe("LIFEBOAT_SCRATCH_ROOT is not a folder")
        }
        guard (r as NSString).lastPathComponent.hasPrefix("lifeboat-") else {
            throw AppEnvironment.Problem.unsafe("LIFEBOAT_SCRATCH_ROOT is not a lifeboat scratch folder")
        }
        return r
    }

    public func check(_ p: String, _ what: String) throws {
        guard p.hasPrefix("/") else { throw AppEnvironment.Problem.unsafe("\(what) is not an absolute path") }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true)
        if parts.contains(where: { $0 == "." || $0 == ".." }) {
            throw AppEnvironment.Problem.unsafe("\(what) has . or .. parts")
        }
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: p)) != nil {
            throw AppEnvironment.Problem.unsafe("\(what) is a symlink")
        }
        var dir = p
        var tail = ""
        var isDir: ObjCBool = false
        while !(fm.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue) {
            tail = "/" + (dir as NSString).lastPathComponent + tail
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { break }
            dir = parent
        }
        guard let resolved = ScratchGuard.realPath(dir) else {
            throw AppEnvironment.Problem.unsafe("\(what) cannot be resolved")
        }
        let full = (resolved == "/" ? "" : resolved) + tail
        guard full.hasPrefix(root + "/") else {
            throw AppEnvironment.Problem.unsafe("\(what) is outside the scratch folder: \(p)")
        }
    }
}
