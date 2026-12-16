# Lifeboat for Arc

Keep the Arc browser running on **your own** free Firebase project after The Browser Company shuts down Arc's servers, and keep your spaces and pinned tabs.

> **Not affiliated with The Browser Company.** Arc is their trademark. This tool never redistributes Arc: it downloads Arc from Arc's own release server, checks that it is genuinely signed by The Browser Company, and changes one file in your own copy.

## Read this first: it is a bridge, not a home

Arc no longer receives security updates. Arc is built on Chromium, and every month without patches makes it a bit riskier, especially for a browser that holds your logins. We built this so you can keep working the way you are used to **while you choose your next browser**, not to run Arc forever.

Also:

- It is **experimental**. We have run it end to end on one Mac. Arc may depend on other services of theirs that also go dark.
- It uses **Arc 1.167.1 (build 88217)**, an older release known to work with this approach.
- **Never accept an Arc update** afterwards. It would replace the patched copy.

## How it works

Arc keeps your account and sidebar sync in Google's Firebase. Arc reads which Firebase project to talk to from one file inside the app, `Contents/Resources/GoogleService-Info.plist`. Replace it with the config of a Firebase project you own, and Arc signs you in and syncs against your database instead of theirs.

On top of that, Lifeboat:

- **backs up** Arc's app, data and settings first, and only accepts a backup that finished and checked out;
- **verifies the download** (signer, Apple's check, version and build) before touching it, then confirms that the config file is the only change. The original signature covers the download as published; your patched copy no longer matches it, which is why we compare the two;
- **installs with a way back**: the new app is prepared beside the old one, and the old one is only moved to the Trash once the new one is in place;
- **brings your spaces back**: Arc starts a fresh sidebar for the new account, and would even delete a restored one, because it remembers the old server's state. Lifeboat restores your sidebar from the backup with that memory reset, so Arc uploads it to your own database instead;
- helps you **lock the database to your own account** (see step 4);
- **switches off Arc's updates**, and helps you block the update server with your firewall.

## What you need

- A Mac with Arc installed (and your data still on it).
- A personal Google account, for the free Firebase "Spark" plan. No credit card.
- About 30 minutes.

## Step by step

Download this repository (green **Code** button, **Download ZIP**), unzip it, open Terminal in that folder, and run each step with `bash lifeboat <command>`.

1. **Quit Arc** (Cmd+Q), then back up:

   ```sh
   bash lifeboat backup
   ```

   The backup lands in a folder only your Mac user can open, and counts only once it is complete and checked. Your saved logins are inside it, encrypted by macOS. An extra password export is optional and **plain text**: if you make one, import it into a password manager, then move the file to the Trash and empty the Trash. Keep backups on an encrypted disk (FileVault on, or an encrypted disk image).

2. **Create your Firebase project** by following the printed steps:

   ```sh
   bash lifeboat firebase-guide
   ```

   You end up with a downloaded `GoogleService-Info.plist`, and the database uses temporary **setup rules** (any signed-in account).

3. **Quit Arc**, then install the patched Arc:

   ```sh
   bash lifeboat install ~/Downloads/GoogleService-Info.plist
   ```

   Then open Arc: choose **Create account** (not Sign in) with a new password, and skip the import screen. In our test Arc opened without any warning. If macOS shows a warning you did not expect, stop and don't override it. If macOS asks for keychain access, read the dialog and click Allow only if it names "Arc Safe Storage".

4. **Lock the database to your account**, right after creating it:
   - *Authentication → Settings → User actions*: untick **Enable create (sign-up)**.
   - *Authentication → Users*: check there is **exactly one** account, yours. Delete any other.
   - Copy its **User UID**, then print your final rules and publish them in *Firestore → Rules*:

     ```sh
     bash lifeboat rules <User UID>
     ```

   From then on only your account can read or write your database.

5. If Arc starts with an empty sidebar, **quit Arc** and run:

   ```sh
   bash lifeboat restore-sidebar
   ```

   It prepares and checks the restore first and shows what it found. Then, before you confirm, delete **only** the collection `sync/sidebar/<your User UID>` in your Firestore data (Arc's new, empty sidebar), nothing else. Your current sidebar is kept beside the restored one. Open Arc again: your spaces and pinned tabs are back.

6. **Block the update server** with your firewall (Little Snitch, LuLu), then test it:

   ```sh
   bash lifeboat lock-updates
   ```

   The test reports what it sees (reachable, refused, unknown). One test can't prove your firewall rule.

At any time, `bash lifeboat status` shows what is installed, which Firebase project Arc points at, and what the update probe sees.

## Things you may see

- **"Sync Error: sign out of Arc…"**: it appeared in our test, and it did not affect local use. We did not click it: clicking it signs you out.
- **An empty sidebar** after creating the account: see step 5.

## Don'ts

- Don't open your database with `allow read, write: if true`, and don't keep the setup rules once your account exists.
- Don't edit Arc's `Info.plist`: macOS then refuses to launch the app.
- Don't override macOS warnings you did not expect.
- Don't accept Arc updates.
- Don't use someone else's Firebase project.

## Credits

The idea of pointing Arc at your own Firebase project comes from a Reddit post by u/swiftsorceress. We added keeping your data, locking the database to your account, and the update locks.

## License

MIT. See [LICENSE](LICENSE).
