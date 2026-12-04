#!/usr/bin/env bash
# Run: bash test.sh
# Covers ha-mv keeping .git/worktrees/<id> in sync. A broken id does not fail
# loudly -- the worktree just drops out of `git worktree list` -- so it is
# asserted rather than eyeballed. Also covers which hooks fire, in what order
# and where, and that teardown hooks never run for a worktree that stays.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ha.sh"

# The hook logs read these, so a value from the calling shell would leak in.
unset HA_BRANCH HA_BRANCHES

fails=0
tmp=

check() {
  local msg="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then
    echo "ok   - $msg"
  else
    echo "FAIL - $msg: want '$want', got '$got'"
    fails=$((fails + 1))
  fi
}

setup() {
  # pwd -P: on macOS mktemp hands back a symlinked path, which would not match
  # the resolved paths git reports.
  tmp="$(cd "$(mktemp -d)" && pwd -P)"
  git init -q "$tmp/base"
  git -C "$tmp/base" commit -q --allow-empty -m init
}

# Reproduce the pre-fix state: path moved to base@bar, admin dir left at base@foo.
make_stale() {
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  git -C "$tmp/base@foo" branch -m bar
  git -C "$tmp/base@foo" worktree move "$tmp/base@foo" "$tmp/base@bar"
}

id_of() { basename "$(git -C "$1" rev-parse --git-dir)"; }
usable() { git -C "$1" status --short >/dev/null 2>&1; echo $?; }

# Each case runs in a subshell: ha mv cd's, and the temp dir differs per case.
# fails resets per case so the exit status carries that case's count alone.
(
  fails=0
  setup
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  cd "$tmp/base@foo" || exit 1
  ha mv bar
  check "rename: id follows path" "base@bar" "$(id_of "$tmp/base@bar")"
  check "rename: worktree usable" "0" "$(usable "$tmp/base@bar")"
  check "rename: old id gone" "1" "$([[ -e "$tmp/base/.git/worktrees/base@foo" ]]; echo $?)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  make_stale
  cd "$tmp/base@bar" || exit 1
  ha mv foo
  # The move alone already reconciles the id here; mv would refuse to rename a
  # dir onto itself and report failure for an operation that succeeded.
  check "stale->own id: succeeds" "0" "$?"
  check "stale->own id: id correct" "base@foo" "$(id_of "$tmp/base@foo")"
  check "stale->own id: worktree usable" "0" "$(usable "$tmp/base@foo")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  make_stale
  git -C "$tmp/base" worktree add -q "$tmp/base@qux" -b qux
  cd "$tmp/base@qux" || exit 1
  # Branch foo and path base@qux -> base@foo are both free; only the stale id collides.
  ha mv foo
  check "id collision: fails" "1" "$?"
  check "id collision: branch untouched" "qux" "$(git -C "$tmp/base@qux" branch --show-current)"
  check "id collision: path untouched" "0" "$([[ -d "$tmp/base@qux" ]]; echo $?)"
  check "id collision: squatter unharmed" "0" "$(usable "$tmp/base@bar")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

with_origin() {
  git clone -q --bare "$tmp/base" "$tmp/origin.git"
  git -C "$tmp/base" remote add origin "$tmp/origin.git"
  git -C "$tmp/base" fetch -q origin
  git -C "$tmp/base" remote set-head origin --auto >/dev/null
}

# Each named hook appends "<hook> <branch(es)> <cwd basename>" to $tmp/log.
log_hooks() {
  mkdir -p "$tmp/base/.ha/hooks"
  local name
  for name in "$@"; do
    echo "echo \"$name \${HA_BRANCH:-\$(echo \$HA_BRANCHES)} \${PWD##*/}\" >> '$tmp/log'" \
      > "$tmp/base/.ha/hooks/$name"
  done
}

# A branch whose upstream existed and is gone, checked out in base@<name>.
add_gone() {
  git -C "$tmp/base" worktree add -q "$tmp/base@$1" -b "$1"
  git -C "$tmp/origin.git" branch "$1" HEAD
  git -C "$tmp/base" fetch -q origin
  git -C "$tmp/base" branch -q -u "origin/$1" "$1"
  git -C "$tmp/origin.git" branch -q -D "$1"
}

(
  fails=0
  setup
  with_origin
  # A local branch without a worktree: only the branch creation can fail.
  git -C "$tmp/base" branch foo
  log_hooks post-new
  cd "$tmp/base" || exit 1
  ha new foo >/dev/null 2>&1
  check "new, branch exists: fails" "1" "$?"
  check "new, branch exists: post-new skipped" "" "$(cat "$tmp/log" 2>/dev/null)"
  check "new, branch exists: no worktree left" "1" "$([[ -d "$tmp/base@foo" ]]; echo $?)"
  ha new bar >/dev/null 2>&1
  check "new: branch created" "bar" "$(git -C "$tmp/base@bar" branch --show-current)"
  check "new: branch has no upstream" "" \
    "$(git -C "$tmp/base@bar" rev-parse --abbrev-ref '@{u}' 2>/dev/null)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  log_hooks post-create post-new
  cd "$tmp/base" || exit 1
  ha new foo >/dev/null 2>&1
  check "new: post-create, then post-new, in the worktree" \
    "post-create foo base@foo|post-new foo base@foo" "$(paste -sd'|' "$tmp/log")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  log_hooks pre-del pre-remove
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  # An empty dir stays out of git status, so del still sees a clean tree.
  mkdir "$tmp/base@foo/sub"
  cd "$tmp/base@foo/sub" || exit 1
  touch ../dirty
  ha del >/dev/null 2>&1
  check "del, dirty: pre-remove skipped" "pre-del foo base@foo" "$(paste -sd'|' "$tmp/log")"
  rm ../dirty "$tmp/log"
  git -C "$tmp/base" worktree lock "$tmp/base@foo"
  ha del >/dev/null 2>&1
  check "del, locked: pre-remove skipped" "pre-del foo base@foo" "$(paste -sd'|' "$tmp/log")"
  git -C "$tmp/base" worktree unlock "$tmp/base@foo"
  rm "$tmp/log"
  echo 'touch teardown.log' >> "$tmp/base/.ha/hooks/pre-remove"
  ha del >/dev/null 2>&1
  check "del: pre-del, then pre-remove, at the worktree root" \
    "pre-del foo base@foo|pre-remove foo base@foo" "$(paste -sd'|' "$tmp/log")"
  check "del: removed despite the hook's file" "1" "$([[ -d "$tmp/base@foo" ]]; echo $?)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  git -C "$tmp/base" worktree add -q "$tmp/base@fix+c" -b fix+c
  cd "$tmp/base@fix+c" || exit 1
  ha del >/dev/null 2>&1
  check "del: merged branch named like a regex" "1" "$([[ -d "$tmp/base@fix+c" ]]; echo $?)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  add_gone foo
  mv "$tmp/base@foo" "$tmp/my base@foo"
  mv "$tmp/base" "$tmp/my base"
  git -C "$tmp/my base" worktree repair "$tmp/my base@foo" 2>/dev/null
  cd "$tmp/my base" || exit 1
  ha new bar >/dev/null 2>&1
  check "spaced base: new" "bar" "$(git -C "$tmp/my base@bar" branch --show-current 2>/dev/null)"
  cd "$tmp/my base" || exit 1
  ha gone >/dev/null 2>&1
  check "spaced base: gone" "1" "$([[ -d "$tmp/my base@foo" ]]; echo $?)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  git -C "$tmp/base@foo" commit -q --allow-empty -m work
  git -C "$tmp/base" worktree add -q "$tmp/base@bar" -b bar foo
  # The work lands on the remote head; base's own branch stays behind it.
  git -C "$tmp/origin.git" fetch -q "$tmp/base" "foo:$(git -C "$tmp/origin.git" symbolic-ref --short HEAD)"
  git -C "$tmp/origin.git" branch foo HEAD
  git -C "$tmp/base" fetch -q origin
  git -C "$tmp/base" branch -q -u origin/foo foo
  git -C "$tmp/origin.git" branch -q -D foo
  cd "$tmp/base" || exit 1
  ha gone >/dev/null 2>&1
  check "gone, base behind: branch deleted" "1" "$(git -C "$tmp/base" rev-parse -q --verify foo >/dev/null; echo $?)"
  cd "$tmp/base@bar" || exit 1
  ha del >/dev/null 2>&1
  check "del, base behind: branch deleted" "1" "$(git -C "$tmp/base" rev-parse -q --verify bar >/dev/null; echo $?)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  log_hooks pre-mv
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  mkdir "$tmp/base@foo/sub"
  cd "$tmp/base@foo/sub" || exit 1
  ha mv bar >/dev/null 2>&1
  check "mv: pre-mv at the worktree root" "pre-mv bar base@foo" "$(cat "$tmp/log")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  log_hooks pre-gone post-gone pre-remove
  # A teardown leaving a file behind must not block the removal.
  echo 'touch teardown.log' >> "$tmp/base/.ha/hooks/pre-remove"
  echo '[[ "$HA_BRANCH" != baz ]]' >> "$tmp/base/.ha/hooks/pre-remove"
  add_gone foo
  add_gone bar
  add_gone baz
  add_gone qux
  touch "$tmp/base@bar/dirty"
  git -C "$tmp/base" worktree lock "$tmp/base@qux"
  cd "$tmp/base" || exit 1
  ha gone >/dev/null 2>&1
  check "gone: hooks per batch and per worktree" \
    "pre-gone bar baz foo qux base|pre-remove baz base@baz|pre-remove foo base@foo|post-gone foo base" \
    "$(paste -sd'|' "$tmp/log")"
  check "gone: removed" "1" "$([[ -d "$tmp/base@foo" ]]; echo $?)"
  check "gone: dirty kept" "0" "$([[ -d "$tmp/base@bar" ]]; echo $?)"
  check "gone: locked kept" "0" "$([[ -d "$tmp/base@qux" ]]; echo $?)"
  check "gone: pre-remove failure kept" "0" "$([[ -d "$tmp/base@baz" ]]; echo $?)"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  log_hooks pre-remove post-gone
  add_gone foo
  add_gone bar
  # Removed before bar, so bar is handled from a deleted cwd.
  cd "$tmp/base@bar" || exit 1
  ha gone >/dev/null 2>&1
  check "gone, from a removed worktree: carries on" \
    "pre-remove bar base@bar|pre-remove foo base@foo|post-gone bar foo base" "$(paste -sd'|' "$tmp/log")"
  check "gone, from a removed worktree: ends in base" "$tmp/base" "$PWD"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  with_origin
  log_hooks pre-new pre-extract
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  mkdir "$tmp/base@foo/sub" "$tmp/base/sub"
  cd "$tmp/base@foo/sub" || exit 1
  ha new bar >/dev/null 2>&1
  git -C "$tmp/base" switch -q -c qux
  cd "$tmp/base/sub" || exit 1
  ha extract >/dev/null 2>&1
  check "pre-new, pre-extract: in base wherever called from" \
    "pre-new bar base|pre-extract qux base" "$(paste -sd'|' "$tmp/log")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  log_hooks post-create post-pr
  # Stand-in for gh: PR head "feat"; checkout reuses an existing worktree, as
  # gh does, and logs whether --force came through.
  gh() {
    case "$1 $2" in
      "pr view") echo feat ;;
      "pr checkout")
        echo "checkout ${6:-}" >> "$tmp/log"
        [[ -d "$5" ]] || git worktree add -q "$5" -b feat
        ;;
    esac
  }
  cd "$tmp/base" || exit 1
  ha pr 1 >/dev/null 2>&1
  cd "$tmp/base" || exit 1
  ha pr -f 1 >/dev/null 2>&1
  check "pr: post-create only when the worktree is new; -f passed on" \
    "checkout |post-create feat base@feat|post-pr feat base@feat|checkout --force|post-pr feat base@feat" \
    "$(paste -sd'|' "$tmp/log")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

(
  fails=0
  setup
  log_hooks post-create
  git -C "$tmp/base" worktree add -q "$tmp/base@foo" -b foo
  cd "$tmp/base@foo" || exit 1
  ha invoke post-create
  HA_BRANCH=bar ha invoke post-create
  check "invoke: current branch, unless inherited" \
    "post-create foo base@foo|post-create bar base@foo" "$(paste -sd'|' "$tmp/log")"
  rm -rf "$tmp"
  exit $fails
) || fails=$((fails + $?))

echo
if (( fails > 0 )); then
  echo "$fails failure(s)"
  exit 1
fi
echo "all passed"
