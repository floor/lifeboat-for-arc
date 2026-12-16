# Lifeboat (the Mac app)

A SwiftUI app, built with SwiftPM (`swift build`, Xcode 26 toolchain), macOS 14 or later, universal (arm64 and x86_64). Hardened runtime, no App Sandbox: it must replace `/Applications/Arc.app` and write Arc's data folder. Bundle ID `io.floor.lifeboat-for-arc`.

```
bash app/build.sh                  # ad-hoc signed app in app/build/Lifeboat.app
cd app && swift test               # unit and flow tests (fake Firebase)
LIFEBOAT_RELEASE_ZIP=/path/to/Arc-1.167.1-88217.zip bash tests/app.sh   # the built app end to end on scratch data
```

## How it is put together

- `Sources/LifeboatCore/SetupFlow.swift`: the whole run as one sequence of steps and screens. One summary and Start at the beginning; one sentence before the Google sign-in; confirmations before replacing Arc and before replacing the sidebar; sign-out at the end, also on cancel, on failure, and when the app is quit or its window closed (quitting asks to confirm while a step runs, and waits while Arc is being replaced). Sign-out and cleanup run on their own, so cancelling or quitting cannot interrupt them, and a quit waits for them. The end screens say what happened in the Google account and what is left on this Mac, separately; anything left to do is shown before quitting and again at the next start. At each start, before Start is offered, a sign-in left by an earlier run is signed out and the tool's files are removed.
- The Arc side is the reviewed `lifeboat` script, bundled in `Contents/Resources/lifeboat` and run with `LIFEBOAT_EVENTS=1`, which adds machine-readable `@lifeboat` lines (`ScriptRunner.swift`). Confirmations happen in the app; `restore-sidebar` gets `--yes` only after the click.
- The Google side is behind the `FirebaseService` protocol: `FirebaseCLI` (real) and `FakeFirebase` (tests).
- Log: `~/Library/Logs/Lifeboat/`, plain text. The Firebase tool's output is never written: only the command, its exit status, fixed sign-in milestones and a masked error. Token- and code-like text is masked, the password never written.

## The Firebase CLI (real implementation, untested against Google)

Findings on 2026-12-16:

- `https://firebase.tools/bin/macos/latest` redirects (HTTPS) to the GitHub release asset `firebase/firebase-tools` → `releases/latest/download/firebase-tools-macos`, then to v15.40.0 on `release-assets.githubusercontent.com`.
- The app pins `https://firebase.tools/bin/macos/v15.40.0` (same redirect chain), 308,016,799 bytes, SHA-256 `f6c443fad8fc6c9c332306b1ebf58e01f45a0e50adc02f3703cb137642012f74`, which is the digest GitHub publishes for that asset. The app checks size and SHA-256 before using it.
- It is a Mach-O **x86_64-only** executable and **not code-signed**. On Apple silicon it needs Rosetta; the app checks and offers to install Rosetta (macOS asks for an administrator password). It is downloaded by the app (no quarantine flag), so Gatekeeper does not block it. The tool's size and SHA-256 are computed again right before every start, sign-out included (no shortcut on date or inode); a copy that does not match is deleted, never run. Its folder is private to your user. This leaves an accepted residual risk: a process already running as your macOS user could swap the file between the check and the start (or change Lifeboat itself). Lifeboat trusts the account it runs in; the fresh hash and the private folder protect against stale or damaged copies, not against such a process. If it cannot be verified at sign-out, Lifeboat deletes its stored sign-in and tells you to remove the tool's access at myaccount.google.com/permissions. The tool says "Logged out" even when revoking its access failed (it warns first); Lifeboat reports a warning as "not confirmed". The sign-out has 60 seconds; then the tool is stopped (SIGTERM, then SIGKILL) and the sign-out is reported as not confirmed. A cancellation that arrives while the tool is being checked or started means it is not started. On sign-out, at start and when quitting, Lifeboat removes the tool's whole private home and work folder (sign-in, settings, cache, `firebase-debug.log`).
- `firebase --version` printed 15.40.0 in a scratch HOME. On first run it unpacks its runtime into `~/.cache/firebase`; the app gives the CLI its own HOME inside `~/Library/Application Support/Lifeboat/firebase/home`, so its sign-in and cache stay separate from any Firebase CLI the user has.
- `firebase login` refuses to use the browser flow without a terminal, so the app runs it on a pseudo-terminal and answers its two questions (Gemini, usage reporting) with "no".

Steps: `firebase login` (localhost flow, the browser opens; if the tool offers its remote session-code sign-in instead, Lifeboat stops it) → `projects:create` → if Firebase cannot be added yet (terms not accepted), the app opens console.firebase.google.com and retries `projects:addfirebase` until it works → `apps:create IOS --bundle-id company.thebrowser.Browser` → `apps:sdkconfig --out` → enable `firestore.googleapis.com` (Service Usage REST) → `firestore:databases:create (default) --location eur3|nam5` → if Email/Password sign-in is off, the app opens the project's providers page and polls the Identity Toolkit config until it is on (a failed read three times in a row stops) → `client.permissions.disabledUserSignup = true` (admin v2 config, read back) → only then create the one account (Identity Toolkit `projects.accounts` REST) → `deploy --only firestore:rules` with the UID-pinned rule → (if the sidebar is restored, from the backup shown in the confirmation) read the full documents directly in `sync/sidebar/<UID>` (Firestore REST, every page, strictly: anything unreadable, nested data, a missing document or more than 500 documents means "uncertain", and a failed read is never "empty"); save them whole in the backup folder (`firestore-sidebar-<time>.json`, readable only by you) and read that file back; show the count and the file; only if the user chooses Delete, delete exactly those documents in one atomic commit with a precondition on each document's update time (all or none; never recursive); then read again → `firebase logout`, then the CLI's token file and debug logs are deleted.

REST calls use the CLI's own access token, read from its token file in memory only, never logged.

## Signing and notarizing

`build.sh` signs and notarizes when given `SIGN_IDENTITY` and `NOTARY_PROFILE`. The notary credentials live in the keychain profile, never in the repo. See the comments at the top of `build.sh`.

## The remote sidebar copy: what the app does and how to undo it

After it restores your spaces on this Mac, the app reads what Arc already saved in your database (`sync/sidebar/<UID>`). It cannot tell an empty default from spaces another device uploaded, so it never deletes on its own: it saves a full copy first and asks, with "Keep Them" as the default.

- If anything is uncertain, if you keep the documents, if a read fails, or if the delete is refused, the run ends as **"Spaces back on this Mac"**. It does not say "All set" and does not tell you to open Arc. You see what to check in the console, where the saved copy is, and where your previous local sidebar is kept. The same note is shown again the next time you open Lifeboat until you dismiss it; dismissing removes only the notes it showed, never one added since (for example a sign-out at start that failed). If the note cannot be saved, the app says so on the welcome screen and when you quit.
- The last step before the delete request is sent (after you confirm, after any sign-in refresh, with nothing waited on in between) checks that Arc is still closed, that the run was not stopped, and that the saved file is the same file, still readable only by you, with the same bytes (SHA-256). If any of that fails, nothing is sent, and the saved copy is reported as unavailable if it changed or is gone. A delete without a clear answer never ends on "open Arc", even if the documents then read as gone.
- The delete is one atomic commit: all the listed documents go, or none do. If its answer is lost, the app reads the copy again to find out.
- **Putting documents back:** the saved file holds each document in Firestore's REST format (`name`, `fields`, times). In the Firebase console, open Firestore, Data, `sync`, `sidebar`, your UID, choose "Add document", and enter the same document ID and fields as in the file. Lifeboat has no button for this yet.
