#!/usr/bin/env bash
# Undo claude-code-action's rewrite of the files that govern an agent, before an author job
# commits the working tree.
#
# The action treats a PR head as untrusted and overwrites the paths below with the base
# branch's copy just before the agent starts. It does that in the WORKING TREE, which is what
# bites: the author jobs then `git add -A`, so the rewrite lands in the bot's commit as though
# the agent had made it, reverting the PR's own changes with nothing on the PR saying so.
#
# Usage: restore-agent-governed-paths.sh <ref>
#   <ref> is what the job checked out - the PR as pushed, so always the right content here.
#   An edit the agent made on top of the rewrite is REBASED onto the PR's copy by a three-way
#   merge - the agent's edit is a delta against the base, which is what such a merge takes -
#   and discarded when the two sides collide. merge-file is conservative about that: adjacent
#   lines collide, not just the same one. Either way it prints a markdown
#   note on stdout; a governed path never changes without one. Progress goes to stderr.
#
# Usage: restore-agent-governed-paths.sh --list
#   Prints the governed paths and exits. This file is their single definition, so a caller
#   reasoning about the same paths reads them from here rather than keeping a copy that can
#   narrow silently.
#
# Usage: restore-agent-governed-paths.sh --merged-marker
#   Prints the HTML-comment marker the merged-note carries, and exits. bot-review's merge gate
#   holds on that marker, so it must not reach the PR until the commit carrying the change has
#   actually been pushed - and the note itself must be posted BEFORE the push, or a failure in
#   between takes the disclosure down with it. A caller splits the two apart, and reads the
#   string from here rather than keeping its own copy.
#
# Usage: restore-agent-governed-paths.sh --discarded-marker | --discarded-caveat
#   The marker the note carries when it threw an agent edit away, and the line a caller adds to
#   the agent's own account when it sees it. That account was written before the discard, so it
#   can claim a change that is not on the branch; the caveat says it does not hold. Read from here
#   so the marker and its wording have one definition.
#
# Usage: restore-agent-governed-paths.sh --rewrite
#   Performs the rewrite itself: every governed path in the WORKING TREE becomes the base's
#   copy, and the index is left alone - the same state claude-code-action leaves behind. The
#   action only does this on an entity event (a comment, a review); on a workflow_run it does
#   nothing, so author-ci-fix and author-conflicts call this before their agent step. Without
#   it those two agents read the PR head's own copies live, and the undo above has nothing to
#   undo - the guard the README describes is not in force. bot-review calls it too, from the
#   default branch, so a PR cannot add to the rules its own review runs under.
#
# Usage: restore-agent-governed-paths.sh --keep-pins <ref>
#   Run after `git add -A` and before the commit. A submodule whose staged commit is not <ref>'s is
#   put back to <ref>'s in the index, and the path is printed on stdout. The agent's workspace holds
#   a submodule at whatever commit it was initialised to or an agent left it on, and `git add -A`
#   would record that as a pin move nobody asked for, on a PR whose body says no pin moved. CLAUDE.md
#   in a consuming repository has a pin move in a commit of its own, by a person or the submodule-bump
#   action: never one riding along in a bot's fix. A submodule added or removed is not touched here.
#
# Usage: restore-agent-governed-paths.sh --keep-pins-committed <ref>
#   Run before the porcelain is read, with the committer identity set. The same rule for a commit the
#   agent made itself: `git commit -am` records a moved gitlink, leaves the tree clean, and `--keep-pins`
#   never runs. A submodule whose pin differs between <ref> and HEAD gets one more commit that puts it
#   back to <ref>'s, and its path is printed on stdout. When that leaves HEAD's tree the same as <ref>'s,
#   HEAD moves back to <ref>, so a run whose only change was a pin pushes nothing.
#
#   Both modes leave a pin alone when merging the base branch brought it in: its value is the one at a
#   parent of a merge in <ref>..HEAD other than the first, or at MERGE_HEAD, and differs from the pin at
#   the merge base. An agent that merges the base branch picks up a pin move the PR did not make, and
#   putting it back would fail the PR's pin check. For --keep-pins the pin to keep is then HEAD's (or the
#   open merge's), so a merge whose submodule checkout was never updated does not have `git add -A` stage
#   the old commit over it. Known limit: a pin the agent moves again after such a merge goes back to
#   <ref>'s, not to the merge's.
#
# Usage: restore-agent-governed-paths.sh --prompt-note
#   Prints the paragraph an agent's prompt carries about the rewrite, or nothing when it changes
#   nothing here. Run it BEFORE the rewrite: it names the governed paths whose working-tree copy
#   differs from the base's, which are the ones the rewrite is about to replace. Without it the
#   agent finds those paths modified, edits it did not make, and reports them as tampering.
#
# $GOVERNED_BASE_REF (default origin/main) is the ref the rewrite is taken from, and for the
# undo the ref it was taken from: the PR's BASE, so on a stacked PR not the default branch.
# $GOVERNED_DEFAULT_REF, when set, is a second ref the undo reads as the rewrite. The action
# falls back to the default branch when it is not told the base, and without this the undo
# took that copy for the agent's edit and merged the default branch's version onto the stack.
set -euo pipefail

# Fixed by the pinned claude-code-action SHA in the author workflows, so it cannot drift
# without someone bumping that pin. A path absent from a repo costs nothing to list - the
# diff never fires for it - which is why one list serves every consumer.
governed=(.claude .mcp.json .claude.json .gitmodules .ripgreprc CLAUDE.md CLAUDE.local.md .husky)
if [ -n "${GOVERNED_EXTRA_PATHS:-}" ]; then
  while IFS= read -r extra_path; do
    extra_path="${extra_path#"${extra_path%%[![:space:]]*}"}"
    extra_path="${extra_path%"${extra_path##*[![:space:]]}"}"
    [ -n "$extra_path" ] && governed+=("$extra_path")
  done <<<"$GOVERNED_EXTRA_PATHS"
fi

merged_marker="<!-- governed-merged -->"
discarded_marker="<!-- governed-discarded -->"

if [ "${1:-}" = "--merged-marker" ]; then
  printf '%s\n' "$merged_marker"
  exit 0
fi

if [ "${1:-}" = "--discarded-marker" ]; then
  printf '%s\n' "$discarded_marker"
  exit 0
fi

if [ "${1:-}" = "--discarded-caveat" ]; then
  printf '%s\n' "_Some governed-path edits this agent made were thrown away. They are the ones the discard note names, and they are not on this branch. Anything said above about changing those paths does not hold._"
  exit 0
fi

if [ "${1:-}" = "--list" ]; then
  printf '%s\n' "${governed[@]}"
  exit 0
fi

# The pin of a submodule at <commit>, or nothing when <path> is not a gitlink there.
gitlink_at() {
  local mode _ sha
  read -r mode _ sha _ < <(git ls-tree "$1" -- "$2" 2>/dev/null) || return 0
  [ "${mode:-}" = 160000 ] && printf '%s\n' "$sha"
  return 0
}

# Commits the base branch put on this branch, each with the merge base it came from, one "<commit> <base>"
# per line: every parent of a merge in <ref>..HEAD but the first (the PR's own line), and the commit being
# merged while a merge is still open. Not the base branch itself: a PR that bumps a pin has the base's old
# value there, and an agent that reverts the bump would be reading it as one the base brought in. The merge
# base is there because a parent that never touched a submodule still pins the value the PR bumped from.
# A pin moved by merging the base branch is not the agent moving it, and putting it back makes the PR move
# the pin backwards, which submodule-pins.yml fails.
base_sources() {
  local -a line
  local i
  local open
  if open=$(git rev-parse -q --verify MERGE_HEAD 2>/dev/null); then
    printf '%s %s\n' "$open" "$(git merge-base HEAD "$open" 2>/dev/null || true)"
  fi
  # Each line is the merge, then its parents; the first parent is the PR's own line.
  while read -r -a line; do
    for ((i = 2; i < ${#line[@]}; i++)); do
      printf '%s %s\n' "${line[i]}" "$(git merge-base "${line[1]}" "${line[i]}" 2>/dev/null || true)"
    done
  done < <(git rev-list --merges --parents "$1"..HEAD 2>/dev/null)
}

# Whether <sha> is the pin of <path> on a base source (lines on stdin) that moved it from its merge base.
pin_from_base() {
  local c b
  [ -n "$2" ] || return 1
  while read -r c b; do
    [ -n "$c" ] || continue
    [ "$(gitlink_at "$c" "$1")" = "$2" ] || continue
    [ -z "$b" ] || [ "$(gitlink_at "$b" "$1")" != "$2" ] && return 0
  done
  return 1
}

# Paths of submodules whose pin differs, read from the output of `git diff --raw -z`.
moved_gitlinks() {
  local meta path old_mode new_mode status
  while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    read -r old_mode new_mode _ _ status <<<"${meta#:}"
    if [ "$old_mode" = 160000 ] && [ "$new_mode" = 160000 ] && [ "$status" = M ]; then
      printf '%s\n' "$path"
    fi
  done
}

if [ "${1:-}" = "--keep-pins" ]; then
  base=$(git rev-parse -q --verify "${2:?usage: --keep-pins <ref>}^{commit}") \
    || { echo "Cannot keep the pins: ${2} does not resolve." >&2; exit 1; }
  sources=$(base_sources "$base")
  # -z, and --ignore-submodules=none so a consumer's `ignore = all` cannot hide a gitlink. A path is
  # looked at when the index, HEAD or an open merge differs from <ref>: the second is how a merge of the base branch
  # whose submodule checkout was left behind is found, since `git add -A` stages the stale checkout
  # and the index then equals <ref> again.
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    want=$(gitlink_at "$base" "$path")
    staged=$(git ls-files -s -- "$path" | awk '$1 == 160000 { print $2 }')
    [ -n "$want" ] && [ -n "$staged" ] || continue
    # A pin the base branch brought in is the PR's now. HEAD's first, then a merge still open.
    for c in HEAD $(git rev-parse -q --verify MERGE_HEAD || true); do
      have=$(gitlink_at "$c" "$path")
      if [ -n "$have" ] && [ "$have" != "$want" ] && pin_from_base "$path" "$have" <<<"$sources"; then
        want=$have
        break
      fi
    done
    if [ "$staged" != "$want" ]; then
      git update-index --add --cacheinfo "160000,$want,$path"
      printf '%s\n' "$path"
    fi
  done < <({
    git diff --cached --raw -z --no-abbrev --no-renames --ignore-submodules=none "$base" | moved_gitlinks
    git diff --raw -z --no-abbrev --no-renames --ignore-submodules=none "$base" HEAD | moved_gitlinks
    if git rev-parse -q --verify MERGE_HEAD >/dev/null; then
      git diff --raw -z --no-abbrev --no-renames --ignore-submodules=none "$base" MERGE_HEAD | moved_gitlinks
    fi
  } | LC_ALL=C sort -u)
  exit 0
fi

if [ "${1:-}" = "--keep-pins-committed" ]; then
  base=$(git rev-parse -q --verify "${2:?usage: --keep-pins-committed <ref>}^{commit}") \
    || { echo "Cannot keep the pins: ${2} does not resolve." >&2; exit 1; }
  [ "$(git rev-parse HEAD)" != "$base" ] || exit 0
  sources=$(base_sources "$base")
  moved=()
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    pin_from_base "$path" "$(gitlink_at HEAD "$path")" <<<"$sources" || moved+=("$path")
  done < <(git diff --raw -z --no-abbrev --no-renames --ignore-submodules=none "$base" HEAD | moved_gitlinks)
  [ ${#moved[@]} -gt 0 ] || exit 0
  git reset -q "$base" -- "${moved[@]}"
  git commit -q -m "fix: leave the submodule pin where the PR has it" >&2
  if git diff --quiet --ignore-submodules=none "$base" HEAD; then
    git reset -q --soft "$base"
  fi
  printf '%s\n' "${moved[@]}"
  exit 0
fi

if [ "${1:-}" = "--prompt-note" ]; then
  base=$(git rev-parse -q --verify "${GOVERNED_BASE_REF:-origin/main}") \
    || { echo "Cannot describe the rewrite: ${GOVERNED_BASE_REF:-origin/main} does not resolve." >&2; exit 1; }
  differs=()
  for path in "${governed[@]}"; do
    in_base=false
    git cat-file -e "$base:$path" 2>/dev/null && in_base=true
    if [ -e "$path" ] || [ -L "$path" ]; then
      if [ "$in_base" = false ] || ! git diff --quiet "$base" -- "$path"; then
        differs+=("$path")
      fi
    elif [ "$in_base" = true ]; then
      differs+=("$path")
    fi
  done
  [ ${#differs[@]} -eq 0 ] && exit 0
  named=""
  for path in "${differs[@]}"; do named+="${named:+, }\`$path\`"; done
  printf 'Before you started, these paths were reset to the copy on `%s`, in the working tree only: %s. ' \
    "${GOVERNED_BASE_REF:-origin/main}" "$named"
  printf '%s\n' "$(cat <<'NOTE'
They govern the agents, and a branch is not trusted to change the rules its own agent reads. So `git status` and `git diff` show them as modified. That is expected: nobody edited them, and you should not report them as unexplained or suspicious changes. Leave them alone unless your task is to change one. If it is, edit the copy you see; the workflow merges your edit onto the branch's own version afterwards and says on the PR what happened to it.
NOTE
)"
  exit 0
fi

if [ "${1:-}" = "--rewrite" ]; then
  base=$(git rev-parse -q --verify "${GOVERNED_BASE_REF:-origin/main}") \
    || { echo "Cannot rewrite the governed paths: ${GOVERNED_BASE_REF:-origin/main} does not resolve." >&2; exit 1; }
  rewritten=()
  for path in "${governed[@]}"; do
    # Through the working tree only. `git checkout <base> -- <path>` would also stage the base's
    # copy, and a merge in progress refuses a partial `git reset` to unstage it again; an archive
    # extracted over the tree touches no index entry, so it works mid-merge and leaves the
    # discriminator below ("tracked and byte-identical to the base") exactly as the action does.
    rm -rf -- "${path:?}"
    if git cat-file -e "$base:$path" 2>/dev/null; then
      git archive "$base" -- "$path" | tar -x
      rewritten+=("$path")
    fi
  done
  echo "Rewrote governed paths to ${GOVERNED_BASE_REF:-origin/main}'s copy in the working tree: ${rewritten[*]:-none present there}" >&2
  exit 0
fi

ref="${1:?usage: restore-agent-governed-paths.sh <ref>|--list|--rewrite|--prompt-note|--merged-marker}"

# Telling the action's rewrite apart from an edit the agent made needs the base branch's copy:
# "the worktree is byte-identical to the base" is the whole discriminator. Without the ref,
# report every restore rather than assume the quiet case.
base=$(git rev-parse -q --verify "${GOVERNED_BASE_REF:-origin/main}" || true)
default=""
if [ -n "${GOVERNED_DEFAULT_REF:-}" ]; then
  default=$(git rev-parse -q --verify "$GOVERNED_DEFAULT_REF" || true)
fi

# Whether the working tree's copy of a tracked file is a trusted ref's, so the rewrite's.
rewritten_copy() {
  { [ -n "$base" ] && git diff --quiet "$base" -- "$1"; } ||
    { [ -n "$default" ] && git diff --quiet "$default" -- "$1"; }
}

# Puts the PR's version of one file back, or removes it when the PR had none.
restore_from_ref() {
  local file="$1"
  if git cat-file -e "$ref:$file" 2>/dev/null; then
    git checkout "$ref" -- "$file"
  else
    # The PR deleted it and the rewrite recreated it; undoing that means removing it.
    git rm -f --ignore-unmatch -- "$file" >/dev/null
  fi
}

# Rebases an edit the agent made onto the PR's copy of the same file, so a bot can fix a
# governed path instead of only reporting that it could not. The agent wrote its edit on top
# of the BASE's copy, which makes it a delta against a known version - exactly what a
# three-way merge takes. Returns non-zero when there is nothing to merge or the two sides
# touch the same lines, leaving the caller to discard as before.
#
# Runs in an `if` condition, so `set -e` is suspended inside it: every step that must succeed
# says so itself.
merge_agent_edit() {
  local file="$1" ours base_copy theirs rc=1

  # A version missing from either side has no common ancestor to merge against.
  git cat-file -e "$ref:$file" 2>/dev/null || return 1
  git cat-file -e "$base:$file" 2>/dev/null || return 1
  [ -f "$file" ] || return 1

  ours=$(mktemp) && base_copy=$(mktemp) && theirs=$(mktemp) || return 1

  if git show "$ref:$file" > "$ours" 2>/dev/null &&
     git show "$base:$file" > "$base_copy" 2>/dev/null &&
     cp "$file" "$theirs" &&
     # merge-file on a binary yields garbage rather than a conflict, so it never gets one.
     grep -Iq . "$ours" && grep -Iq . "$base_copy" && grep -Iq . "$theirs" &&
     git merge-file -q -L 'your version' -L 'the base' -L 'my edit' \
       "$ours" "$base_copy" "$theirs" >/dev/null 2>&1 &&
     cp "$ours" "$file"; then
    rc=0
  fi

  rm -f "$ours" "$base_copy" "$theirs"
  return "$rc"
}

restored=()
merged=()
discarded=()
added=()

# Whether the working tree's copy of an UNTRACKED file is byte-for-byte a trusted ref's.
same_as_base() {
  git show "$base:$1" 2>/dev/null | cmp -s - "$1" ||
    { [ -n "$default" ] && git show "$default:$1" 2>/dev/null | cmp -s - "$1"; }
}

for path in "${governed[@]}"; do
  # Per-file, not per-path, because `git checkout "$ref" -- "$path"` cannot express a
  # deletion: it only restores paths $ref HAS. A file the PR deleted and the rewrite
  # recreated survives it silently, or aborts the script on the pathspec if $path is that
  # file itself.
  #
  # -z, with quotePath off: a non-ASCII name is otherwise emitted C-quoted, matches nothing
  # in `git cat-file -e`, and the checkout that follows dies on the pathspec under `set -e`.
  while IFS= read -r -d '' file; do
    [ -n "$file" ] || continue

    # Byte-identical to the base means the action's rewrite and nothing else; anything
    # further is an edit the agent made on top of it.
    if rewritten_copy "$file"; then
      restored+=("$file")
      restore_from_ref "$file"
      continue
    fi

    if [ -n "$base" ] && merge_agent_edit "$file"; then
      merged+=("$file")
    else
      discarded+=("$file")
      restore_from_ref "$file"
    fi
  done < <(git -c core.quotePath=false diff --name-only -z "$ref" -- "$path")

  # Untracked files under the path. The rewrite leaves its copies UNSTAGED (it checks the
  # base's files out and then resets the index), so a file the PR deleted and the rewrite
  # recreated arrives here untracked rather than as a diff against $ref - and `git rm`
  # cannot remove it, because the index never had it. Told apart from something the agent
  # added by whether the base has it and the PR does not: that is the rewrite's doing, and
  # the PR's deletion is put back by deleting it again. An edit the agent made to such a
  # file was made to a file the PR deleted, so it goes the way of any other collision.
  while IFS= read -r -d '' file; do
    [ -n "$file" ] || continue
    if { { [ -n "$base" ] && git cat-file -e "$base:$file" 2>/dev/null; } ||
         { [ -n "$default" ] && git cat-file -e "$default:$file" 2>/dev/null; }; } \
       && ! git cat-file -e "$ref:$file" 2>/dev/null; then
      if same_as_base "$file"; then
        restored+=("$file")
      else
        discarded+=("$file")
      fi
      rm -f -- "$file"
      continue
    fi
    # Something the agent added fresh. Left in place - deleting it would be a fresh silent
    # loss, which is the fault being fixed.
    added+=("$file")
  done < <(git -c core.quotePath=false ls-files --others --exclude-standard -z -- "$path")
done

if [ ${#restored[@]} -gt 0 ]; then
  echo "Restored from $ref (claude-code-action had rewritten these to the base's copy): ${restored[*]}" >&2
fi

note=""

# Kept, because a three-way merge put it on the PR's copy rather than over it. Announced for
# the same reason discarding is: this script exists because a governed path changed under a PR
# with nothing saying so, and a silent merge is that fault wearing the other face.
if [ ${#merged[@]} -gt 0 ]; then
  echo "Rebased agent edits onto the PR's copy: ${merged[*]}" >&2
  list=$(printf '`%s`, ' "${merged[@]}")
  # A marker, because this note is the only trace that a bot put a governed-path change into
  # this PR. bot-review's merge gate holds on it: `hold` is decided when a PR is opened, and
  # this and a new file under a governed path (below) are the routes that add such a change
  # AFTER that decision was taken.
  note+=$'\n'"$merged_marker"$'\n'
  note+="_Note: I changed ${list%, }. Those paths govern the agents and are rewritten to the base branch's copy before I run — a PR does not get to change what governs the agent reading it — so I never saw your version. My edit applied cleanly on top of it and is in this commit; read that part of the diff, because I was not shown what I was editing around._"$'\n'
fi

# The edit and the PR's own change touched the same lines, so there is no version of this file
# that keeps both. Keeping the agent's would clobber the PR's exactly as the rewrite would -
# it never saw what it was overwriting. Discarding is the safe outcome; doing it silently is
# the fault.
if [ ${#discarded[@]} -gt 0 ]; then
  echo "Discarded changes to governed paths: ${discarded[*]}" >&2
  list=$(printf '`%s`, ' "${discarded[@]}")
  note+=$'\n'"$discarded_marker"$'\n'
  note+="_Note: I changed ${list%, } and threw that away. Those paths are rewritten to the base branch's copy before I run — a PR does not get to change what governs the agent reading it — so my edit was made against the wrong base, and keeping it would have reverted your version. Change them yourself if they still need changing._"$'\n'
fi

# The one unresolvable case: no version in the PR to restore, so it is committed as-is.
# Flagged rather than deleted - least-bad, not safe. The marker too, for the same reason as a
# merged edit: this is a bot adding a governed file after `hold` was decided, so the merge gate
# must leave it to a human.
if [ ${#added[@]} -gt 0 ]; then
  echo "Kept, but flagged, new files under governed paths: ${added[*]}" >&2
  list=$(printf '`%s`, ' "${added[@]}")
  if [ ${#merged[@]} -eq 0 ]; then note+=$'\n'"$merged_marker"$'\n'; fi
  note+=$'\n'"_Note: this commit adds ${list%, }, under a path that governs the agents. I have left it in rather than delete work, but it was not reviewed as such — check it before merging._"$'\n'
fi

[ -n "$note" ] && printf '%s' "$note"
exit 0
