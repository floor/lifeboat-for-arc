#!/usr/bin/env bash
# End-to-end test of Lifeboat.app on scratch data, with the fake Firebase layer.
#
# The built app runs in scratch mode: every LIFEBOAT_* path points into a
# scratch folder (checked by the same guards as tests/run.sh, and again by the
# app itself), the Firebase layer is the fake one (no Google, no network), and
# "autopilot" clicks through the screens. The app runs the real bundled script,
# so backup, install and restore really happen, on scratch copies.
#
#   bash app/build.sh
#   LIFEBOAT_RELEASE_ZIP=~/Downloads/Arc-1.167.1-88217.zip bash tests/app.sh
#
# LIFEBOAT_RELEASE_ZIP is required: a local copy of the Arc release (nothing is
# downloaded). Every other LIFEBOAT_* setting from the calling shell is dropped.
# It runs the guard self-tests first and stops if any fails. Several minutes
# (three installs). Nothing is deleted; the scratch folder is printed at the end.
# Every check looks inside the scratch folder only.
set -euo pipefail
trap 'echo "STOPPED: line $LINENO failed (exit $?)." >&2' ERR

HERE="$(cd "$(dirname "$0")" && pwd -P)"
LB="$HERE/../lifeboat"
LIB="$HERE/lib.sh"
APPBIN="$HERE/../app/build/Lifeboat.app/Contents/MacOS/Lifeboat"
[[ -f "$LB" && -f "$LIB" && -x "$APPBIN" ]] || { echo "STOPPED: build the app first (bash app/build.sh)." >&2; exit 3; }
ZIP="${LIFEBOAT_RELEASE_ZIP:-}"
[[ "$ZIP" == /* && -f "$ZIP" ]] || { echo "STOPPED: set LIFEBOAT_RELEASE_ZIP to a local copy of the Arc release zip." >&2; exit 3; }
for v in $(compgen -e); do
  if [[ "$v" == LIFEBOAT_* ]]; then unset "$v"; fi
done
source "$LIB"
unset T

echo "Guard self-tests:"
bash "$HERE/run.sh" --guards-only | tail -1
PASS=0
FAIL=0
check() {
  local name="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); printf 'PASS  %s\n' "$name"
  else FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$name"; fi
}
has() { grep -q -- "$2" "$1"; }
lacks() { ! grep -q -- "$2" "$1"; }
value() { sed -n "s/^$2=//p" "$1" | head -1; }

t_setup_scratch
export LIFEBOAT_SCRATCH_ROOT="$T" LIFEBOAT_FAKE_FIREBASE=1
export LIFEBOAT_RELEASE_ZIP="$ZIP"
g_unzip "$ZIP" "$T/fixture/unpacked"
[[ -d "$T/fixture/unpacked/Arc.app" ]] || t_fatal "no Arc.app in the zip"

make_sidebar() { # <file> <spaces> <items>
  local f="$1" s="$2" i="$3" k spaces="" items=""
  for ((k = 1; k <= s; k++)); do spaces+="\"s$k\",{\"id\":\"s$k\",\"title\":\"Space $k\"},"; done
  for ((k = 1; k <= i; k++)); do items+="\"i$k\",{\"id\":\"i$k\",\"title\":\"Item $k\"},"; done
  printf '{"sidebar":{"containers":[{"global":{}},{"spaces":[%s],"items":[%s],"topAppsContainerIDs":[]}]},"firebaseSyncState":{"syncData":{"orderedSpaceIDs":{"value":["s1"]},"spaceModels":["x"],"items":["y"]},"lastSyncedTimestamp":12345},"sidebarSyncState":{},"version":1}\n' \
    "${spaces%,}" "${items%,}" | g_write "$f"
}
sidebar_check() { bash -c 'LIFEBOAT_NO_MAIN=1 source "$1"; sidebar_js check "$2"' _ "$LB" "$1" 2>/dev/null || true; }
project_of() { plutil -extract PROJECT_ID raw -o - "$LIFEBOAT_APP/Contents/Resources/GoogleService-Info.plist" 2>/dev/null || true; }

g_mkdir "$LIFEBOAT_DATA/User Data/Default"
echo "synthetic" | g_write "$LIFEBOAT_DATA/User Data/Default/Login Data"
make_sidebar "$LIFEBOAT_DATA/StorableSidebar.json" 3 12
g_ditto "$T/fixture/unpacked/Arc.app" "$LIFEBOAT_APP"
APP_LOGS="$HOME/Library/Logs/Lifeboat"

# run_app <name> <autopilot mode> [fake firebase mode]: one run of the app.
run_app() {
  local name="$1" mode="$2" fb="${3:-normal}" pid n=0 rc=0
  export LIFEBOAT_FAKE_FIREBASE_LOG="$T/logs/$name.firebase"
  export LIFEBOAT_AUTOPILOT_RESULT="$T/logs/$name.result"
  export LIFEBOAT_FAKE_FIREBASE_MODE="$fb"
  t_guard_env
  inside_T "$LIFEBOAT_FAKE_FIREBASE_LOG"; inside_T "$LIFEBOAT_AUTOPILOT_RESULT"; inside_T "$T/logs/$name.out"
  LIFEBOAT_AUTOPILOT="$mode" "$APPBIN" > "$T/logs/$name.out" 2>&1 & pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; n=$((n + 1))
    if (( n > 900 )); then kill "$pid" || true; echo "app run $name timed out" >&2; break; fi
  done
  wait "$pid" || rc=$?
  echo "$rc" | g_write "$T/logs/$name.exit"
}

echo
echo "Scratch folder: $T"
echo

# --- 1. First run: backup, install, spaces fine -------------------------------------------
run_app 1 spaces-ok
R="$T/logs/1.result"
check "run 1: finished" [ "$(value "$R" screen)" = finished ]
P1="$(value "$R" project)"
check "run 1: backup and install done" bash -c 'grep -q "backup=done" "$1" && grep -q "install=done" "$1"' _ "$R"
check "run 1: installed Arc points at the new project" [ "$(project_of)" = "$P1" ]
check "run 1: a complete backup was made" bash -c 'ls -d "$1"/Arc-Lifeboat-Backup-*/LIFEBOAT-BACKUP-COMPLETE >/dev/null 2>&1' _ "$HOME"
check "run 1: updates off (test domain)" [ "$(defaults read "$LIFEBOAT_PREFS_DOMAIN" SUEnableAutomaticChecks)" = 0 ]
check "run 1: rules pinned to the account" has "$T/logs/1.firebase" "pinned=true"
check "run 1: sidebar copy left alone" lacks "$T/logs/1.firebase" "listSidebarCopy"
check "run 1: signed out last" [ "$(tail -1 "$T/logs/1.firebase")" = "signOut stored=true" ]
check "run 1: terms page and providers page opened (scratch: logged only)" \
  bash -c 'grep -hq "would open https://console.firebase.google.com/$" "$1"/*.log && grep -hq "/authentication/providers" "$1"/*.log' _ "$APP_LOGS"
check "run 1: the password is not in the app log" bash -c '! grep -rq "test-password-123" "$1"' _ "$APP_LOGS"
check "run 1: the config file was removed after install" test ! -e "$HOME/Library/Application Support/Lifeboat/GoogleService-Info.plist"

# --- 2. Arc started empty: second run brings the spaces back ------------------------------------
make_sidebar "$LIFEBOAT_DATA/StorableSidebar.json" 1 2       # what Arc makes for a new account
g_cp "$LIFEBOAT_DATA/StorableSidebar.json" "$T/aside/empty.json"
run_app 2 full
R="$T/logs/2.result"
P2="$(value "$R" project)"
check "run 2: finished" [ "$(value "$R" screen)" = finished ]
check "run 2: Arc already changed, earlier backup used" has "$R" "backup=skipped"
check "run 2: installed Arc points at the second project" bash -c '[ -n "$1" ] && [ "$1" != "$2" ] && [ "$3" = "$1" ]' _ "$P2" "$P1" "$(project_of)"
check "run 2: spaces back, sync memory reset" [ "$(sidebar_check "$LIFEBOAT_DATA/StorableSidebar.json")" = "3 12 reset" ]
check "run 2: the empty sidebar was kept aside" bash -c 'for f in "$1"/StorableSidebar.json.before-lifeboat-*; do cmp -s "$f" "$2" && exit 0; done; exit 1' _ "$LIFEBOAT_DATA" "$T/aside/empty.json"
check "run 2: the backup shown is the one restored" \
  bash -c 'grep -hq "\$ lifeboat restore-sidebar --yes $2/Arc-Lifeboat-Backup-" "$1"/*.log' _ "$APP_LOGS" "$HOME"
check "run 2: listed first, then deleted only the listed documents" \
  bash -c 'grep -A1 -x "listSidebarCopy $2 sync/sidebar/FakeUid0123456789abcdefXYZ" "$1" | grep -qx "deleteSidebarDocuments $2 sync/sidebar/FakeUid0123456789abcdefXYZ n=2 fakeA,fakeB"' _ "$T/logs/2.firebase" "$P2"
check "run 2: looked again after the delete" bash -c '[ "$(grep -c "^listSidebarCopy" "$1")" = 2 ]' _ "$T/logs/2.firebase"
check "run 2: the documents were saved whole in the backup first" \
  bash -c 'f="$(sed -n "s/^export=//p" "$1")"; case "$f" in "$2"/Arc-Lifeboat-Backup-*/firestore-sidebar-*.json) ;; *) exit 1 ;; esac; [ "$(stat -f %Lp "$f")" = 600 ] && grep -q "\"Research\"" "$f"' _ "$R" "$HOME"
check "run 2: no cloud warning (the copy is gone)" has "$R" "^cloud=$"
check "run 2: signed out last" [ "$(tail -1 "$T/logs/2.firebase")" = "signOut stored=true" ]

# --- 3. Cancel at the sign-in step --------------------------------------------------------------
BEFORE="$(project_of)"
run_app 3 cancel-at-sign-in
check "run 3: cancelled" [ "$(value "$T/logs/3.result" screen)" = cancelled ]
check "run 3: Arc unchanged" [ "$(project_of)" = "$BEFORE" ]
check "run 3: no project created, sign-out still called" bash -c '! grep -q createProject "$1" && [ "$(tail -1 "$1")" = "signOut stored=false" ]' _ "$T/logs/3.firebase"

# --- 4. Failure in the middle ------------------------------------------------------------------
run_app 4 full fail-database
check "run 4: failed with the reason" bash -c 'grep -qx "screen=failed" "$1" && grep -qx "message=Fake database failure." "$1"' _ "$T/logs/4.result"
check "run 4: Arc unchanged" [ "$(project_of)" = "$BEFORE" ]
check "run 4: signed out" [ "$(tail -1 "$T/logs/4.firebase")" = "signOut stored=true" ]

# --- 5. The app refuses test settings that point outside the scratch folder ---------------------
OUTSIDE="$(dirname "$T")/lifeboat-app-outside-$$"     # never created
inside_T "$T/logs/5.out"
rc=0
LIFEBOAT_APP="$OUTSIDE/Arc.app" LIFEBOAT_AUTOPILOT=full LIFEBOAT_FAKE_FIREBASE_LOG="$T/logs/5.firebase" \
  LIFEBOAT_AUTOPILOT_RESULT="$T/logs/5.result" "$APPBIN" > "$T/logs/5.out" 2>&1 || rc=$?
check "run 5: refused to start (exit 3)" [ "$rc" = 3 ]
check "run 5: says why" has "$T/logs/5.out" "outside the scratch folder"
check "run 5: did nothing" bash -c '[ ! -e "$1" ] && [ ! -e "$2" ] && [ ! -e "$3" ]' _ "$T/logs/5.firebase" "$T/logs/5.result" "$OUTSIDE"


# --- 6, 7. Quit (Cmd-Q) and close the window while signing in ----------------------------------
for run in 6:quit 7:close; do
  n="${run%%:*}"; how="${run#*:}"
  BEFORE="$(project_of)"
  run_app "$n" "$how-during-sign-in" normal,slow-signin
  R="$T/logs/$n.result"
  check "run $n ($how while signing in): stopped as cancelled" [ "$(value "$R" screen)" = cancelled ]
  check "run $n: the app ended by itself (exit 0)" [ "$(cat "$T/logs/$n.exit")" = 0 ]
  check "run $n: signed out before quitting" [ "$(tail -1 "$T/logs/$n.firebase")" = "signOut stored=true" ]
  check "run $n: the sign-out report is clean" has "$R" "^signout=signedOut removed=true"
  check "run $n: nothing created, Arc unchanged" bash -c '! grep -q createProject "$1" && [ "$2" = "$3" ]' _ "$T/logs/$n.firebase" "$BEFORE" "$(project_of)"
done

# --- 8. A sign-in left by an earlier run is signed out at start ---------------------------------
run_app 8 cancel-at-sign-in stale
check "run 8: signed out first, before anything else" [ "$(head -1 "$T/logs/8.firebase")" = "signOut stored=true" ]
check "run 8: then cancelled as asked" [ "$(value "$T/logs/8.result" screen)" = cancelled ]

# --- 9. The copy in the database cannot be accounted for: nothing is deleted --------------------
make_sidebar "$LIFEBOAT_DATA/StorableSidebar.json" 1 2
run_app 9 full normal,remote-uncertain
R="$T/logs/9.result"
check "run 9: finished" [ "$(value "$R" screen)" = finished ]
check "run 9: spaces back on this Mac" [ "$(sidebar_check "$LIFEBOAT_DATA/StorableSidebar.json")" = "3 12 reset" ]
check "run 9: listed, deleted nothing" bash -c 'grep -q "^listSidebarCopy" "$1" && ! grep -q "^deleteSidebarDocuments" "$1"' _ "$T/logs/9.firebase"
check "run 9: the manual steps were shown" bash -c 'grep -hq "Screen: remoteManual" "$1"/*.log' _ "$APP_LOGS"
check "run 9: the final screen says not to open Arc yet" has "$R" "^cloud=.*don't open Arc yet"
check "run 9: the warning is kept for the next start" \
  has "$HOME/Library/Application Support/Lifeboat/reminder.txt" "don't open Arc yet"

echo
echo "$PASS passed, $FAIL failed. Scratch folder: $T"
[[ "$FAIL" == 0 ]]
