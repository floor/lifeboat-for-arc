import AppKit
import LifeboatCore
import SwiftUI

struct FlowView: View {
    @ObservedObject var flow: SetupFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch flow.screen {
                case .welcome: WelcomeView(flow: flow)
                case .finished: FinishedView(flow: flow)
                case .failed(let m): EndView(flow: flow, title: "Lifeboat stopped", message: m)
                case .cancelled: EndView(flow: flow, title: "Stopped", message: "Nothing else was changed.")
                default: RunView(flow: flow)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task {
            await flow.startUp()
            if flow.env.autopilot != nil { WelcomeView.autopilotStart(flow) }
        }
    }
}

// MARK: - Welcome: one summary, one Start

struct WelcomeView: View {
    @ObservedObject var flow: SetupFlow
    @State private var email = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var location = DatabaseLocation.defaultFor()

    var emailOK: Bool { email.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil }
    var passwordOK: Bool { password.count >= 8 && password == confirm }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Lifeboat").font(.largeTitle.bold())
                Text("for Arc users").foregroundStyle(.secondary)
            }
            Text("Keeps Arc working after its servers shut down, by connecting it to your own free Firebase project. Lifeboat will:")
            VStack(alignment: .leading, spacing: 4) {
                Text("1. Create your own Firebase project with your Google account, and one Arc account that only you can use.")
                Text("2. Back up your Arc app, spaces, tabs and settings.")
                Text("3. Install genuine Arc 1.167.1 connected to your project, with updates off.")
                Text("4. Sign out of Google when it is done.")
            }
            .font(.callout)
            Text("It asks you to click twice in Google's website along the way, and before it replaces Arc.")
                .font(.callout).foregroundStyle(.secondary)
            if !flow.reminder.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(flow.reminder).font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Button("I Have Done This") { flow.dismissReminder() }
                }
            }
            if !flow.startupNote.isEmpty {
                Text(flow.startupNote).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Form {
                TextField("Email for your Arc account", text: $email)
                    .textContentType(.username)
                SecureField("New password (8 characters or more)", text: $password)
                    .textContentType(.newPassword)
                SecureField("Same password again", text: $confirm)
                Picker("Database location", selection: $location) {
                    ForEach(DatabaseLocation.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            .formStyle(.columns)

            Text("Not affiliated with The Browser Company. Arc is their trademark. Arc no longer gets security updates: use it as a bridge while you choose your next browser.")
                .font(.footnote).foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                Button("Start") { flow.start(email: email, password: password, location: location) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!(emailOK && passwordOK && flow.ready))
            }
        }
    }

    @MainActor static func autopilotStart(_ flow: SetupFlow) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            flow.start(email: "someone@example.com", password: "test-password-123", location: .europe)
        }
    }
}

// MARK: - Running

struct RunView: View {
    @ObservedObject var flow: SetupFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Lifeboat").font(.title.bold())
            VStack(alignment: .leading, spacing: 6) {
                ForEach(SetupFlow.Step.allCases) { s in
                    HStack(spacing: 8) {
                        icon(flow.steps[s] ?? .pending).frame(width: 18)
                        Text(s.title).foregroundStyle((flow.steps[s] ?? .pending) == .pending ? .secondary : .primary)
                    }
                }
            }
            Divider()
            prompt
            Spacer()
            HStack {
                Spacer()
                if flow.cancelAllowed { Button("Cancel") { flow.cancel() } }
            }
        }
    }

    @ViewBuilder func icon(_ s: SetupFlow.StepState) -> some View {
        switch s {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    @ViewBuilder var prompt: some View {
        switch flow.screen {
        case .signInIntro:
            Ask(text: "Your browser will open so you can sign in to Google. Lifeboat uses that sign-in only to set up your own Firebase project, and signs out when it is done.",
                primary: "Continue", action: { flow.choose(.go) })
        case .rosetta:
            Ask(text: "Google's Firebase tool needs Rosetta, Apple's translator for older Mac apps. macOS will ask for your password to install it.",
                primary: "Install Rosetta", action: { flow.choose(.go) })
        case .waitingTerms:
            Waiting(text: "In the Firebase page that opened, accept the Firebase terms (sign in with the same Google account if asked). You can close the page afterwards. Lifeboat continues on its own.",
                    note: flow.waitNote, again: "Open the page again", action: flow.openAgain)
        case .waitingEmailSignIn:
            Waiting(text: "One switch Google lets you turn on only in its website: in the page that opened, click \"Email/Password\", turn on the first switch, and click Save. Lifeboat continues on its own.",
                    note: "", again: "Open the page again", action: flow.openAgain)
        case .quitArc:
            Waiting(text: "Quit Arc to continue. Lifeboat needs Arc closed to back it up or change it.",
                    note: "", again: "Quit Arc", action: flow.quitArcNow)
        case .confirmReplaceArc:
            Ask(text: flow.replacing
                ? "Replace Arc? Lifeboat will replace \(flow.arcAppPath) with genuine Arc 1.167.1 connected to your project \(flow.projectID). Your backup is kept in \(flow.backupPath.isEmpty ? "your home folder" : flow.backupPath)."
                : "Install genuine Arc 1.167.1 connected to your project \(flow.projectID) in \(flow.arcAppPath)?",
                primary: flow.replacing ? "Replace Arc" : "Install Arc", action: { flow.choose(.go) })
        case .appManagement:
            Ask(text: "Lifeboat could not replace Arc, and nothing was changed. The reason given: \(flow.installProblem)\n\nIf macOS blocked it: open System Settings, Privacy & Security, App Management, turn on Lifeboat, then click Try Again.",
                primary: "Try Again", action: { flow.choose(.go) },
                secondary: "Open System Settings", secondaryAction: flow.openAgain)
        case .openArc:
            OpenArcView(flow: flow)
        case .confirmRestore:
            Ask(text: "Bring back your spaces? Lifeboat will replace Arc's sidebar on this Mac with the one from your backup (\(flow.backupCounts), in \(flow.pinnedBackup)), keeping a copy of the current one. Afterwards it reads the sidebar copy in your new database and asks you before deleting anything.",
                primary: "Bring Back My Spaces", action: { flow.choose(.go) },
                secondary: "Not Now", secondaryAction: { flow.choose(.cancel) })
        case .confirmRemoteClear:
            VStack(alignment: .leading, spacing: 12) {
                Text("Your spaces are back on this Mac. Your database also holds \(flow.remoteCount) sidebar documents (sync/sidebar/\(flow.uid)). If they stay, Arc may download them over your restored spaces. Lifeboat cannot tell whether they are only what Arc made since you signed in, or spaces from another device.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("A full copy of these \(flow.remoteCount) documents is saved in:\n\(flow.exportPath)")
                    .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("Delete exactly these \(flow.remoteCount) documents (all or none, and only if unchanged)? Nothing else in your database is touched.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open the Firebase Console", action: flow.openAgain)
                    Button("Delete \(flow.remoteCount) Documents") { flow.choose(.go) }
                    Button("Keep Them") { flow.choose(.cancel) }.keyboardShortcut(.defaultAction)
                }
            }
        case .remoteManual:
            VStack(alignment: .leading, spacing: 12) {
                Text(flow.cloudCheck ?? "").fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text("In the console: if it holds only what Arc made since you signed in (an empty Space 1), delete those documents there, then open Arc. If you are not sure, don't open Arc yet. Deleting in the console cannot be undone.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open the Firebase Console", action: flow.openAgain)
                    Button("Finish") { flow.choose(.go) }.keyboardShortcut(.defaultAction)
                }
            }
        case .openArcAgain:
            Ask(text: "Done. Open Arc again: your spaces should be back, and Arc saves them to your database.",
                primary: "Open Arc and Finish", action: { flow.openArcNow(); flow.choose(.go) })
        default:
            VStack(alignment: .leading, spacing: 8) {
                Text(flow.detail).foregroundStyle(.secondary).lineLimit(3)
                if let p = flow.progress { ProgressView(value: p) }
            }
        }
    }
}

struct Ask: View {
    let text: String
    let primary: String
    let action: () -> Void
    var secondary: String? = nil
    var secondaryAction: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let secondary, let secondaryAction { Button(secondary, action: secondaryAction) }
                Button(primary, action: action).keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct Waiting: View {
    let text: String
    let note: String
    let again: String
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                ProgressView().controlSize(.small)
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
            if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(3) }
            Button(again, action: action)
        }
    }
}

struct OpenArcView: View {
    @ObservedObject var flow: SetupFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Arc is installed. Open Arc and choose **Sign in** (not Create account) with:")
            Text("\(flow.accountEmail)\nand the password you chose in Lifeboat.")
                .font(.body.monospaced()).textSelection(.enabled)
            Text("If macOS asks for access to your keychain, click Allow only if the dialog names \"Arc Safe Storage\".")
                .font(.callout).foregroundStyle(.secondary)
            Button("Open Arc") { flow.openArcNow() }
            Divider()
            Text("Once you are signed in: are your spaces there?")
            HStack {
                Button("No, the Sidebar Is Empty") { flow.choose(.alternate) }
                Button("Yes, Finish") { flow.choose(.go) }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - End

struct FinishedView: View {
    @ObservedObject var flow: SetupFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let check = flow.cloudCheck {
                Text("Spaces back on this Mac").font(.largeTitle.bold())
                Text("Arc is connected to your own project \(flow.projectID).")
                Text("Before you open Arc: check the copy in your database.").font(.headline).foregroundStyle(.orange)
                Text(check).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Open the Firebase Console", action: flow.openAgain)
            } else {
                Text("All set").font(.largeTitle.bold())
                Text("Arc is connected to your own project \(flow.projectID).")
                Text("In Arc, sign in with \(flow.accountEmail) and the password you chose.")
            }
            SignOutNote(flow: flow)
            switch flow.updatesOff {
            case true?: Text("Never accept an Arc update: it would replace this copy. Arc's automatic updates are off.").foregroundStyle(.secondary)
            default: Text("Never accept an Arc update: it would replace this copy.").foregroundStyle(.secondary)
            }
            if !flow.backupPath.isEmpty {
                Text("Your backup: \(flow.backupPath)").font(.callout).textSelection(.enabled)
            }
            Spacer()
            HStack {
                Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([flow.log.file]) }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct EndView: View {
    @ObservedObject var flow: SetupFlow
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.largeTitle.bold())
            Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            SignOutNote(flow: flow)
            if !flow.backupPath.isEmpty {
                Text("Your backup: \(flow.backupPath)").font(.callout).textSelection(.enabled)
            }
            Spacer()
            HStack {
                Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([flow.log.file]) }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// What happened with the Google sign-out, and any notes from the steps.
struct SignOutNote: View {
    @ObservedObject var flow: SetupFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let r = flow.signOutReport {
                Text(flow.signOutMessage).foregroundStyle(r.clean ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if !r.clean { Button("Open Google Account Permissions") { flow.openRevokePage() } }
            }
            if let w = flow.signUpWarning {
                Text(w).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            ForEach(flow.notes, id: \.self) { n in
                Text(n).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
