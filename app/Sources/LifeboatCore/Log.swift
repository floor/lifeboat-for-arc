import Foundation

/// A plain-text log in ~/Library/Logs/Lifeboat/. Nothing secret is written:
/// passwords never reach it, and anything that looks like a token or an
/// authorization code is masked before writing.
public final class Log: @unchecked Sendable {
    public let file: URL
    private let queue = DispatchQueue(label: "lifeboat.log")

    public init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        file = directory.appendingPathComponent("lifeboat-\(f.string(from: Date())).log")
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }

    public func write(_ line: String) {
        let text = Log.redact(line)
        let stamp = ISO8601DateFormatter().string(from: Date())
        queue.async { [file] in
            guard let h = try? FileHandle(forWritingTo: file) else { return }
            defer { try? h.close() }
            h.seekToEndOfFile()
            h.write(Data("\(stamp) \(text)\n".utf8))
        }
    }

    /// Waits until everything queued is on disk.
    public func flush() { queue.sync {} }

    static let patterns: [(String, String)] = [
        (#"ya29\.[A-Za-z0-9._\-]+"#, "ya29.[hidden]"),
        (#"1//[A-Za-z0-9._\-]+"#, "1//[hidden]"),
        (#"(?i)bearer\s+[A-Za-z0-9._\-]+"#, "Bearer [hidden]"),
        (#"(?i)"(access_token|refresh_token|id_token|password|code_verifier|idToken|refreshToken)"\s*:\s*"[^"]*""#, "\"$1\":\"[hidden]\""),
        (#"(?i)([?&](code|state|token|code_challenge|session|session_id|sessionid|attestation|attest|login_hint|auth_code|authorizationcode|key|access_token|id_token)=)[^&\s"]+"#, "$1[hidden]"),
        // Session IDs and codes printed on their own ("session ID: …").
        (#"(?i)((session|authorization)[ _-]?(id|code)\W{0,3}\s*)[A-Za-z0-9._~\-/+=]{6,}"#, "$1[hidden]"),
        // A code passed to the sign-in command.
        (#"(?i)((?:firebase login|--authorization-code)\s+)(?!--)[^\s]+"#, "$1[hidden]"),
        // Anything long and token-like that is not a path, a URL or a hash we print ourselves.
        (#"(?<![/\w.:-])(?=[A-Za-z0-9_\-]*[0-9])(?=[A-Za-z0-9_\-]*[A-Za-z])[A-Za-z0-9_\-]{32,}(?![/\w])"#, "[hidden]"),
    ]

    public static func redact(_ s: String) -> String {
        var out = s
        for (p, r) in patterns {
            out = out.replacingOccurrences(of: p, with: r, options: .regularExpression)
        }
        return out
    }
}
