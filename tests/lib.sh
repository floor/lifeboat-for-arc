# Guards for tests/run.sh. Sourced; it only defines functions.
#
# The harness must never write outside its own scratch folder T. Everything
# here fails closed: on any doubt it stops the whole run (exit 3) before the
# write happens. Note that a failure inside $(...) only ends that subshell, so
# every caller writes `x="$(t_fn ...)" || exit 3`.
#
# The write helpers below call mkdir, mv, cp, ditto and ln by their plain names
# (never `command mkdir`), so the guard self-tests can replace them.

t_fatal() { printf 'STOPPED (test guard): %s\n' "$*" >&2; exit 3; }

# The temp folder, resolved. Never empty, never "/".
t_temp_root() {
  local r
  r="$(cd "${TMPDIR:-/tmp}" && pwd -P)" || t_fatal "cannot resolve the temp folder"
  [[ -n "$r" && "$r" == /* && "$r" != / ]] || t_fatal "unusable temp folder: '$r'"
  printf '%s\n' "$r"
}

# t_alloc_root <name>: a new folder directly under the temp folder; prints its
# resolved path. Refuses an empty, relative, missing or misplaced result.
t_alloc_root() {
  local root t r
  root="$(t_temp_root)" || exit 3
  t="$(mktemp -d "$root/$1.XXXXXX")" || t_fatal "could not create the scratch folder"
  [[ -n "$t" ]] || t_fatal "the scratch folder path is empty"
  [[ "$t" == /* ]] || t_fatal "the scratch folder path is not absolute: '$t'"
  [[ -d "$t" && ! -L "$t" ]] || t_fatal "the scratch folder is not a plain folder: $t"
  r="$(cd "$t" && pwd -P)" || t_fatal "cannot resolve the scratch folder: $t"
  [[ "$(dirname "$r")" == "$root" ]] || t_fatal "the scratch folder is not directly under $root: $r"
  [[ "$(basename "$r")" == "$1".* ]] || t_fatal "unexpected scratch folder name: $r"
  printf '%s\n' "$r"
}

# inside_T <path>: stop unless <path> resolves to somewhere inside $T.
# The deepest existing folder on the path is resolved (symlinks followed), the
# rest is appended. A path with . or .. parts, or whose last part is a symlink,
# is refused outright.
inside_T() {
  local p="${1:-}" dir tail="" full
  [[ -n "${T:-}" && "$T" == /* && "$T" != / && -d "$T" ]] || t_fatal "the scratch folder T is not set"
  [[ -n "$p" ]] || t_fatal "empty path"
  [[ "$p" == /* ]] || t_fatal "not an absolute path: '$p'"
  case "$p/" in */../* | */./*) t_fatal "path has . or .. parts: $p" ;; esac
  if [[ -L "$p" ]]; then t_fatal "path is a symlink: $p"; fi
  dir="$p"
  while [[ ! -d "$dir" ]]; do
    if [[ -L "$dir" ]]; then t_fatal "path goes through a symlink: $p"; fi
    tail="/$(basename "$dir")$tail"
    dir="$(dirname "$dir")"
  done
  dir="$(cd "$dir" && pwd -P)" || t_fatal "cannot resolve: $p"
  full="${dir%/}$tail"
  [[ "$full" == "$T"/* ]] || t_fatal "outside the scratch folder: $p"
}

# Every LIFEBOAT_* setting, HOME and TMPDIR must point inside T, and "Arc" must
# be the fake process. Called before every run of lifeboat.
t_guard_env() {
  inside_T "${HOME:-}"
  inside_T "${TMPDIR:-}"
  inside_T "${LIFEBOAT_APP:-}"
  inside_T "${LIFEBOAT_DATA:-}"
  inside_T "${LIFEBOAT_TRASH_DIR:-}"
  [[ "${LIFEBOAT_PREFS_DOMAIN:-}" == /* ]] || t_fatal "LIFEBOAT_PREFS_DOMAIN is not a scratch path"
  inside_T "$LIFEBOAT_PREFS_DOMAIN.plist"
  case "${LIFEBOAT_PROCESS:-}" in LbFake* | '[') ;; *) t_fatal "LIFEBOAT_PROCESS is not the fake process" ;; esac
  if [[ -n "${LIFEBOAT_TEST_CONFIRM_HOOK:-}" ]]; then inside_T "$LIFEBOAT_TEST_CONFIRM_HOOK"; fi
}

# Allocate T and point every setting into it.
t_setup_scratch() {
  T="$(t_alloc_root lifeboat-tests)" || exit 3
  [[ -n "$T" ]] || t_fatal "empty scratch folder"
  export T
  export HOME="$T/home"
  export TMPDIR="$T/tmp"
  export LIFEBOAT_APP="$T/Applications/Arc.app"
  export LIFEBOAT_DATA="$T/data"
  export LIFEBOAT_PREFS_DOMAIN="$T/prefs/lifeboat-test"   # an absolute path: a plist in the scratch folder
  export LIFEBOAT_PROCESS="LbFake$$"                     # stays under 16 characters
  export LIFEBOAT_TRASH_DIR="$T/trash"
  unset LIFEBOAT_TEST_CONFIRM_HOOK
  g_mkdir "$HOME" "$TMPDIR" "$T/prefs" "$T/Applications" "$T/bin" "$T/trash" \
          "$T/fixture" "$T/aside" "$T/logs" "$T/hooks"
  t_guard_env
}

# t_latest_backup: the newest complete backup in $HOME, or stop.
t_latest_backup() {
  local d found=""
  inside_T "${HOME:-}"
  for d in "$HOME"/Arc-Lifeboat-Backup-*; do
    if [[ -f "$d/LIFEBOAT-BACKUP-COMPLETE" ]]; then found="$d"; fi
  done
  [[ -n "$found" ]] || t_fatal "no complete backup in $HOME"
  inside_T "$found"
  printf '%s\n' "$found"
}

# t_app_in <backup>: the one Arc-*.app in a backup folder, or stop.
t_app_in() {
  local b="${1:-}" a found="" n=0
  inside_T "$b"
  [[ -d "$b" ]] || t_fatal "not a folder: $b"
  for a in "$b"/Arc-*.app; do
    if [[ -d "$a" ]]; then found="$a"; n=$((n + 1)); fi
  done
  [[ "$n" == 1 ]] || t_fatal "expected one app in $b, found $n"
  inside_T "$found"
  printf '%s\n' "$found"
}

# Guarded writes: every destination (and every moved source) is checked first.
g_mkdir() { local p; for p in "$@"; do inside_T "$p"; done; mkdir -p "$@"; }
g_mv()    { inside_T "$1"; inside_T "$2"; mv "$1" "$2"; }
g_cp()    { inside_T "$2"; cp "$1" "$2"; }
g_ditto() { inside_T "$2"; ditto "$1" "$2"; }
g_unzip() { inside_T "$2"; ditto -x -k "$1" "$2"; }
g_ln()    { inside_T "$2"; ln -s "$1" "$2"; }
g_write() { inside_T "$1"; cat > "$1"; }   # g_write <file>: stdin into <file>
