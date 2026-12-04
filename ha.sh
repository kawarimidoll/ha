#!/usr/bin/env bash
# Git worktree helper functions
# Usage: source this file from your shell rc
# Compatible with bash and zsh

HA_VERSION="2026.12.03"

# Internal: get base worktree path
_ha_base_path() {
  git worktree list --porcelain | awk 'NR == 1 { print substr($0, 10); exit }'
}

# Internal: get worktree path for branch
_ha_worktree_path() {
  echo "$(_ha_base_path)@$1"
}

# Internal: check if in a worktree (not base)
_ha_is_worktree() {
  [[ "$(git rev-parse --show-toplevel)" != "$(_ha_base_path)" ]]
}

# Internal: get remote HEAD (e.g., origin/main)
_ha_remote_head() {
  git symbolic-ref refs/remotes/upstream/HEAD 2>/dev/null || git symbolic-ref refs/remotes/origin/HEAD
}

# Internal: fetch latest from remote
_ha_fetch() {
  git fetch --all --prune --quiet
}

# Internal: run hook if exists (in subshell, from the directory $2 if given)
# Returns: 0 if hook doesn't exist, otherwise hook's exit status
_ha_exec_hook() {
  local hook_file="$(_ha_base_path)/.ha/hooks/$1"
  [[ -f "$hook_file" ]] || return 0
  (
    [[ -z "$2" ]] || cd "$2" || exit 1
    source "$hook_file"
  )
}

# Internal: check if a worktree is locked, which even
# `git worktree remove --force` refuses
_ha_is_locked() {
  [[ -e "$(git -C "$1" rev-parse --absolute-git-dir)/locked" ]]
}

# Internal: run hooks after a command created a worktree
# post-<cmd> may build on the shared setup in post-create, so a failed
# post-create skips it.
_ha_exec_create_hooks() {
  _ha_exec_hook post-create && _ha_exec_hook "post-$1"
}

# Main entry point
ha() {
  local cmd="$1"
  shift 2>/dev/null
  case "$cmd" in
    new)     ha-new "$@" ;;
    get)     ha-get "$@" ;;
    pr)      ha-pr "$@" ;;
    extract) ha-extract "$@" ;;
    mv)      ha-mv "$@" ;;
    del)     ha-del "$@" ;;
    cd)      ha-cd "$@" ;;
    home)    ha-home "$@" ;;
    use)     ha-use "$@" ;;
    gone)    ha-gone "$@" ;;
    ls)      ha-ls "$@" ;;
    copy)    ha-copy "$@" ;;
    link)    ha-link "$@" ;;
    invoke)  ha-invoke "$@" ;;
    *)
      echo "ha $HA_VERSION"
      echo ""
      cat <<'EOF'
Usage: ha <command> [args]

Commands:
  new [name]    Create new worktree + branch and cd (default: wip-$RANDOM)
  get <branch>  Checkout remote branch as worktree
  pr [-f] <num|url>
                Checkout GitHub PR as worktree (needs gh)
  extract       Extract current branch to worktree
  mv <name>     Rename current worktree + branch
  del [-f]      Delete current worktree + branch
  cd            Select worktree with fzf and cd
  home          Go back to base directory
  use           Checkout current commit to base
  gone          Delete all gone worktrees + branches
  ls            List worktrees
  copy <path>   Copy file/dir from base to current worktree
  link <path>   Symlink file/dir from base to current worktree
  invoke <hook> Run hook manually
EOF
      return 1
      ;;
  esac
}

# List worktrees
ha-ls() {
  git worktree list "$@"
}

# Checkout remote branch as worktree
ha-get() {
  local branch_name="$1"
  if [[ -z "$branch_name" ]]; then
    echo "Usage: ha get <branch>" >&2
    return 1
  fi

  local worktree_path="$(_ha_worktree_path "$branch_name")"

  HA_BRANCH="$branch_name" _ha_exec_hook pre-get "$(_ha_base_path)" || return 1
  _ha_fetch || return 1

  # Check if remote branch exists
  if ! git show-ref --verify --quiet "refs/remotes/origin/$branch_name"; then
    echo "Error: Remote branch 'origin/$branch_name' does not exist" >&2
    return 1
  fi

  # Create worktree tracking remote branch
  git worktree add "$worktree_path" "$branch_name" || return 1

  cd "$worktree_path" || return 1

  HA_BRANCH="$branch_name" _ha_exec_create_hooks get
}

# Checkout GitHub PR as worktree (number, URL, or branch)
# -f: reset an existing local branch to the PR head (e.g. after a force-push).
#     gh resets with `git reset --hard`, so ignored and untracked files survive.
ha-pr() {
  local force=()
  if [[ "$1" == "-f" ]]; then
    force=(--force)
    shift
  fi

  local pr="$1"
  if [[ -z "$pr" ]]; then
    echo "Usage: ha pr [-f] <number|url>" >&2
    return 1
  fi

  # gh fetches the PR ref itself, hence no _ha_fetch here.
  # LIMITATION: gh names the local branch after the head ref, except on a fork PR
  # whose head ref is the default branch -- there it prefixes the fork owner, so
  # the worktree lands at base@<head-ref> while the branch is <owner>/<head-ref>.
  local branch_name
  branch_name="$(gh pr view "$pr" --json headRefName --jq .headRefName)" || return 1

  local worktree_path="$(_ha_worktree_path "$branch_name")"

  HA_BRANCH="$branch_name" _ha_exec_hook pre-pr "$(_ha_base_path)" || return 1

  # gh reuses a worktree already at the path, and post-create is for new ones.
  local created=true
  [[ -d "$worktree_path" ]] && created=false

  gh pr checkout "$pr" --worktree "$worktree_path" "${force[@]}" || return 1

  cd "$worktree_path" || return 1

  if [[ "$created" == true ]]; then
    HA_BRANCH="$branch_name" _ha_exec_create_hooks pr
  else
    HA_BRANCH="$branch_name" _ha_exec_hook post-pr
  fi
}

# Extract current branch to worktree (from base only)
ha-extract() {
  _ha_is_worktree && { echo "Error: Already in a worktree" >&2; return 1; }

  local branch_name="$(git branch --show-current)"
  if [[ -z "$branch_name" ]]; then
    echo "Error: Not on a branch (detached HEAD)" >&2
    return 1
  fi

  local worktree_path="$(_ha_worktree_path "$branch_name")"

  HA_BRANCH="$branch_name" _ha_exec_hook pre-extract "$(_ha_base_path)" || return 1

  # Detach base first to release the branch
  git checkout --detach "$(_ha_remote_head)" || return 1

  # Then move branch to worktree
  git worktree add "$worktree_path" "$branch_name" || return 1

  cd "$worktree_path" || return 1

  HA_BRANCH="$branch_name" _ha_exec_create_hooks extract
}

# Create new worktree + branch from remote-head
ha-new() {
  local branch_name="${1:-wip-$RANDOM}"

  # Validate branch name
  if ! git check-ref-format --branch "$branch_name" >/dev/null 2>&1; then
    echo "Error: Invalid branch name '$branch_name'" >&2
    return 1
  fi

  local worktree_path="$(_ha_worktree_path "$branch_name")"

  HA_BRANCH="$branch_name" _ha_exec_hook pre-new "$(_ha_base_path)" || return 1
  _ha_fetch || return 1

  git worktree add --no-track -b "$branch_name" "$worktree_path" "$(_ha_remote_head)" || return 1

  cd "$worktree_path" || return 1

  HA_BRANCH="$branch_name" _ha_exec_create_hooks new
}

# Rename current worktree + branch
ha-mv() {
  local new_name="$1"
  if [[ -z "$new_name" ]]; then
    echo "Usage: ha mv <new-branch-name>" >&2
    return 1
  fi

  _ha_is_worktree || { echo "Error: Not in a worktree" >&2; return 1; }

  local current_path="$(git rev-parse --show-toplevel)"
  local new_path="$(_ha_worktree_path "$new_name")"

  # git worktree move leaves .git/worktrees/<id> under the old name, so rename
  # it here. Resolve the ids first: rev-parse loses its footing after the move.
  local wt_dir="$(git rev-parse --git-common-dir)/worktrees"
  local old_id="$(basename "$(git rev-parse --git-dir)")"
  local new_id="$(basename "$new_path")"

  # A stale id from a pre-fix rename can squat on new_id while the branch and
  # the path are both free, so nothing below would catch it. Bail out before
  # mutating anything.
  if [[ "$old_id" != "$new_id" && -e "$wt_dir/$new_id" ]]; then
    echo "Error: worktree admin dir '$new_id' is already in use" >&2
    return 1
  fi

  HA_BRANCH="$new_name" _ha_exec_hook pre-mv "$current_path" || return 1

  git branch -m "$new_name" || return 1
  git worktree move "$current_path" "$new_path" || return 1

  # Equal ids mean the move already landed the admin dir on the right name.
  if [[ "$old_id" != "$new_id" ]]; then
    mv "$wt_dir/$old_id" "$wt_dir/$new_id" || return 1
    echo "gitdir: $wt_dir/$new_id" > "$new_path/.git" || return 1
  fi

  cd "$new_path" || return 1
}

# Delete current worktree + branch
# -f: force delete
ha-del() {
  local force=false
  if [[ "$1" == "-f" ]]; then
    force=true
  fi

  _ha_is_worktree || { echo "Error: Not in a worktree" >&2; return 1; }

  local current_path="$(git rev-parse --show-toplevel)"
  local branch_name="$(git branch --show-current)"

  HA_BRANCH="$branch_name" _ha_exec_hook pre-del "$current_path" || return 1

  if [[ "$force" == false ]]; then
    if [[ -n "$(git status --porcelain)" ]]; then
      echo "Error: Worktree has uncommitted changes or untracked files" >&2
      echo "Use 'ha del -f' to force delete" >&2
      return 1
    fi

    if ! git branch --merged "$(_ha_remote_head)" --format='%(refname:short)' | grep -qxF "$branch_name"; then
      echo "Error: Branch '$branch_name' is not merged into $(_ha_remote_head)" >&2
      echo "Use 'ha del -f' to force delete" >&2
      return 1
    fi
  fi

  if _ha_is_locked "$current_path"; then
    echo "Error: Worktree is locked" >&2
    return 1
  fi

  # After the safety checks, so teardown never runs for a delete that aborts.
  HA_BRANCH="$branch_name" _ha_exec_hook pre-remove "$current_path" || return 1

  cd "$(_ha_base_path)" || return 1

  # Forced, as the checks above (or -f) stand in for git's: anything new in
  # the tree is the hook's, and `branch -d` would judge the merge against
  # base's HEAD, which may lag behind the remote head.
  git worktree remove --force "$current_path" || return 1
  git branch -D "$branch_name" || return 1
}

# Select worktree with fzf and cd
ha-cd() {
  local selected
  # Format: "branch<TAB>/path/to/worktree"
  # Porcelain records end with a blank line; detached ones have no branch line.
  selected=$(git worktree list --porcelain | awk '
    /^worktree / { path = substr($0, 10) }
    /^HEAD / { head = substr($0, 6, 7) }
    /^branch / { branch = substr($0, 19) }
    /^detached$/ { branch = "detached HEAD (" head ")" }
    /^$/ { print branch "\t" path; branch = "" }
  ' | fzf --no-multi --exit-0 -d '\t' --with-nth=1 \
      --preview="git -C {2} log -15 --oneline --decorate")

  if [[ -n "$selected" ]]; then
    cd "$(echo "$selected" | cut -f2)" || return 1
  fi
}

# Go back to base directory
ha-home() {
  cd "$(_ha_base_path)" || return 1
}

# Checkout current commit to base directory
ha-use() {
  _ha_is_worktree || { echo "Error: Not in a worktree" >&2; return 1; }

  git -C "$(_ha_base_path)" -c advice.detachedHead=false switch --detach "$(git rev-parse HEAD)"
}

# Copy file/dir from base to current worktree
ha-copy() {
  local target="$1"
  if [[ -z "$target" ]]; then
    echo "Usage: ha copy <path>" >&2
    return 1
  fi

  _ha_is_worktree || { echo "Error: Not in a worktree" >&2; return 1; }

  local base_path="$(_ha_base_path)"
  local current_path="$(git rev-parse --show-toplevel)"

  if [[ ! -e "$base_path/$target" ]]; then
    echo "Error: '$target' does not exist in base" >&2
    return 1
  fi

  if [[ -e "$current_path/$target" ]]; then
    echo "Error: '$target' already exists in current worktree" >&2
    return 1
  fi

  cp -r "$base_path/$target" "$current_path/$target"
}

# Symlink file/dir from base to current worktree
ha-link() {
  local target="$1"
  if [[ -z "$target" ]]; then
    echo "Usage: ha link <path>" >&2
    return 1
  fi

  _ha_is_worktree || { echo "Error: Not in a worktree" >&2; return 1; }

  local base_path="$(_ha_base_path)"
  local current_path="$(git rev-parse --show-toplevel)"

  if [[ ! -e "$base_path/$target" ]]; then
    echo "Error: '$target' does not exist in base" >&2
    return 1
  fi

  if [[ -e "$current_path/$target" ]]; then
    echo "Error: '$target' already exists in current worktree" >&2
    return 1
  fi

  ln -s "$base_path/$target" "$current_path/$target"
}

# Delete all gone worktrees + branches
ha-gone() {
  _ha_fetch || return 1

  # The base worktree cannot be removed, so its branch is never a candidate.
  local base_branch
  base_branch=$(git -C "$(_ha_base_path)" branch --show-current)

  local gone_branches
  gone_branches=$(git branch -vv | cut -c3- | awk -v base="$base_branch" '/: gone]/ && $1 != base {print $1}')

  if [[ -z "$gone_branches" ]]; then
    echo "No gone branches found"
    return 0
  fi

  local remote_head
  remote_head="$(_ha_remote_head)" || return 1

  # Only delete gone branches whose tip is reachable from remote HEAD.
  # Branches with unmerged local commits are reported as skipped.
  local merged_branches
  merged_branches=$(git branch --merged "$remote_head" --format='%(refname:short)')

  local mergeable=() skipped=()
  local branch
  while IFS= read -r branch; do
    if grep -qxF "$branch" <<< "$merged_branches"; then
      mergeable+=("$branch")
    else
      skipped+=("$branch")
    fi
  done <<< "$gone_branches"

  if (( ${#skipped[@]} > 0 )); then
    echo "Skipped (unmerged commits):"
    printf '  %s\n' "${skipped[@]}"
    echo ""
  fi

  if (( ${#mergeable[@]} == 0 )); then
    echo "No deletable gone branches found"
    return 0
  fi

  echo "Gone branches:"
  printf '%s\n' "${mergeable[@]}"
  echo ""

  local base_path="$(_ha_base_path)"

  HA_BRANCHES="$(printf '%s\n' "${mergeable[@]}")" _ha_exec_hook pre-gone "$base_path" || return 1

  local worktree_path deleted=()
  for branch in "${mergeable[@]}"; do
    # Resolve worktree path from branch name
    worktree_path=$(git worktree list --porcelain | awk -v ref="branch refs/heads/$branch" '
      /^worktree / { path = substr($0, 10) }
      $0 == ref { print path }
    ')

    if [[ -n "$worktree_path" ]]; then
      # Check what `git worktree remove` would refuse before pre-remove, so
      # teardown never runs for a worktree that stays.
      if [[ -n "$(git -C "$worktree_path" status --porcelain)" ]]; then
        echo "Skipped (uncommitted changes): $branch" >&2
        continue
      fi
      if _ha_is_locked "$worktree_path"; then
        echo "Skipped (locked): $branch" >&2
        continue
      fi
      if ! HA_BRANCH="$branch" _ha_exec_hook pre-remove "$worktree_path"; then
        echo "Skipped (pre-remove failed): $branch" >&2
        continue
      fi

      echo "Removing worktree: $worktree_path"
      # --force: the tree was checked clean above, so anything new is the hook's.
      git worktree remove --force "$worktree_path" || continue
      # Called from inside that worktree, the shell now sits in a deleted dir
      # where every later git call fails.
      [[ -d "$PWD" ]] || cd "$base_path" || return 1
    fi

    echo "Deleting branch: $branch"
    # -D: merged into the remote head was checked above; -d would judge
    # against base's HEAD, which may lag behind it.
    git branch -D "$branch" && deleted+=("$branch")
  done

  HA_BRANCHES="$(printf '%s\n' "${deleted[@]}")" _ha_exec_hook post-gone "$base_path"
}

# Run hook manually (in subshell)
ha-invoke() {
  local hook_name="$1"
  if [[ -z "$hook_name" ]]; then
    echo "Usage: ha invoke <hook>" >&2
    return 1
  fi

  local hook_file="$(_ha_base_path)/.ha/hooks/$hook_name"
  if [[ ! -f "$hook_file" ]]; then
    echo "Error: Hook '$hook_name' does not exist" >&2
    return 1
  fi

  # Keep an inherited HA_BRANCH: a hook invoking another passes its target on.
  (
    export HA_BRANCH="${HA_BRANCH:-$(git branch --show-current)}"
    source "$hook_file"
  )
}

# Completion
if [[ -n "$ZSH_VERSION" ]]; then
  _ha() {
    local -a commands
    commands=(
      'new:Create new worktree + branch'
      'get:Checkout remote branch as worktree'
      'pr:Checkout GitHub PR as worktree'
      'extract:Extract current branch to worktree'
      'mv:Rename current worktree + branch'
      'del:Delete current worktree + branch'
      'cd:Select worktree with fzf'
      'home:Go back to base directory'
      'use:Checkout current commit to base'
      'gone:Delete all gone worktrees + branches'
      'ls:List worktrees'
      'copy:Copy file/dir from base'
      'link:Symlink file/dir from base'
      'invoke:Run hook manually'
    )
    _describe 'command' commands
  }
  # Register completion if compdef is available (may be deferred by plugin managers)
  (( $+functions[compdef] )) && compdef _ha ha
elif [[ -n "$BASH_VERSION" ]]; then
  _ha() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local commands="new get pr extract mv del cd home use gone ls copy link invoke"
    COMPREPLY=($(compgen -W "$commands" -- "$cur"))
  }
  complete -F _ha ha
fi
