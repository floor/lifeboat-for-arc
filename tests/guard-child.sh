#!/usr/bin/env bash
# One guard self-test, run by tests/run.sh in a separate process. Not for use
# by hand.
#
#   bash guard-child.sh <lib.sh> <sentinel> <scenario>
#
# The sentinel is a file outside this child's scratch folder (but inside the
# temp folder). Once "stub_writes" has run, mkdir, mv, cp, ditto and ln only
# append a line to the sentinel instead of writing, so any write the guard
# lets through changes the sentinel. Every refusing scenario must stop
# (exit 3) with the sentinel unchanged.
set -euo pipefail
LIB="$1" SENT="$2" SCENARIO="$3"
OUTSIDE="$(dirname "$SENT")"           # under the temp folder, outside T
source "$LIB"

record() { printf 'WRITE %s\n' "$*" >> "$SENT"; }
stub_writes() {
  mkdir() { record mkdir "$@"; }
  mv() { record mv "$@"; }
  cp() { record cp "$@"; }
  ditto() { record ditto "$@"; }
  ln() { record ln "$@"; }
}
reached_end() { record "reached the end of $SCENARIO"; exit 0; }

case "$SCENARIO" in
  # Scratch folder allocation.
  alloc-fails)   stub_writes; mktemp() { return 1; };                      t_setup_scratch; reached_end ;;
  alloc-empty)   stub_writes; mktemp() { return 0; };                      t_setup_scratch; reached_end ;;
  alloc-outside) stub_writes; mktemp() { printf '%s\n' "$OUTSIDE"; };      t_setup_scratch; reached_end ;;
  alloc-root)    stub_writes; mktemp() { printf '/\n'; };                  t_setup_scratch; reached_end ;;
  alloc-relative) stub_writes; mktemp() { printf 'lifeboat-tests.x\n'; };  t_setup_scratch; reached_end ;;

  # Backup lookups (scratch set up for real first, inside this child's T).
  missing-backup)
    t_setup_scratch; stub_writes
    B="$(t_latest_backup)" || exit 3
    A="$(t_app_in "$B")" || exit 3
    g_mv "$A" "$T/aside/"
    reached_end ;;
  empty-backup-path)
    t_setup_scratch; stub_writes
    A="$(t_app_in "")" || exit 3
    g_mv "$A" "$T/aside/"
    reached_end ;;

  # Writes aimed outside T (scratch set up for real; real writes from here).
  write-outside)   t_setup_scratch; printf 'x\n' | g_write "$SENT"; reached_end ;;
  move-outside)    t_setup_scratch; g_mv "$SENT" "$T/aside/taken"; reached_end ;;
  dotdot)          t_setup_scratch; printf 'x\n' | g_write "$T/../../$(basename "$SENT")"; reached_end ;;
  symlink-leaf)    t_setup_scratch; command ln -s "$SENT" "$T/link"; printf 'x\n' | g_write "$T/link"; reached_end ;;
  symlink-folder)  t_setup_scratch; command ln -s "$OUTSIDE" "$T/linkdir"; printf 'x\n' | g_write "$T/linkdir/$(basename "$SENT")"; reached_end ;;

  # Settings that point outside T.
  env-app-unset)   t_setup_scratch; unset LIFEBOAT_APP; t_guard_env; reached_end ;;
  env-app-outside) t_setup_scratch; LIFEBOAT_APP="$OUTSIDE/Arc.app"; t_guard_env; reached_end ;;
  env-home)        t_setup_scratch; HOME="$OUTSIDE"; t_guard_env; reached_end ;;
  env-prefs)       t_setup_scratch; LIFEBOAT_PREFS_DOMAIN=company.example.test; t_guard_env; reached_end ;;
  env-process)     t_setup_scratch; LIFEBOAT_PROCESS=Arc; t_guard_env; reached_end ;;

  # Control: a write inside T goes through, and the sentinel stays unchanged.
  control)
    t_setup_scratch
    printf 'ok\n' | g_write "$T/aside/control"
    [[ "$(cat "$T/aside/control")" == ok ]]
    echo "control ok"
    exit 0 ;;

  *) echo "unknown scenario: $SCENARIO" >&2; exit 64 ;;
esac
