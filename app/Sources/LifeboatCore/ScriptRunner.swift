import Foundation

/// One "@lifeboat <kind> <text>" line from the script.
public struct ScriptEvent: Equatable, Sendable {
    public enum Kind: String, Sendable { case step, ok, warn, error, result, status }
    public let kind: Kind
    public let text: String

    public static func parse(_ line: String) -> ScriptEvent? {
        guard line.hasPrefix("@lifeboat ") else { return nil }
        let rest = line.dropFirst("@lifeboat ".count)
        let kindText = rest.prefix { $0 != " " }
        guard let kind = Kind(rawValue: String(kindText)) else { return nil }
        let text = rest.dropFirst(kindText.count).drop { $0 == " " }
        return ScriptEvent(kind: kind, text: String(text))
    }

    /// For result and status: "key=value" (the value may contain anything).
    public var keyValue: (String, String)? {
        guard let eq = text.firstIndex(of: "=") else { return nil }
        return (String(text[..<eq]), String(text[text.index(after: eq)...]))
    }
}

public struct ScriptResult: Sendable {
    public let exitCode: Int32
    public let values: [String: String]
    public let errors: [String]
    public let warnings: [String]
    public var succeeded: Bool { exitCode == 0 }
    public var message: String { errors.last ?? "The step stopped (exit \(exitCode))." }
}

/// Runs the bundled lifeboat script with LIFEBOAT_EVENTS=1 and reads its events.
public final class ScriptRunner: @unchecked Sendable {
    let env: AppEnvironment
    let log: Log

    public init(env: AppEnvironment, log: Log) {
        self.env = env
        self.log = log
    }

    public func run(_ args: [String], onEvent: @escaping @Sendable (ScriptEvent) -> Void = { _ in }) async -> ScriptResult {
        log.write("$ lifeboat \(args.joined(separator: " "))")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [env.scriptURL.path] + args
        p.environment = env.scriptEnvironment
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let collector = EventCollector()
        let log = self.log
        let lines = LineSplitter { line in
            log.write("  \(line)")
            if let e = ScriptEvent.parse(line) {
                collector.add(e)
                onEvent(e)
            }
        }
        let readDone = DispatchSemaphore(value: 0)
        let reader = out.fileHandleForReading
        DispatchQueue.global().async {
            while true {
                let d = reader.availableData
                if d.isEmpty { break }
                lines.feed(d)
            }
            lines.finish()
            readDone.signal()
        }
        let code: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
                p.terminationHandler = { proc in c.resume(returning: proc.terminationStatus) }
                do {
                    try p.run()
                    try? out.fileHandleForWriting.close()
                } catch {
                    try? out.fileHandleForWriting.close()
                    log.write("could not start the script: \(error)")
                    p.terminationHandler = nil
                    c.resume(returning: 127)
                }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
        // Wait until everything the script printed has been read.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { readDone.wait(); c.resume() }
        }
        log.write("  (exit \(code))")
        return ScriptResult(exitCode: code, values: collector.values, errors: collector.errors, warnings: collector.warnings)
    }
}

final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String: String] = [:]
    private var _errors: [String] = []
    private var _warnings: [String] = []
    func add(_ e: ScriptEvent) {
        lock.lock(); defer { lock.unlock() }
        switch e.kind {
        case .result, .status:
            if let (k, v) = e.keyValue { _values[k] = v }
        case .error:
            _errors.append(e.text)
        case .warn:
            _warnings.append(e.text)
        default: break
        }
    }
    var values: [String: String] { lock.lock(); defer { lock.unlock() }; return _values }
    var errors: [String] { lock.lock(); defer { lock.unlock() }; return _errors }
    var warnings: [String] { lock.lock(); defer { lock.unlock() }; return _warnings }
}

/// Splits a byte stream into lines.
public final class LineSplitter: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    private let onLine: (String) -> Void

    public init(_ onLine: @escaping (String) -> Void) { self.onLine = onLine }

    public func feed(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            onLine(String(decoding: lineData, as: UTF8.self).replacingOccurrences(of: "\r", with: ""))
        }
    }

    public func finish() {
        lock.lock(); defer { lock.unlock() }
        if !buffer.isEmpty {
            onLine(String(decoding: buffer, as: UTF8.self))
            buffer.removeAll()
        }
    }
}
