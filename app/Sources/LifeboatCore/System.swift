import AppKit
import Foundation

/// What Lifeboat does to the Mac outside the script: is Arc running, quit it,
/// open it, open a web page. In scratch use nothing real is opened or quit.
public protocol SystemActions: AnyObject, Sendable {
    /// true running, false closed, nil the check failed.
    func arcRunning() -> Bool?
    func quitArc()
    func openArc()
    func openURL(_ url: URL)
    func installRosetta() async -> Bool
    func openAppManagementSettings()
}

public final class MacSystem: SystemActions, @unchecked Sendable {
    let processName: String
    let appPath: String
    let scratch: Bool
    let log: Log

    public init(env: AppEnvironment, log: Log) {
        processName = env.arcProcessName
        appPath = env.arcAppPath
        scratch = env.scratch
        self.log = log
    }

    /// Same check as the script: pgrep exit 0 running, 1 closed, else unknown.
    public func arcRunning() -> Bool? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", processName]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        switch p.terminationStatus {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    public func quitArc() {
        if scratch { log.write("(scratch) would quit Arc"); return }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: AppEnvironment.arcBundleID) {
            app.terminate()
        }
    }

    public func openArc() {
        if scratch { log.write("(scratch) would open \(appPath)"); return }
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: .init())
    }

    public func openURL(_ url: URL) {
        if scratch { log.write("(scratch) would open \(url.absoluteString)"); return }
        log.write("open \(url.host ?? "")\(url.path)")
        NSWorkspace.shared.open(url)
    }

    /// Asks for an administrator password (the standard macOS dialog).
    public func installRosetta() async -> Bool {
        if scratch { return false }
        return await MainActor.run {
            let s = NSAppleScript(source: "do shell script \"/usr/sbin/softwareupdate --install-rosetta --agree-to-license\" with administrator privileges")
            var err: NSDictionary?
            _ = s?.executeAndReturnError(&err)
            return err == nil
        }
    }

    public func openAppManagementSettings() {
        openURL(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!)
    }
}
