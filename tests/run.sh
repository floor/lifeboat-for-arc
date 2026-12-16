#!/usr/bin/env bash
# Scratch test harness for lifeboat.
#
# Uses synthetic Arc data and a throwaway folder only. It never touches your
# real Arc app, Arc data, Arc settings or any Firebase project: every path is
# redirected with the LIFEBOAT_* overrides, "Arc running" is simulated with a
# fake process name, and the update settings go to a preferences file inside
# the scratch folder (never to your real Preferences folder).
#
# It fails closed. It first tests its own guards (tests/lib.sh) and stops if
# any of them lets a write through. Then every write it makes, and every
# LIFEBOAT_* setting, is checked to be inside the scratch folder, and any setup
# failure stops the run.
#
# The genuine Arc release is needed for the signature checks. Pass a local copy
# of the public release zip, or the harness downloads it (about 430 MB):
#
#   LIFEBOAT_RELEASE_ZIP=~/Downloads/Arc-1.167.1-88217.zip bash tests/run.sh
#
# Only the guard self-tests (a few seconds, no download):
#
#   bash tests/run.sh --guards-only
#
# Takes several minutes (four installs). Nothing is deleted: the scratch
# folders' paths are printed at the end.
set -euo pipefail
trap 'echo "STOPPED: line $LINENO failed (exit $?)." >&2' ERR

HERE="$(cd "$(dirname "$0")" && pwd -P)"
LB="$HERE/../lifeboat"
LIB="$HERE/lib.sh"
CHILD="$HERE/guard-child.sh"
[[ -f "$LB" && -f "$LIB" && -f "$CHILD" ]] || { echo "STOPPED: lifeboat or test files missing." >&2; exit 3; }
source "$LIB"
unset T LIFEBOAT_EVENTS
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
fails() { ! "$@"; }
nothing_matches() { local p; for p in "$@"; do if [[ -e "$p" ]]; then return 1; fi; done; return 0; }
first_match() { local p; for p in "$@"; do if [[ -e "$p" ]]; then printf '%s\n' "$p"; return 0; fi; done; return 0; }

# --- 0. Guard self-tests (no real paths; nothing outside their own folder) --------------------
# G is the self-tests' own folder. The sentinel sits in G, outside each child's
# scratch folder (which the child allocates under G/tmp) but inside the temp
# folder. Every refusing scenario must stop with exit 3, say why, and leave the
# sentinel byte for byte as it was.
G="$(t_alloc_root lifeboat-guards)" || exit 3
T="$G"                       # only so the guards allow writing the self-tests' own files
g_mkdir "$G/tmp" "$G/logs"
SENT="$G/sentinel"
printf 'sentinel %s\n' "$RANDOM$RANDOM" | g_write "$SENT"
g_cp "$SENT" "$G/sentinel.pristine"
guard_case() { # guard_case <scenario> <expected text>
  local rc=0 log="$G/logs/$1"
  inside_T "$log"
  TMPDIR="$G/tmp" bash "$CHILD" "$LIB" "$SENT" "$1" > "$log" 2>&1 || rc=$?
  if [[ "$rc" == 3 ]] && has "$log" "STOPPED (test guard): $2" && same "$SENT" "$G/sentinel.pristine"; then
    PASS=$((PASS + 1)); printf 'PASS  guard: %s stops before any write\n' "$1"
  else
    FAIL=$((FAIL + 1)); printf 'FAIL  guard: %s (exit %s, see %s)\n' "$1" "$rc" "$log"
  fi
}
guard_case alloc-fails       "could not create the scratch folder"
guard_case alloc-empty       "the scratch folder path is empty"
guard_case alloc-outside     "the scratch folder is not directly under"
guard_case alloc-root        "the scratch folder is not directly under"
guard_case alloc-relative    "the scratch folder path is not absolute"
guard_case missing-backup    "no complete backup"
guard_case empty-backup-path "empty path"
guard_case write-outside     "outside the scratch folder"
guard_case move-outside      "outside the scratch folder"
guard_case dotdot            "path has . or .. parts"
guard_case symlink-leaf      "path is a symlink"
guard_case symlink-folder    "outside the scratch folder"
guard_case env-app-unset     "empty path"
guard_case env-app-outside   "outside the scratch folder"
guard_case env-home          "outside the scratch folder"
guard_case env-prefs         "LIFEBOAT_PREFS_DOMAIN is not a scratch path"
guard_case env-process       "LIFEBOAT_PROCESS is not the fake process"
inside_T "$G/logs/control"
rc=0; TMPDIR="$G/tmp" bash "$CHILD" "$LIB" "$SENT" control > "$G/logs/control" 2>&1 || rc=$?
check "guard: control write inside the scratch folder goes through" \
  bash -c '[[ "$1" == 0 ]] && grep -q "control ok" "$2" && cmp -s "$3" "$4"' _ "$rc" "$G/logs/control" "$SENT" "$G/sentinel.pristine"
if [[ "$FAIL" != 0 ]]; then
  echo "STOPPED: a guard self-test failed, so the main tests did not run. Logs: $G/logs" >&2
  exit 3
fi
unset T
if [[ "${1:-}" == --guards-only ]]; then
  echo
  echo "$PASS passed, $FAIL failed (guard self-tests only). Folder: $G"
  exit 0
fi

# --- Scratch environment -------------------------------------------------------------------
t_setup_scratch                      # sets and checks T, HOME, TMPDIR and every LIFEBOAT_* path
FAKE="$T/bin/$LIFEBOAT_PROCESS"
g_ln /bin/sleep "$FAKE"
export LIB LB FAKE
start_fake_arc() { "$FAKE" 600 & FAKE_PID=$!; sleep 0.3; }
stop_fake_arc() { kill "$FAKE_PID" 2>/dev/null || true; wait "$FAKE_PID" 2>/dev/null || true; }

ZIP="${LIFEBOAT_RELEASE_ZIP:-}"
if [[ -z "$ZIP" ]]; then
  ZIP="$T/fixture/Arc-1.167.1-88217.zip"
  inside_T "$ZIP"
  echo "Downloading the public Arc release for the signature checks..."
  curl -fL --progress-bar -o "$ZIP" https://releases.arc.net/release/Arc-1.167.1-88217.zip
fi
[[ -f "$ZIP" ]] || t_fatal "no release zip at $ZIP"
export LIFEBOAT_RELEASE_ZIP="$ZIP"
g_unzip "$ZIP" "$T/fixture/unpacked"
GENUINE="$T/fixture/unpacked/Arc.app"
[[ -d "$GENUINE" ]] || t_fatal "the release zip held no Arc.app"
export GENUINE

# Synthetic sidebar: <spaces> spaces, <items> items, an old-server sync memory.
make_sidebar() { # make_sidebar <file> <spaces> <items>
  local f="$1" s="$2" i="$3" k spaces="" items=""
  for ((k = 1; k <= s; k++)); do spaces+="\"s$k\",{\"id\":\"s$k\",\"title\":\"Space $k\"},"; done
  for ((k = 1; k <= i; k++)); do items+="\"i$k\",{\"id\":\"i$k\",\"title\":\"Item $k\"},"; done
  printf '{"sidebar":{"containers":[{"global":{}},{"spaces":[%s],"items":[%s],"topAppsContainerIDs":[]}]},"firebaseSyncState":{"syncData":{"orderedSpaceIDs":{"value":["s1"]},"spaceModels":["x"],"items":["y"]},"lastSyncedTimestamp":12345},"sidebarSyncState":{},"version":1}\n' \
    "${spaces%,}" "${items%,}" | g_write "$f"
}
g_mkdir "$LIFEBOAT_DATA/User Data/Default"
echo "synthetic" | g_write "$LIFEBOAT_DATA/User Data/Default/Login Data"
make_sidebar "$LIFEBOAT_DATA/StorableSidebar.json" 3 12
g_ditto "$GENUINE" "$LIFEBOAT_APP"

# Synthetic Firebase config (suffixed name, as browsers save repeat downloads).
CFG="$T/GoogleService-Info (1).plist"
inside_T "$CFG"
plutil -create xml1 "$CFG"
plutil -insert BUNDLE_ID -string company.thebrowser.Browser "$CFG"
plutil -insert PROJECT_ID -string lifeboat-test-project "$CFG"
plutil -insert API_KEY -string synthetic "$CFG"
export CFG

# run_lb <log> <args...>: run lifeboat (settings checked first); output to logs/<log>.
run_lb() {
  local log="$T/logs/$1"; shift
  t_guard_env; inside_T "$log"
  bash "$LB" "$@" > "$log" 2>&1 || true
}
# sourced <code>: run lifeboat's functions (with overrides) in a separate bash.
sourced() {
  t_guard_env
  bash -c 'export LIFEBOAT_NO_MAIN=1; source "$1"; source "$2"; set -euo pipefail; eval "$3"' _ "$LB" "$LIB" "$1"
}
# run_sourced <log> <code>: the same, output to logs/<log>.
run_sourced() {
  local log="$T/logs/$1"
  inside_T "$log"
  sourced "$2" > "$log" 2>&1 || true
}
sidebar_check() { SIDEBAR_FILE="$1" sourced 'sidebar_js check "$SIDEBAR_FILE"' 2>/dev/null; }
backups() { local d n=0; for d in "$HOME"/Arc-Lifeboat-Backup-*; do if [[ -f "$d/LIFEBOAT-BACKUP-COMPLETE" ]]; then n=$((n + 1)); fi; done; echo "$n"; }

echo
echo "Scratch folder: $T"
echo

# --- 1. Syntax ---------------------------------------------------------------------------
check "syntax" bash -n "$LB"

# --- 2. Refusals while Arc runs, and when the check fails -------------------------------------
start_fake_arc
run_lb 2a backup;                     check "backup refuses while Arc runs" has "$T/logs/2a" "Arc is running"
run_lb 2b install "$CFG";             check "install refuses while Arc runs" has "$T/logs/2b" "Arc is running"
run_lb 2c restore-sidebar --yes;      check "restore refuses (no backup yet)" has "$T/logs/2c" "No complete backup"
stop_fake_arc
LIFEBOAT_PROCESS='[' run_lb 2d backup; check "probe error refuses" has "$T/logs/2d" "Could not check whether Arc is running"
check "no backup created so far" [ "$(backups)" = 0 ]

# --- 3. A complete backup ------------------------------------------------------------------------
run_lb 3 backup
check "backup completes" has "$T/logs/3" "Backup complete"
B1="$(t_latest_backup)" || exit 3
check "backup has its marker" test -f "$B1/LIFEBOAT-BACKUP-COMPLETE"
check "backup folder is private (700)" [ "$(stat -f '%Lp' "$B1")" = 700 ]
check "backup counted 3 spaces, 12 items" has "$B1/LIFEBOAT-BACKUP-COMPLETE" "items=12"

# --- 4. Interrupted backup ---------------------------------------------------------------------
sleep 1
t_guard_env; inside_T "$T/logs/4"
bash "$LB" backup > "$T/logs/4" 2>&1 & P=$!
for _ in $(seq 1 400); do nothing_matches "$HOME"/.arc-lifeboat-backup.* || break; sleep 0.1; done
sleep 0.3; kill -TERM "$P" || true; wait "$P" || true
check "interrupted backup: still exactly one backup" [ "$(backups)" = 1 ]
check "interrupted backup: staging discarded" nothing_matches "$HOME"/.arc-lifeboat-backup.*

# --- 5. Arc opened during a backup ---------------------------------------------------------------
sleep 1
t_guard_env; inside_T "$T/logs/5"
bash "$LB" backup > "$T/logs/5" 2>&1 & P=$!
for _ in $(seq 1 400); do nothing_matches "$HOME"/.arc-lifeboat-backup.* || break; sleep 0.1; done
start_fake_arc; wait "$P" || true; stop_fake_arc
check "Arc opened during backup: refused" has "$T/logs/5" "Arc was opened during the backup"
check "Arc opened during backup: still one backup" [ "$(backups)" = 1 ]

# --- 6. A marked backup is checked again before use --------------------------------------------------
APPB="$(t_app_in "$B1")" || exit 3
g_mv "$APPB" "$T/aside/"
run_lb 6a restore-sidebar --yes;  check "backup without its app: restore refuses" has "$T/logs/6a" "no longer checks out"
run_lb 6b install "$CFG";         check "backup without its app: install refuses" has "$T/logs/6b" "no longer checks out"
g_mv "$T/aside/$(basename "$APPB")" "$B1/"
g_cp "$B1/Arc/StorableSidebar.json" "$T/aside/sidebar.keep"
echo '{"sidebar":{"containers":5}}' | g_write "$B1/Arc/StorableSidebar.json"
g_cp "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/current.keep"
run_lb 6c restore-sidebar --yes;  check "malformed backup sidebar: restore refuses" has "$T/logs/6c" "no longer checks out"
check "malformed backup sidebar: current sidebar unchanged" same "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/current.keep"
g_cp "$T/aside/sidebar.keep" "$B1/Arc/StorableSidebar.json"

# --- 7. Bundle comparison (manifests) -------------------------------------------------------------
g_ditto "$GENUINE" "$T/patched/Arc.app"
g_cp "$CFG" "$T/patched/Arc.app/Contents/Resources/GoogleService-Info.plist"
g_mkdir "$T/w1" "$T/w2" "$T/w3" "$T/w4"
check "manifest: config-only change accepted" \
  sourced 'only_config_changed "$GENUINE" "$T/patched/Arc.app" "$T/w1"'
# A metadata pass that fails (exit 1) while a valid config change is present.
check "manifest: failed metadata pass fails closed" fails sourced '
  xargs() { if [[ "$*" == *stat* ]]; then command xargs "$@"; return 1; fi; command xargs "$@"; }
  only_config_changed "$GENUINE" "$T/patched/Arc.app" "$T/w2"' 2>/dev/null
# Both metadata passes silently omit the same subtree.
check "manifest: metadata pass missing a subtree fails closed" fails sourced '
  xargs() { if [[ "$*" == *stat* ]]; then tr "\0" "\n" | grep -v Sparkle | tr "\n" "\0" | command xargs "$@"; return 0; fi; command xargs "$@"; }
  only_config_changed "$GENUINE" "$T/patched/Arc.app" "$T/w3"' 2>/dev/null
echo x | g_write "$T/patched/Arc.app/Contents/Resources/extra.txt"
check "manifest: extra file rejected" fails sourced 'only_config_changed "$GENUINE" "$T/patched/Arc.app" "$T/w4"' 2>/dev/null
g_mv "$T/patched/Arc.app/Contents/Resources/extra.txt" "$T/aside/extra.txt"

# --- 8. Install, end to end -------------------------------------------------------------------------
run_lb 8 install "$CFG"
check "install completes" has "$T/logs/8" "Installed"
check "install: config points at the test project" [ "$(plutil -extract PROJECT_ID raw -o - "$LIFEBOAT_APP/Contents/Resources/GoogleService-Info.plist")" = lifeboat-test-project ]
check "install: version 1.167.1" [ "$(plutil -extract CFBundleShortVersionString raw -o - "$LIFEBOAT_APP/Contents/Info.plist")" = 1.167.1 ]
check "install: updates off (test domain)" [ "$(defaults read "$LIFEBOAT_PREFS_DOMAIN" SUEnableAutomaticChecks)" = 0 ]
check "install: no staging left beside the app" nothing_matches "$T/Applications"/.lifeboat-staging.*
check "install: says Sign in, not Create account" has "$T/logs/8" 'Choose "Sign in"'

# put_back_by_hand: what the message tells the user to do, on the scratch copy.
put_back_by_hand() {
  local stg
  stg="$(first_match "$T/Applications"/.lifeboat-staging.*)"
  [[ -n "$stg" && -d "$stg/Arc.previous.app" ]] || t_fatal "no kept previous app to put back; stopping"
  if [[ -e "$LIFEBOAT_APP" ]]; then g_mv "$LIFEBOAT_APP" "$T/aside/new-not-used.$RANDOM.app"; fi
  g_mv "$stg/Arc.previous.app" "$LIFEBOAT_APP"
  g_mv "$stg" "$T/aside/$(basename "$stg")"
}
PREV_MARK="$LIFEBOAT_APP/Contents/Resources/lifeboat-test-previous"
echo "previous-marker" | g_write "$PREV_MARK"

# --- 9. Install: verification fails and the move back fails ----------------------------------------------
run_sourced 9 '
  EVENTS=1
  installed_ok() { return 1; }
  mv() { if [[ "$1" == *Arc.previous.app && "$2" == "$LIFEBOAT_APP" ]]; then return 1; fi; command mv "$@"; }
  cmd_install "$CFG"'
check "verify fails + move back fails: stops" has "$T/logs/9" "did not finish"
STG="$(first_match "$T/Applications"/.lifeboat-staging.*)"
check "verify fails + move back fails: staging kept" test -d "${STG:-/nonexistent}"
check "verify fails + move back fails: previous app kept in staging" test -f "${STG:-/nonexistent}/Arc.previous.app/Contents/Resources/lifeboat-test-previous"
check "verify fails + move back fails: tells the path" has "$T/logs/9" "previous Arc is kept at"
check "verify fails + move back fails: events name the stage and the kept app" bash -c 'grep -qx "@lifeboat result failed_stage=put_back" "$1" && grep -q "^@lifeboat result previous_app=.*/Arc.previous.app$" "$1"' _ "$T/logs/9"
put_back_by_hand
check "manual put-back restores the previous app" test -f "$PREV_MARK"

# --- 9b. Install: the run ends right after the old app is moved out --------------------------------------
run_sourced 9b '
  mv() { command mv "$@" || return; if [[ "$1" == "$LIFEBOAT_APP" && "$2" == *Arc.previous.app ]]; then exit 9; fi; }
  cmd_install "$CFG"'
STG="$(first_match "$T/Applications"/.lifeboat-staging.*)"
check "exit after first move: staging kept" test -d "${STG:-/nonexistent}"
check "exit after first move: previous app kept in staging" test -f "${STG:-/nonexistent}/Arc.previous.app/Contents/Resources/lifeboat-test-previous"
check "exit after first move: tells the path" has "$T/logs/9b" "previous Arc is kept at"
put_back_by_hand
check "exit after first move: manual put-back restores the previous app" test -f "$PREV_MARK"

# --- 10. Install: verification fails, rollback succeeds -------------------------------------------------------
run_sourced 10 '
  installed_ok() { return 1; }
  cmd_install "$CFG"'
check "verify fails + rollback: previous back in place" has "$T/logs/10" "Your previous Arc is back in place"
check "verify fails + rollback: previous app is the installed one" test -f "$PREV_MARK"
check "verify fails + rollback: staging cleaned" nothing_matches "$T/Applications"/.lifeboat-staging.*

# --- 10b. Install: no folder can be made beside the app (as when macOS blocks it) ---------------------------
run_sourced 10b '
  EVENTS=1
  mktemp() { if [[ "$*" == *.lifeboat-staging.* ]]; then return 1; fi; command mktemp "$@"; }
  cmd_install "$CFG"'
check "staging denied: stops, stage named" has "$T/logs/10b" "@lifeboat result failed_stage=staging"
check "staging denied: previous app untouched" test -f "$PREV_MARK"
check "staging denied: nothing left beside the app" nothing_matches "$T/Applications"/.lifeboat-staging.*

# --- 10c. Install: Arc is opened right after the new app is in place ----------------------------------------
run_sourced 10c '
  EVENTS=1
  installed_ok() { "$FAKE" 600 & echo $! | g_write "$T/fake2.pid"; sleep 0.3; [[ "$(plist_get "$ARC_APP/$CONFIG_IN_APP" PROJECT_ID)" == "$1" ]]; }
  cmd_install "$CFG"'
kill "$(cat "$T/fake2.pid")" 2>/dev/null || true; sleep 0.2
check "Arc opened after install: installed" has "$T/logs/10c" "@lifeboat result installed_project=lifeboat-test-project"
check "Arc opened after install: updates reported as skipped" has "$T/logs/10c" "@lifeboat result updates=skipped"
check "Arc opened after install: not reported as off" lacks "$T/logs/10c" "@lifeboat result updates=off"

# --- 11. Restore -----------------------------------------------------------------------------------------------
LIVE="$LIFEBOAT_DATA/StorableSidebar.json"
make_sidebar "$LIVE" 1 2     # what Arc makes for a new account
g_cp "$LIVE" "$T/aside/empty.keep"
t_guard_env; inside_T "$T/logs/11a"
bash "$LB" restore-sidebar < /dev/null > "$T/logs/11a" 2>&1 || true
check "restore without terminal or --yes: refuses" has "$T/logs/11a" "Needs confirmation"
check "restore without confirmation: sidebar unchanged" same "$LIVE" "$T/aside/empty.keep"
check "restore without confirmation: no staged file left" nothing_matches "$LIFEBOAT_DATA"/.StorableSidebar.json.lifeboat-*

run_sourced 11b '
  confirm_restore() { "$FAKE" 600 & echo $! | g_write "$T/fake.pid"; sleep 0.3; }
  cmd_restore_sidebar --yes'
kill "$(cat "$T/fake.pid")" 2>/dev/null || true; sleep 0.2
check "Arc opened before the final rename: refuses" has "$T/logs/11b" "Arc is running"
check "Arc opened before the final rename: sidebar unchanged" same "$LIVE" "$T/aside/empty.keep"

# The prompt is replaced (in a separate bash, as for 11b) by a step in which "the
# user" (Arc, really) changes the live sidebar, and Arc is closed again by the
# time they confirm.
make_sidebar "$T/aside/edited.json" 2 5
run_sourced 11d '
  confirm_restore() { g_write "$ARC_DATA/StorableSidebar.json" < "$T/aside/edited.json"; }
  cmd_restore_sidebar'
check "sidebar changed during the prompt: refuses" has "$T/logs/11d" "changed while you were confirming"
check "sidebar changed during the prompt: the new bytes are kept" same "$LIVE" "$T/aside/edited.json"
check "sidebar changed during the prompt: no staged file left" nothing_matches "$LIFEBOAT_DATA"/.StorableSidebar.json.lifeboat-*
run_sourced 11e '
  confirm_restore() { g_mv "$ARC_DATA/StorableSidebar.json" "$T/aside/removed.json"; }
  cmd_restore_sidebar'
check "sidebar removed during the prompt: refuses" has "$T/logs/11e" "changed while you were confirming"
check "sidebar removed during the prompt: nothing put in its place" nothing_matches "$LIVE"
run_sourced 11f '
  confirm_restore() { g_cp "$T/aside/edited.json" "$ARC_DATA/StorableSidebar.json"; }
  cmd_restore_sidebar'
check "sidebar appeared during the prompt: refuses" has "$T/logs/11f" "appeared while you were confirming"
check "sidebar appeared during the prompt: the new bytes are kept" same "$LIVE" "$T/aside/edited.json"
KEEPS="$(ls "$LIFEBOAT_DATA" | grep -c '^StorableSidebar\.json\.before-lifeboat-' || true)"
check "safety copies have unique names (one per run that had a sidebar)" [ "$KEEPS" = 4 ]

g_cp "$T/aside/empty.keep" "$LIVE"
LIFEBOAT_EVENTS=1 run_lb 11c restore-sidebar --yes
check "restore --yes: restored 3 spaces, 12 items" has "$T/logs/11c" "Restored on this Mac: 3 spaces, 12 items"
check "restore: sync memory reset" [ "$(sidebar_check "$LIVE")" = "3 12 reset" ]
KEEP_NAME="$(sed -n 's/.*Current sidebar kept as: //p' "$T/logs/11c" | tail -1)"
check "restore: previous sidebar kept" same "$LIFEBOAT_DATA/${KEEP_NAME:-none}" "$T/aside/empty.keep"
check "restore: remote step comes after the local restore" bash -c "awk '/Restored on this Mac/{r=NR} /Before you open Arc/{b=NR} END{exit !(r && b && r < b)}' '$T/logs/11c'"
check "restore: no staged file left" nothing_matches "$LIFEBOAT_DATA"/.StorableSidebar.json.lifeboat-*
check "restore events: result lines for the app" bash -c 'grep -qx "@lifeboat result restored_spaces=3" "$1" && grep -qx "@lifeboat result restored_items=12" "$1" && grep -q "^@lifeboat result kept=/" "$1"' _ "$T/logs/11c"
check "no event lines without LIFEBOAT_EVENTS" lacks "$T/logs/8" "@lifeboat"

# --- 12. Rules, cleanup, probe ------------------------------------------------------------------------------------
run_lb 12a rules 'abc"; allow';                    check "rules: rejects a bad UID" has "$T/logs/12a" "doesn't look like"
run_lb 12b rules AbCdEfGhIjKlMnOpQrSt1234
check "rules: pins the UID" has "$T/logs/12b" 'request.auth.uid == "AbCdEfGhIjKlMnOpQrSt1234"'
run_lb 12e firebase-guide
check "guide: no rule open to any signed-in account" lacks "$T/logs/12e" "if request.auth != null;"
check "guide: sign-ups off before the account exists" bash -c "awk '/Enable create \\(sign-up\\)/{s=NR} /Add user/{a=NR} END{exit !(s && a && s < a)}' '$T/logs/12e'"
g_mkdir "$HOME/.arc-lifeboat-backup.leftover"
run_lb 12c cleanup;                                check "cleanup lists a leftover" has "$T/logs/12c" ".arc-lifeboat-backup.leftover"
check "cleanup deletes nothing" test -d "$HOME/.arc-lifeboat-backup.leftover"
LIFEBOAT_UPDATE_HOST=nothing.invalid run_lb 12d lock-updates
check "probe: unresolvable host reported as unknown" has "$T/logs/12d" "name lookup failed"
LIFEBOAT_EVENTS=1 run_lb 12f status
check "status events: installed, not the original, closed" bash -c 'grep -qx "@lifeboat status arc_installed=1" "$1" && grep -qx "@lifeboat status arc_original=0" "$1" && grep -qx "@lifeboat status arc_running=closed" "$1"' _ "$T/logs/12f"
check "status events: sidebar and backup counts" bash -c 'grep -qx "@lifeboat status sidebar_spaces=3" "$1" && grep -qx "@lifeboat status backup_spaces=3" "$1" && grep -qx "@lifeboat status backup_items=12" "$1"' _ "$T/logs/12f"

# --- Done -----------------------------------------------------------------------------------------------------------
echo
echo "$PASS passed, $FAIL failed. Scratch folder (logs in logs/): $T   Guard self-tests: $G"
[[ "$FAIL" == 0 ]]
