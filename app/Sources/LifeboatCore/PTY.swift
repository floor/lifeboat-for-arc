import Foundation
import Darwin

/// Runs a command on a pseudo-terminal, so a command that insists on a terminal
/// (`firebase login`) runs as if typed in Terminal. Output goes to `onOutput`;
/// `send` types into it.
public final class PTYProcess: @unchecked Sendable {
    private let process = Process()
    private var master: Int32 = -1

    public init(executable: URL, arguments: [String], environment: [String: String], directory: URL) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
    }

    /// Starts the command and returns its exit status when it ends.
    public func run(onOutput: @escaping @Sendable (String) -> Void) async throws -> Int32 {
        let m = posix_openpt(O_RDWR | O_NOCTTY)
        guard m >= 0, grantpt(m) == 0, unlockpt(m) == 0, let name = ptsname(m) else {
            throw FirebaseError.failed("Could not open a terminal for the Firebase sign-in.")
        }
        let s = open(name, O_RDWR | O_NOCTTY)
        guard s >= 0 else {
            close(m)
            throw FirebaseError.failed("Could not open a terminal for the Firebase sign-in.")
        }
        master = m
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
        let code: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
                p.terminationHandler = { proc in c.resume(returning: proc.terminationStatus) }
                do {
                    try p.run()
                    try? slaveHandle.close()
                } catch {
                    try? slaveHandle.close()
                    p.terminationHandler = nil
                    c.resume(returning: 127)
                }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { _ = readDone.wait(timeout: .now() + 2); c.resume() }
        }
        close(m)
        master = -1
        return code
    }

    public func send(_ text: String) {
        guard master >= 0 else { return }
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
    }

    public func terminate() { if process.isRunning { process.terminate() } }
}
