#!/usr/bin/env bash
# Scratch test harness for lifeboat.
#
# Uses synthetic Arc data and a throwaway folder only. It never touches your
# real Arc app, Arc data, Arc settings or any Firebase project: every path is
# redirected with the LIFEBOAT_* overrides, "Arc running" is simulated with a
# fake process name, and the update settings go to a preferences file inside
# the scratch folder (never to your real Preferences folder).
#
# The genuine Arc release is needed for the signature checks. Pass a local copy
# of the public release zip, or the harness downloads it (about 430 MB):
#
#   LIFEBOAT_RELEASE_ZIP=~/Downloads/Arc-1.167.1-88217.zip bash tests/run.sh
#
# Takes several minutes (three full installs). Nothing is deleted: the scratch
# folder's path is printed at the end.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LB="$HERE/../lifeboat"
T="$(mktemp -d "${TMPDIR:-/tmp}/lifeboat-tests.XXXXXX")"
PASS=0
FAIL=0

check() { # check <name> <command...>
  local name="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); printf 'PASS  %s\n' "$name"
  else FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$name"; fi
}
has() { grep -q -- "$2" "$1"; }
lacks() { ! grep -q -- "$2" "$1"; }
same() { cmp -s "$1" "$2"; }
nothing_matches() { local p; for p in "$@"; do [[ -e "$p" ]] && return 1; done; return 0; }

# --- Environment -----------------------------------------------------------------------
export HOME="$T/home"
export TMPDIR="$T/tmp"
export LIFEBOAT_APP="$T/Applications/Arc.app"
export LIFEBOAT_DATA="$T/data"
export LIFEBOAT_PREFS_DOMAIN="$T/prefs/lifeboat-test"   # an absolute path: a plist in the scratch folder
export LIFEBOAT_PROCESS="LbFake$$"          # stays under 16 characters
export LIFEBOAT_TRASH_DIR="$T/trash"
FAKE="$T/bin/$LIFEBOAT_PROCESS"
mkdir -p "$HOME" "$TMPDIR" "$T/prefs" "$T/Applications" "$T/bin" "$T/trash" "$T/fixture" "$T/aside" "$T/logs"
ln -s /bin/sleep "$FAKE"
start_fake_arc() { "$FAKE" 600 & FAKE_PID=$!; sleep 0.3; }
stop_fake_arc() { kill "$FAKE_PID" 2>/dev/null; wait "$FAKE_PID" 2>/dev/null; return 0; }

ZIP="${LIFEBOAT_RELEASE_ZIP:-}"
if [[ -z "$ZIP" ]]; then
  ZIP="$T/fixture/Arc-1.167.1-88217.zip"
  echo "Downloading the public Arc release for the signature checks..."
  curl -fL --progress-bar -o "$ZIP" https://releases.arc.net/release/Arc-1.167.1-88217.zip || exit 2
fi
export LIFEBOAT_RELEASE_ZIP="$ZIP"
ditto -x -k "$ZIP" "$T/fixture/unpacked"
GENUINE="$T/fixture/unpacked/Arc.app"

# Synthetic sidebar: 3 spaces, 12 items, an old-server sync memory.
make_sidebar() { # make_sidebar <file> <spaces> <items>
  local f="$1" s="$2" i="$3" k spaces="" items=""
  for ((k = 1; k <= s; k++)); do spaces+="\"s$k\",{\"id\":\"s$k\",\"title\":\"Space $k\"},"; done
  for ((k = 1; k <= i; k++)); do items+="\"i$k\",{\"id\":\"i$k\",\"title\":\"Item $k\"},"; done
  printf '{"sidebar":{"containers":[{"global":{}},{"spaces":[%s],"items":[%s],"topAppsContainerIDs":[]}]},"firebaseSyncState":{"syncData":{"orderedSpaceIDs":{"value":["s1"]},"spaceModels":["x"],"items":["y"]},"lastSyncedTimestamp":12345},"sidebarSyncState":{},"version":1}\n' \
    "${spaces%,}" "${items%,}" > "$f"
}
mkdir -p "$LIFEBOAT_DATA/User Data/Default"
echo "synthetic" > "$LIFEBOAT_DATA/User Data/Default/Login Data"
make_sidebar "$LIFEBOAT_DATA/StorableSidebar.json" 3 12
ditto "$GENUINE" "$LIFEBOAT_APP"

# Synthetic Firebase config (suffixed name, as browsers save repeat downloads).
CFG="$T/GoogleService-Info (1).plist"
plutil -create xml1 "$CFG"
plutil -insert BUNDLE_ID -string company.thebrowser.Browser "$CFG"
plutil -insert PROJECT_ID -string lifeboat-test-project "$CFG"
plutil -insert API_KEY -string synthetic "$CFG"

lb() { bash "$LB" "$@"; }
# Run functions from the script directly (with overrides) in a subshell.
lbsh() { ( export LIFEBOAT_NO_MAIN=1; source "$LB"; set -euo pipefail; eval "$1" ) ; }
sidebar_check() { ( export LIFEBOAT_NO_MAIN=1; source "$LB"; sidebar_js check "$1" ); }
backups() { local d n=0; for d in "$HOME"/Arc-Lifeboat-Backup-*; do [[ -f "$d/LIFEBOAT-BACKUP-COMPLETE" ]] && n=$((n + 1)); done; echo "$n"; }

echo "Scratch folder: $T"
echo

# --- 1. Syntax ---------------------------------------------------------------------------
check "syntax" bash -n "$LB"

# --- 2. Refusals while Arc runs, and when the check fails -------------------------------------
start_fake_arc
lb backup > "$T/logs/2a" 2>&1;                          check "backup refuses while Arc runs" has "$T/logs/2a" "Arc is running"
lb install "$CFG" > "$T/logs/2b" 2>&1;                  check "install refuses while Arc runs" has "$T/logs/2b" "Arc is running"
lb restore-sidebar --yes > "$T/logs/2c" 2>&1;           check "restore refuses (no backup yet)" has "$T/logs/2c" "No complete backup"
stop_fake_arc
LIFEBOAT_PROCESS='[' lb backup > "$T/logs/2d" 2>&1;     check "probe error refuses" has "$T/logs/2d" "Could not check whether Arc is running"
check "no backup created so far" [ "$(backups)" = 0 ]

# --- 3. A complete backup ------------------------------------------------------------------------
lb backup > "$T/logs/3" 2>&1
check "backup completes" has "$T/logs/3" "Backup complete"
B1="$(ls -d "$HOME"/Arc-Lifeboat-Backup-* | tail -1)"
check "backup has its marker" test -f "$B1/LIFEBOAT-BACKUP-COMPLETE"
check "backup folder is private (700)" [ "$(stat -f '%Lp' "$B1")" = 700 ]
check "backup counted 3 spaces, 12 items" has "$B1/LIFEBOAT-BACKUP-COMPLETE" "items=12"

# --- 4. Interrupted backup ---------------------------------------------------------------------
sleep 1
bash "$LB" backup > "$T/logs/4" 2>&1 & P=$!
for _ in $(seq 1 400); do nothing_matches "$HOME"/.arc-lifeboat-backup.* || break; sleep 0.1; done
sleep 0.3; kill -TERM "$P"; wait "$P"
check "interrupted backup: still exactly one backup" [ "$(backups)" = 1 ]
check "interrupted backup: staging discarded" nothing_matches "$HOME"/.arc-lifeboat-backup.*

# --- 5. Arc opened during a backup ---------------------------------------------------------------
sleep 1
bash "$LB" backup > "$T/logs/5" 2>&1 & P=$!
for _ in $(seq 1 400); do nothing_matches "$HOME"/.arc-lifeboat-backup.* || break; sleep 0.1; done
start_fake_arc; wait "$P"; stop_fake_arc
check "Arc opened during backup: refused" has "$T/logs/5" "Arc was opened during the backup"
check "Arc opened during backup: still one backup" [ "$(backups)" = 1 ]

# --- 6. A marked backup is checked again before use --------------------------------------------------
APPB="$(ls -d "$B1"/Arc-*.app)"
mv "$APPB" "$T/aside/"
lb restore-sidebar --yes > "$T/logs/6a" 2>&1;  check "backup without its app: restore refuses" has "$T/logs/6a" "no longer checks out"
lb install "$CFG" > "$T/logs/6b" 2>&1;         check "backup without its app: install refuses" has "$T/logs/6b" "no longer checks out"
mv "$T/aside/$(basename "$APPB")" "$B1/"
cp "$B1/Arc/StorableSidebar.json" "$T/aside/sidebar.keep"
echo '{"sidebar":{"containers":5}}' > "$B1/Arc/StorableSidebar.json"
cp "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/current.keep"
lb restore-sidebar --yes > "$T/logs/6c" 2>&1;  check "malformed backup sidebar: restore refuses" has "$T/logs/6c" "no longer checks out"
check "malformed backup sidebar: current sidebar unchanged" same "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/current.keep"
cp "$T/aside/sidebar.keep" "$B1/Arc/StorableSidebar.json"

# --- 7. Bundle comparison (manifests) -------------------------------------------------------------
ditto "$GENUINE" "$T/patched/Arc.app"
cp "$CFG" "$T/patched/Arc.app/Contents/Resources/GoogleService-Info.plist"
mkdir -p "$T/w1" "$T/w2" "$T/w3" "$T/w4"
check "manifest: config-only change accepted" lbsh "only_config_changed '$GENUINE' '$T/patched/Arc.app' '$T/w1'"
# A metadata pass that fails (exit 1) while a valid config change is present.
check "manifest: failed metadata pass fails closed" bash -c "! ( LIFEBOAT_NO_MAIN=1 source '$LB'; set -euo pipefail
  xargs() { if [[ \"\$*\" == *stat* ]]; then command xargs \"\$@\"; return 1; fi; command xargs \"\$@\"; }
  only_config_changed '$GENUINE' '$T/patched/Arc.app' '$T/w2' ) 2>/dev/null"
# Both metadata passes silently omit the same subtree.
check "manifest: metadata pass missing a subtree fails closed" bash -c "! ( LIFEBOAT_NO_MAIN=1 source '$LB'; set -euo pipefail
  xargs() { if [[ \"\$*\" == *stat* ]]; then tr '\\0' '\\n' | grep -v Sparkle | tr '\\n' '\\0' | command xargs \"\$@\"; return 0; fi; command xargs \"\$@\"; }
  only_config_changed '$GENUINE' '$T/patched/Arc.app' '$T/w3' ) 2>/dev/null"
echo x > "$T/patched/Arc.app/Contents/Resources/extra.txt"
check "manifest: extra file rejected" bash -c "! ( LIFEBOAT_NO_MAIN=1 source '$LB'; only_config_changed '$GENUINE' '$T/patched/Arc.app' '$T/w4' ) 2>/dev/null"
mv "$T/patched/Arc.app/Contents/Resources/extra.txt" "$T/aside/"

# --- 8. Install, end to end -------------------------------------------------------------------------
lb install "$CFG" > "$T/logs/8" 2>&1
check "install completes" has "$T/logs/8" "Installed"
check "install: config points at the test project" [ "$(plutil -extract PROJECT_ID raw -o - "$LIFEBOAT_APP/Contents/Resources/GoogleService-Info.plist")" = lifeboat-test-project ]
check "install: version 1.167.1" [ "$(plutil -extract CFBundleShortVersionString raw -o - "$LIFEBOAT_APP/Contents/Info.plist")" = 1.167.1 ]
check "install: updates off (test domain)" [ "$(defaults read "$LIFEBOAT_PREFS_DOMAIN" SUEnableAutomaticChecks)" = 0 ]
check "install: no staging left beside the app" nothing_matches "$T/Applications"/.lifeboat-staging.*
check "install: says Sign in, not Create account" has "$T/logs/8" 'Choose "Sign in"'

# --- 9. Install: verification fails and the move back fails ----------------------------------------------
echo "previous-marker" > "$LIFEBOAT_APP/Contents/Resources/lifeboat-test-previous"
( export LIFEBOAT_NO_MAIN=1; source "$LB"; set -euo pipefail
  installed_ok() { return 1; }
  mv() { if [[ "$1" == *Arc.previous.app && "$2" == "$LIFEBOAT_APP" ]]; then return 1; fi; command mv "$@"; }
  cmd_install "$CFG" ) > "$T/logs/9" 2>&1
check "verify fails + move back fails: stops" has "$T/logs/9" "did not finish"
STG="$(ls -d "$T/Applications"/.lifeboat-staging.* 2>/dev/null | head -1)"
check "verify fails + move back fails: staging kept" test -d "${STG:-/nonexistent}"
check "verify fails + move back fails: previous app kept in staging" test -f "${STG:-/nonexistent}/Arc.previous.app/Contents/Resources/lifeboat-test-previous"
check "verify fails + move back fails: tells the path" has "$T/logs/9" "previous Arc is kept at"
# Put the previous app back by hand, as the message says.
[[ -n "$STG" ]] && { mv "$LIFEBOAT_APP" "$T/aside/new-not-used.app" 2>/dev/null; mv "$STG/Arc.previous.app" "$LIFEBOAT_APP"; mv "$STG" "$T/aside/"; }
check "manual put-back restores the previous app" test -f "$LIFEBOAT_APP/Contents/Resources/lifeboat-test-previous"

# --- 10. Install: verification fails, rollback succeeds -------------------------------------------------------
( export LIFEBOAT_NO_MAIN=1; source "$LB"; set -euo pipefail
  installed_ok() { return 1; }
  cmd_install "$CFG" ) > "$T/logs/10" 2>&1
check "verify fails + rollback: previous back in place" has "$T/logs/10" "Your previous Arc is back in place"
check "verify fails + rollback: previous app is the installed one" test -f "$LIFEBOAT_APP/Contents/Resources/lifeboat-test-previous"
check "verify fails + rollback: staging cleaned" nothing_matches "$T/Applications"/.lifeboat-staging.*

# --- 11. Restore -----------------------------------------------------------------------------------------------
make_sidebar "$LIFEBOAT_DATA/StorableSidebar.json" 1 2     # what Arc makes for a new account
cp "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/empty.keep"
lb restore-sidebar < /dev/null > "$T/logs/11a" 2>&1
check "restore without terminal or --yes: refuses" has "$T/logs/11a" "Needs confirmation"
check "restore without confirmation: sidebar unchanged" same "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/empty.keep"
check "restore without confirmation: no staged file left" nothing_matches "$LIFEBOAT_DATA"/.StorableSidebar.json.lifeboat-*
( export LIFEBOAT_NO_MAIN=1; source "$LB"; set -euo pipefail
  confirm_restore() { "$FAKE" 600 & echo $! > "$T/fake.pid"; sleep 0.3; }
  cmd_restore_sidebar --yes ) > "$T/logs/11b" 2>&1
kill "$(cat "$T/fake.pid")" 2>/dev/null; sleep 0.2
check "Arc opened before the final rename: refuses" has "$T/logs/11b" "Arc is running"
check "Arc opened before the final rename: sidebar unchanged" same "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/empty.keep"
lb restore-sidebar --yes > "$T/logs/11c" 2>&1
check "restore --yes: restored 3 spaces, 12 items" has "$T/logs/11c" "Restored on this Mac: 3 spaces, 12 items"
check "restore: sync memory reset" [ "$(sidebar_check "$LIFEBOAT_DATA/StorableSidebar.json")" = "3 12 reset" ]
KEEP="$(ls "$LIFEBOAT_DATA"/StorableSidebar.json.before-lifeboat-* | tail -1)"
check "restore: previous sidebar kept" same "$KEEP" "$T/aside/empty.keep"
check "restore: remote step comes after the local restore" bash -c "awk '/Restored on this Mac/{r=NR} /Before you open Arc/{b=NR} END{exit !(r && b && r < b)}' '$T/logs/11c'"
check "restore: no staged file left" nothing_matches "$LIFEBOAT_DATA"/.StorableSidebar.json.lifeboat-*

# --- 12. Rules, cleanup, probe ------------------------------------------------------------------------------------
lb rules 'abc"; allow' > "$T/logs/12a" 2>&1;      check "rules: rejects a bad UID" has "$T/logs/12a" "doesn't look like"
lb rules AbCdEfGhIjKlMnOpQrSt1234 > "$T/logs/12b" 2>&1
check "rules: pins the UID" has "$T/logs/12b" 'request.auth.uid == "AbCdEfGhIjKlMnOpQrSt1234"'
lb firebase-guide > "$T/logs/12e" 2>&1
check "guide: no rule open to any signed-in account" lacks "$T/logs/12e" "if request.auth != null;"
check "guide: sign-ups off before the account exists" bash -c "awk '/Enable create \\(sign-up\\)/{s=NR} /Add user/{a=NR} END{exit !(s && a && s < a)}' '$T/logs/12e'"
mkdir -p "$HOME/.arc-lifeboat-backup.leftover"
lb cleanup > "$T/logs/12c" 2>&1;                   check "cleanup lists a leftover" has "$T/logs/12c" ".arc-lifeboat-backup.leftover"
check "cleanup deletes nothing" test -d "$HOME/.arc-lifeboat-backup.leftover"
LIFEBOAT_UPDATE_HOST=nothing.invalid lb lock-updates > "$T/logs/12d" 2>&1
check "probe: unresolvable host reported as unknown" has "$T/logs/12d" "name lookup failed"

# --- Done -----------------------------------------------------------------------------------------------------------
echo
echo "$PASS passed, $FAIL failed. Scratch folder (logs in logs/): $T"
[[ "$FAIL" == 0 ]]
