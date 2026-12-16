# Lifeboat for Arc

Keep the Arc browser running on **your own** free Firebase project after The Browser Company shuts down Arc's servers, and keep your spaces and pinned tabs.

> **Not affiliated with The Browser Company.** Arc is their trademark. This tool never redistributes Arc: it downloads Arc from Arc's own release server, checks that it is genuinely signed by The Browser Company, and changes one file in your own copy.

## Download the app

**Lifeboat**, for Arc users, is a Mac app that does every step below for you: it backs up Arc, creates your own Firebase project with your Google account, makes one Arc account that only you can use, installs Arc connected to it, and brings your spaces back if Arc starts empty. It signs out of Google when it is done, also if you quit it early, and tells you if anything about the sign-out did not work.

- Download: [Lifeboat 0.4.0](https://github.com/floor/lifeboat-for-arc/releases/latest) (macOS 14 or later, signed and notarized by Apple). Unzip it, move Lifeboat to Applications and open it. The release page lists the file's SHA-256.
- Lifeboat asks you to type an email and a new password for your Arc account, and to pick where your database lives (Europe or the United States).
- Google lets two things be done only in its website, so Lifeboat opens the page and waits: accepting the Firebase terms (first project only), and turning on "Email/Password" sign-in.
- It downloads Google's official Firebase command-line tool (about 300 MB, checked against its published checksum). On Apple silicon that tool needs Rosetta; Lifeboat offers to install it.
- It asks before it replaces Arc, and before it replaces Arc's sidebar. Before it deletes anything in your database it saves a full copy in your backup and asks you (keeping them is the default); if anything is unclear it deletes nothing and tells you what to check before you open Arc. A plain-text log (no passwords, no tokens) is kept in `~/Library/Logs/Lifeboat/`.
- Status: the app's steps with Google are **not tested against Google yet**; they are tested with a stand-in (see Testing). Until we have run it on a disposable project, prefer the command-line steps below.
- To build it yourself: `bash app/build.sh` (needs Xcode). See `app/`.

The rest of this page is the command-line version, `bash lifeboat`, which the app uses under the hood.

## Read this first: it is a bridge, not a home

Arc no longer receives security updates. Arc is built on Chromium, and every month without patches makes it a bit riskier, especially for a browser that holds your logins. We built this so you can keep working the way you are used to **while you choose your next browser**, not to run Arc forever.

Also:

- It is **experimental**. Arc may depend on other services of theirs that also go dark.
- The account flow below (an account you create in the Firebase console, then **Sign in** in Arc) is the **intended flow, and we are still verifying it** on a disposable project. Until that run is done, treat it as untested.
- It uses **Arc 1.167.1 (build 88217)**, an older release known to work with this approach.
- **Never accept an Arc update** afterwards. It would replace the patched copy.

## How it works

Arc keeps your account and sidebar sync in Google's Firebase. Arc reads which Firebase project to talk to from one file inside the app, `Contents/Resources/GoogleService-Info.plist`. Replace it with the config of a Firebase project you own, and Arc signs you in and syncs against your database instead of theirs.

On top of that, Lifeboat:

- **backs up** Arc's app, data and settings first, and checks the backup again before relying on it;
- **verifies the download** (signer, Apple's check, version and build) before touching it, then confirms that the config file is the only change. The original signature covers the download as published; your patched copy no longer matches it, which is why we compare the two;
- **installs with a way back**: the new app is prepared beside the old one; the old one is kept until the new one is in place and checks out, and if anything fails, Lifeboat tells you where your old app is;
- keeps your database **locked to one account from the start**: you create that account yourself, sign-ups stay off, and the rules only let that account in;
- **brings your spaces back** if Arc starts with an empty sidebar: Arc remembers the old server's state and would delete a restored sidebar, so Lifeboat restores it with that memory reset;
- **switches off Arc's updates**, and helps you block the update server with your firewall.

## What you need

- A Mac with Arc installed (and your data still on it).
- A personal Google account, for the free Firebase "Spark" plan. No credit card.
- About 30 minutes.

## Step by step

Download this repository (green **Code** button, **Download ZIP**), unzip it, open Terminal in that folder, and run each step with `bash lifeboat <command>`.

1. **Quit Arc** (Cmd+Q), then back up. Don't open Arc until the backup finishes:

   ```sh
   bash lifeboat backup
   ```

   The backup lands in a folder only your Mac user can open, and counts only once it is complete and checked. Your saved logins are inside it, encrypted by macOS. An extra password export is optional and **plain text**: if you make one, import it into a password manager, then move the file to the Trash and empty the Trash. Keep backups on an encrypted disk (FileVault on, or an encrypted disk image).

   *Limitation:* the backup notices Arc still running at the end and changes to the sidebar file. It cannot notice Arc being opened and quit again during the copy if that changed only other profile data. So keep Arc closed.

2. **Create your Firebase project, your one account, and the locked database**, following the printed steps:

   ```sh
   bash lifeboat firebase-guide
   ```

   In short: create the project and register Arc's bundle ID (download `GoogleService-Info.plist`); switch on Email/Password sign-in and **switch off sign-ups**; create **your** account under *Authentication → Users → Add user* and copy its **User UID**; create the Firestore database and publish the rules for that UID:

   ```sh
   bash lifeboat rules <User UID>
   ```

   The database never has an open phase: only that one account can read or write it.

3. **Quit Arc**, then install the patched Arc:

   ```sh
   bash lifeboat install ~/Downloads/GoogleService-Info.plist
   ```

   Then open Arc and choose **Sign in** (not Create account) with the email and password of the account you created. In our test Arc opened without any warning. If macOS shows a warning you did not expect, stop and don't override it. If macOS asks for keychain access, read the dialog and click Allow only if it names "Arc Safe Storage".

4. If Arc starts with an empty sidebar, **quit Arc** and run:

   ```sh
   bash lifeboat restore-sidebar
   ```

   It checks the backup again, prepares and checks the restored sidebar, keeps a copy of the current one, shows you what it found and asks you to confirm. Only then does it replace the sidebar on your Mac.

   **Only after that**, and **before you open Arc**, look at your database copy of the sidebar, as the command explains: *Firestore → Data → sync → sidebar → your User UID*. Arc may have uploaded a new, empty sidebar there, which it could download over your restore. If you are not sure it holds only that, stop and don't open Arc. If there is anything you want to keep, keep it first: deleting in the console cannot be undone, and nothing in Lifeboat can bring it back. Then delete only the documents in that one collection.

5. **Block the update server** with your firewall (Little Snitch, LuLu), then test it:

   ```sh
   bash lifeboat lock-updates
   ```

   The test reports what it sees (reachable, refused, unknown). One test can't prove your firewall rule.

At any time, `bash lifeboat status` shows what is installed, which Firebase project Arc points at, and what the update probe sees. `bash lifeboat cleanup` lists folders left by unfinished runs; it never deletes anything.

## Things you may see

- **"Sync Error: sign out of Arc…"**: it appeared in our test, and it did not affect local use. We did not click it: clicking it signs you out.
- **An empty sidebar** after signing in: see step 4.

## Don'ts

- Don't open your database with `allow read, write: if true`, or with any rule that lets every signed-in account in.
- Don't switch sign-ups back on.
- Don't edit Arc's `Info.plist`: macOS then refuses to launch the app.
- Don't override macOS warnings you did not expect.
- Don't accept Arc updates.
- Don't use someone else's Firebase project.

## Testing

`tests/run.sh` runs the commands end to end on synthetic data in a scratch folder, with the `LIFEBOAT_*` overrides. It never touches your real Arc, its data, its settings or any Firebase project. It fails closed: it first tests its own guards (`bash tests/run.sh --guards-only` runs only those), then checks that every write and every `LIFEBOAT_*` setting stays inside the scratch folder, and stops at the first setup failure. See the top of the file.

`tests/app.sh` runs the built app end to end the same way: scratch folders only, the same guards (and the app checks them again before it starts), and a stand-in for Google and Firebase that only records what would be done. It needs `LIFEBOAT_RELEASE_ZIP`, a local copy of the Arc release; it downloads nothing. `swift test` in `app/` runs the app's own unit and flow tests.

## Credits

The idea of pointing Arc at your own Firebase project comes from a Reddit post by u/swiftsorceress. We added keeping your data, locking the database to your account, and the update locks.

## License

MIT. See [LICENSE](LICENSE).
