import Darwin
import Foundation

/// Owns one child process from before it starts until it has ended.
///
/// - A stop asked for before the start (a cancellation landing while the tool
///   is being checked or launched) prevents the start: launch and stop are
///   serialised on one lock.
/// - A stop is SIGTERM, then SIGKILL after the grace period if the child is
///   still there. A deadline does the same and is remembered (`timedOut`).
final class ChildGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var stopRequested = false
    private var process: Process?
    private var _timedOut = false
    let grace: Double

    init(grace: Double) { self.grace = grace }

    var timedOut: Bool { lock.withLock { _timedOut } }
    var stopped: Bool { lock.withLock { stopRequested } }

    /// Starts `p` unless a stop was already asked for. false: not started.
    func start(_ p: Process) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopRequested { return false }
        try p.run()
        process = p
        return true
    }

    /// SIGTERM now, SIGKILL after the grace period; also prevents a later start.
    func stop() {
        let p: Process? = lock.withLock {
            stopRequested = true
            return process
        }
        guard let p, p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// The deadline passed: stop, and remember it.
    func expire() {
        let running: Bool = lock.withLock {
            let r = process?.isRunning ?? false
            if r || process == nil { _timedOut = true }
            return r
        }
        if running || process == nil { stop() }
    }
}

/// Collects a pipe's output without blocking a thread forever: a grandchild
/// that keeps the pipe open cannot hold Lifeboat past `finish(within:)`.
final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let ended = DispatchSemaphore(value: 0)
    private let handle: FileHandle

    init(_ pipe: Pipe) {
        handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self else { return }
            if d.isEmpty {
                h.readabilityHandler = nil
                self.ended.signal()
            } else {
                self.lock.withLock { self.data.append(d) }
            }
        }
    }

    /// Waits for the end of the output until `end` at the latest, then stops reading.
    func finish(until end: DispatchTime) -> Data {
        _ = ended.wait(timeout: end)
        handle.readabilityHandler = nil
        try? handle.close()
        return lock.withLock { data }
    }
}
