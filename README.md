# Lifeboat for Arc

Keep the Arc browser running on **your own** free Firebase project after The Browser Company shuts down Arc's servers, and keep your spaces and pinned tabs.

> **Not affiliated with The Browser Company.** Arc is their trademark. This tool never redistributes Arc: it downloads Arc from Arc's own release server, checks that it is genuinely signed by The Browser Company, and changes one file in your own copy.

## Read this first: it is a bridge, not a home

Arc no longer receives security updates. Arc is built on Chromium, and every month without patches makes it a bit riskier, especially for a browser that holds your logins. We built this so you can keep working the way you are used to **while you choose your next browser**, not to run Arc forever.

Also:

- It is **experimental**. We have run it end to end on one Mac. Arc may depend on other services of theirs that also go dark.
- It uses **Arc 1.167.1**, an older release that is known to work with this approach.
- **Never accept an Arc update** afterwards. It would replace the patched copy.

## How it works

Arc keeps your account and sidebar sync in Google's Firebase. Arc reads which Firebase project to talk to from one file inside the app, `Contents/Resources/GoogleService-Info.plist`. Replace it with the config of a Firebase project you own, and Arc signs you in and syncs against your database instead of theirs.

On top of that, Lifeboat:

- **backs up** Arc's app, data and settings before changing anything;
- **brings your spaces back**: Arc starts a fresh sidebar for the new account, and would even delete a restored one, because it remembers the old server's state. Lifeboat restores your sidebar from the backup with that memory reset, so Arc uploads it to your own database instead;
- keeps your database **private**: rules let only a signed-in user in, and you switch off sign-ups once your account exists;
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

   Then, as it suggests, export your passwords from Arc into the backup folder (`chrome://password-manager/settings`, **Export passwords**). That file is plain text: keep it on your Mac.

2. **Create your Firebase project** by following the printed steps:

   ```sh
   bash lifeboat firebase-guide
   ```

   You end up with a downloaded `GoogleService-Info.plist`.

3. **Quit Arc**, then install the patched Arc:

   ```sh
   bash lifeboat install ~/Downloads/GoogleService-Info.plist
   ```

   It downloads genuine Arc 1.167.1, verifies The Browser Company's signature before touching it, swaps the one config file, moves your old Arc to the Trash (your backup keeps a copy), and switches off updates.

4. **Open Arc** and follow the printed steps: allow it in *Privacy & Security* if macOS asks, choose **Create account** (not Sign in) with a new password, and skip the import screen. Then, in Firebase, **switch off sign-ups**: *Authentication → Settings → User actions → untick "Enable create (sign-up)"*.

5. If Arc starts with an empty sidebar, **quit Arc**, delete the `sync` collection in your Firestore database (the command tells you where), then:

   ```sh
   bash lifeboat restore-sidebar
   ```

   Open Arc again: your spaces and pinned tabs are back.

6. **Block the update server** with your firewall (Little Snitch, LuLu), then test it:

   ```sh
   bash lifeboat lock-updates
   ```

At any time, `bash lifeboat status` shows what is installed, which Firebase project Arc points at, and whether updates are blocked.

## Things you may see

- **"Arc can't be opened" / "is damaged"**: expected after the file swap. *System Settings → Privacy & Security → Open Anyway*.
- **"Sync Error: sign out of Arc…"**: Arc still checks one thing with The Browser Company's own servers. Syncing to your database works anyway. Don't click the message; it signs you out.
- **Your saved logins** stay on your Mac. If macOS asks about "Arc Safe Storage", enter your Mac password and choose *Always Allow*.

## Don'ts

- Don't open your database with `allow read, write: if true`. Anyone who finds it could read and write it.
- Don't edit Arc's `Info.plist`: macOS then refuses to launch the app.
- Don't accept Arc updates.
- Don't use someone else's Firebase project. Your sidebar is encrypted there, but your account and its metadata are not.

## Credits

The idea of pointing Arc at your own Firebase project comes from a Reddit post by u/swiftsorceress. We added keeping your data, locking the database down, and the update locks.

## License

MIT. See [LICENSE](LICENSE).
