import Foundation
import Darwin

/// Runs a command on a pseudo-terminal, so a command that insists on a terminal
/// (`firebase login`) runs as if typed in Terminal. Output goes to `onOutput`;
/// `send` types into it. A stop (cancellation, `terminate`) that lands before
/// the start prevents it; a stop is SIGTERM, then SIGKILL after `grace`.
public final class PTYProcess: @unchecked Sendable {
    private let process = Process()
    private let child: ChildGuard
    private let lock = NSLock()
    private var master: Int32 = -1

    public init(executable: URL, arguments: [String], environment: [String: String], directory: URL, grace: Double = 5) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        child = ChildGuard(grace: grace)
    }

    /// Runs `beforeStart` (the last check), starts the command unless it was
    /// stopped first, and returns its exit status when it ends.
    public func run(beforeStart: () throws -> Void = {}, onOutput: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        let child = self.child
        return try await withTaskCancellationHandler {
            if Task.isCancelled || child.stopped { throw FirebaseError.cancelled }
            try beforeStart()
            let m = posix_openpt(O_RDWR | O_NOCTTY)
            guard m >= 0, grantpt(m) == 0, unlockpt(m) == 0, let name = ptsname(m) else {
                if m >= 0 { close(m) }
                throw FirebaseError.failed("Could not open a terminal for the Firebase sign-in.")
            }
            let s = open(name, O_RDWR | O_NOCTTY)
            guard s >= 0 else {
                close(m)
                throw FirebaseError.failed("Could not open a terminal for the Firebase sign-in.")
            }
            lock.withLock { master = m }
            let slaveHandle = FileHandle(fileDescriptor: s, closeOnDealloc: true)
            process.standardInput = slaveHandle
            process.standardOutput = slaveHandle
            process.standardError = slaveHandle

            let readDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(m, &buf, buf.count)
                    if n <= 0 { break }   // EOF, or EIO once the command has ended
                    onOutput(String(decoding: buf[0..<n], as: UTF8.self))
                }
                readDone.signal()
            }
            let p = process
            let code: Int32? = await withCheckedContinuation { (c: CheckedContinuation<Int32?, Never>) in
                p.terminationHandler = { proc in c.resume(returning: proc.terminationStatus) }
                do {
                    if try !child.start(p) {
                        p.terminationHandler = nil
                        c.resume(returning: nil)
                    }
                } catch {
                    p.terminationHandler = nil
                    c.resume(returning: 127)
                }
                try? slaveHandle.close()
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { _ = readDone.wait(timeout: .now() + 2); c.resume() }
            }
            lock.withLock {
                close(m)
                master = -1
            }
            guard let code else { throw FirebaseError.cancelled }
            return code
        } onCancel: {
            child.stop()
        }
    }

    public func send(_ text: String) {
        lock.withLock {
            guard master >= 0 else { return }
            let bytes = Array(text.utf8)
            _ = bytes.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
        }
    }

    /// Stops the command (or prevents its start): SIGTERM, then SIGKILL.
    public func terminate() { child.stop() }
}
