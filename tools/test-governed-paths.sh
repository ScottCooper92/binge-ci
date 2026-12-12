#!/usr/bin/env bash
#
# Runs restore-agent-governed-paths.sh against scratch repositories, one per case it has to tell
# apart. Its notes and markers are read by other steps - the merge gate holds on the merged marker,
# the author bots caveat their reply on the discarded one - so a change that moved either would
# otherwise surface only in a live run, on a real PR.
#
# Each case builds a base commit (origin/main) and a PR commit (HEAD), runs the script's own
# --rewrite as claude-code-action's rewrite, applies what the agent did, and then runs the undo.
set -euo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/.github/actions/governed-paths/restore-agent-governed-paths.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
merged_marker=$(bash "$script" --merged-marker)
discarded_marker=$(bash "$script" --discarded-marker)
export GOVERNED_BASE_REF=origin/main

fail() { echo "FAIL  $case: $*"; failures=1; }
ok() { echo "ok    $case"; }

# A repository whose origin/main holds the base's governed files and whose HEAD is the PR.
# $1 is run in the base commit, $2 on top of it for the PR.
repo() {
  local dir="$work/$case"
  mkdir -p "$dir" && cd "$dir"
  git init -q -b pr . && git config user.email t@example.com && git config user.name t
  echo readme > README && eval "$1" && git add -A && git commit -qm base
  git update-ref refs/remotes/origin/main HEAD
  eval "$2"; git add -A && git commit -qm pr --allow-empty
}

lines() { printf 'line %s\n' 1 2 3 4 5 6 7 8 9; }

# The undo, after claude-code-action's rewrite and the agent's own edit ($1).
undo() {
  bash "$script" --rewrite 2>/dev/null
  eval "$1"
  note=$(bash "$script" HEAD 2>/dev/null)
}

case=restored-quietly
repo 'lines > CLAUDE.md' 'sed -i "s/line 2/pr 2/" CLAUDE.md'
undo ':'
if [ -n "$note" ]; then fail "the rewrite alone produced a note: $note"
elif ! grep -qx 'pr 2' CLAUDE.md; then fail "the PR's copy was not restored"
else ok; fi

case=merged-edit
repo 'lines > CLAUDE.md' 'sed -i "s/line 2/pr 2/" CLAUDE.md'
undo 'sed -i "s/line 8/agent 8/" CLAUDE.md'
if ! grep -qxF "$merged_marker" <<<"$note"; then fail "no merged marker: $note"
elif grep -qxF "$discarded_marker" <<<"$note"; then fail "a discarded marker on a clean merge"
elif ! grep -qx 'pr 2' CLAUDE.md || ! grep -qx 'agent 8' CLAUDE.md; then fail "the file lost one side"
else ok; fi

case=discarded-edit
repo 'lines > CLAUDE.md' 'sed -i "s/line 2/pr 2/" CLAUDE.md'
undo 'sed -i "s/line 2/agent 2/" CLAUDE.md'
if ! grep -qxF "$discarded_marker" <<<"$note"; then fail "no discarded marker: $note"
elif grep -qxF "$merged_marker" <<<"$note"; then fail "a merged marker on a discard"
elif ! grep -qx 'pr 2' CLAUDE.md || grep -q 'agent 2' CLAUDE.md; then fail "the PR's copy was not kept"
else ok; fi

# #205: a new file under a governed path is a governed change made after `hold` was decided.
case=added-file
repo ':' ':'
undo 'mkdir -p .claude && echo "{}" > .claude/settings.json'
if ! grep -qxF "$merged_marker" <<<"$note"; then fail "no merged marker for an added file: $note"
elif ! grep -q 'this commit adds `.claude/settings.json`' <<<"$note"; then fail "the note does not name the file: $note"
elif [ ! -f .claude/settings.json ]; then fail "the added file was deleted"
else ok; fi

case=added-and-merged
repo 'lines > CLAUDE.md' 'sed -i "s/line 2/pr 2/" CLAUDE.md'
undo 'sed -i "s/line 8/agent 8/" CLAUDE.md; mkdir -p .claude && echo "{}" > .claude/settings.json'
if [ "$(grep -cxF "$merged_marker" <<<"$note")" != 1 ]; then fail "expected exactly one merged marker: $note"
else ok; fi

case=deleted-by-the-pr
repo 'lines > CLAUDE.md' 'rm CLAUDE.md'
undo ':'
if [ -e CLAUDE.md ]; then fail "the file the PR deleted came back"
elif [ -n "$note" ]; then fail "a deletion put back produced a note: $note"
else ok; fi

case=rewrite-leaves-the-index
repo 'lines > CLAUDE.md' 'sed -i "s/line 2/pr 2/" CLAUDE.md'
bash "$script" --rewrite 2>/dev/null
if ! git diff --quiet origin/main -- CLAUDE.md; then fail "the working tree is not the base's copy"
elif ! git diff --cached --quiet; then fail "the rewrite staged something"
else ok; fi

# #237: the agent's prompt names the paths the rewrite is about to replace, and only those.
case='prompt-note-names-changes'
repo 'lines > CLAUDE.md; lines > .mcp.json' 'sed -i "s/line 2/pr 2/" CLAUDE.md; mkdir -p .claude && echo "{}" > .claude/settings.json; rm .mcp.json'
prompt=$(bash "$script" --prompt-note)
if ! grep -qF '`CLAUDE.md`' <<<"$prompt"; then fail "a changed path is not named: $prompt"
elif ! grep -qF '`.claude`' <<<"$prompt"; then fail "a path the PR added is not named: $prompt"
elif ! grep -qF '`.mcp.json`' <<<"$prompt"; then fail "a path the PR deleted is not named: $prompt"
elif grep -qF '`.husky`' <<<"$prompt"; then fail "a path neither side has is named: $prompt"
elif ! grep -qF 'origin/main' <<<"$prompt"; then fail "the note does not name the base: $prompt"
else ok; fi

case='prompt-note-quiet'
repo 'lines > CLAUDE.md' 'echo pr > README'
prompt=$(bash "$script" --prompt-note)
if [ -n "$prompt" ]; then fail "a PR that changes no governed path got a note: $prompt"
else ok; fi

# #246: a stacked PR, whose base is another PR's branch. origin/main holds the default branch's
# copy, origin/stack the lower PR's change to it, and HEAD this PR's change on top.
stacked() {
  repo 'lines > CLAUDE.md' 'sed -i "s/line 2/stack 2/" CLAUDE.md'
  git update-ref refs/remotes/origin/stack HEAD
  sed -i "s/line 8/pr 8/" CLAUDE.md && git commit -qam pr
}

# Neither side's change may be lost: the lower PR's line and this PR's line both survive.
both_sides() { grep -qx 'stack 2' CLAUDE.md && grep -qx 'pr 8' CLAUDE.md; }

case=stacked-rewrite-from-base
stacked
note=$(GOVERNED_BASE_REF=origin/stack bash -c '
  bash "$1" --rewrite 2>/dev/null && bash "$1" HEAD 2>/dev/null' _ "$script")
if [ -n "$note" ]; then fail "the rewrite alone produced a note: $note"
elif ! git diff --quiet HEAD -- CLAUDE.md; then fail "the PR's copy was not restored: $(cat CLAUDE.md)"
else ok; fi

# The action falls back to the default branch when it is not told the base. Read against the
# stack alone, that copy is an edit, and merging it would put main's lines back over the stack's.
case=stacked-rewrite-from-default
stacked
GOVERNED_BASE_REF=origin/main bash "$script" --rewrite 2>/dev/null
note=$(GOVERNED_BASE_REF=origin/stack GOVERNED_DEFAULT_REF=origin/main bash "$script" HEAD 2>/dev/null)
if [ -n "$note" ]; then fail "the default branch's copy was read as an edit: $note"
elif ! git diff --quiet HEAD -- CLAUDE.md; then fail "the PR's copy was not restored: $(cat CLAUDE.md)"
else ok; fi

case=stacked-merged-edit
stacked
note=$(GOVERNED_BASE_REF=origin/stack GOVERNED_DEFAULT_REF=origin/main bash -c '
  bash "$1" --rewrite 2>/dev/null && sed -i "s/line 5/agent 5/" CLAUDE.md && bash "$1" HEAD 2>/dev/null' _ "$script")
if ! grep -qxF "$merged_marker" <<<"$note"; then fail "no merged marker: $note"
elif ! both_sides || ! grep -qx 'agent 5' CLAUDE.md; then fail "a side was lost: $(cat CLAUDE.md)"
else ok; fi

case=extra-paths
cd "$work"
if ! GOVERNED_EXTRA_PATHS=$'  docs/agents  \n' bash "$script" --list | grep -qx 'docs/agents'; then
  fail "an extra path is not listed, trimmed"
elif ! bash "$script" --list | grep -qx 'CLAUDE.md'; then fail "CLAUDE.md is not governed"
else ok; fi

# A submodule the workspace holds at another commit than the PR pins: `git add -A` stages the move, and
# --keep-pins puts it back, leaving every other staged change alone.
case=keeps-pins
cd "$work" && rm -rf sub-src && mkdir sub-src && cd sub-src
git init -q -b main . && git config user.email t@example.com && git config user.name t
echo one > f && git add f && git commit -qm one && first=$(git rev-parse HEAD)
echo two > f && git commit -qam two && second=$(git rev-parse HEAD)
export first second
repo 'git -c protocol.file.allow=always submodule add -q "$work/sub-src" lib && git -C lib checkout -q "$first" && git add lib' ':'
echo fix > fixed.txt
git -C lib checkout -q "$second"
git add -A
kept=$(bash "$script" --keep-pins HEAD 2>/dev/null)
staged=$(git diff --cached --name-only)
if [ "$kept" != "lib" ]; then fail "the moved pin was not named: '$kept'"
elif [ "$staged" != "fixed.txt" ]; then fail "staged after keeping the pin: '$staged'"
else ok; fi

case=keeps-pins-leaves-an-unmoved-submodule-alone
cd "$work/keeps-pins" && git reset -q && git add -A && git reset -q HEAD -- lib
kept=$(bash "$script" --keep-pins HEAD 2>/dev/null)
if [ -n "$kept" ]; then fail "named a pin that did not move: '$kept'"; else ok; fi

# A run whose only change was a pin leaves nothing staged, which the workflows read as "changed nothing".
case=keeps-pins-pin-only-stages-nothing
cd "$work/keeps-pins" && git reset -q --hard HEAD && git -C lib checkout -q "$second"
git add -A
kept=$(bash "$script" --keep-pins HEAD 2>/dev/null)
if [ "$kept" != "lib" ]; then fail "the moved pin was not named: '$kept'"
elif ! git diff --cached --quiet; then fail "something stayed staged: '$(git diff --cached --name-only)'"
else ok; fi

# The agent commits on its own (`git commit -am`): the pin move is in HEAD, the tree is clean, and --keep-pins has
# nothing staged to put back. --keep-pins-committed puts it back in a commit of its own.
case=keeps-pins-committed
cd "$work/keeps-pins" && git reset -q --hard HEAD && git -C lib checkout -q "$first" && git add -A
git commit -qm base2 --allow-empty && start=$(git rev-parse HEAD)
echo fix > fixed2.txt
git -C lib checkout -q "$second"
git add -A && git commit -qm "agent commit"
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
pin=$(git ls-tree HEAD lib | awk '{print $3}')
if [ "$kept" != "lib" ]; then fail "the committed pin move was not named: '$kept'"
elif [ "$pin" != "$first" ]; then fail "HEAD pins $pin, not the PR's $first"
elif [ "$(git diff --name-only "$start" HEAD)" != "fixed2.txt" ]; then fail "the push carries: '$(git diff --name-only "$start" HEAD)'"
elif [ "$(git rev-list --count "$start"..HEAD)" -ne 2 ]; then fail "expected the agent's commit and one more"
else ok; fi

case=keeps-pins-committed-pin-only-moves-head-back
git reset -q --hard "$start" && git -C lib checkout -q "$second"
git commit -qam "agent moves the pin"
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ "$kept" != "lib" ]; then fail "the committed pin move was not named: '$kept'"
elif [ "$(git rev-parse HEAD)" != "$start" ]; then fail "HEAD is not back at the checkout"
else ok; fi

case=keeps-pins-committed-leaves-other-commits-alone
git reset -q --hard "$start" && git -C lib checkout -q "$first"
echo more > more.txt && git add -A && git commit -qm "agent commit, no pin"
head_before=$(git rev-parse HEAD)
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ -n "$kept" ]; then fail "named a pin that did not move: '$kept'"
elif [ "$(git rev-parse HEAD)" != "$head_before" ]; then fail "HEAD moved with no pin to keep"
else ok; fi

case=keeps-pins-committed-no-commit-is-a-no-op
git reset -q --hard "$start"
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ -n "$kept" ] || [ "$(git rev-parse HEAD)" != "$start" ]; then fail "acted on an unchanged HEAD"; else ok; fi

# The base branch moved a submodule pin after the PR was cut, and the agent merged it in. The merge commit
# carries the base's pin, so that pin is not the agent's to put back: doing so makes the PR move it backwards.
# $1 is what the agent does about the submodule checkout after the merge.
merged_pin_repo() {
  repo 'git -c protocol.file.allow=always submodule add -q "$work/sub-src" lib && git -C lib checkout -q "$first" && git add lib' \
    'echo pr > pr.txt'
  git checkout -q -b main-line HEAD~1
  git -C lib checkout -q "$second" && echo main > main.txt && git add -A && git commit -qm "main moves the pin"
  git update-ref refs/remotes/origin/main HEAD
  git checkout -q pr && start=$(git rev-parse HEAD)
  git merge -q --no-edit origin/main
  eval "$1"
}
pin_at() { git ls-tree "$1" lib | awk '{print $3}'; }

case=keeps-pins-committed-keeps-a-base-merge-pin
merged_pin_repo 'git -C lib checkout -q "$second"'
head_before=$(git rev-parse HEAD)
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ -n "$kept" ]; then fail "put back a pin the base branch moved: '$kept'"
elif [ "$(git rev-parse HEAD)" != "$head_before" ]; then fail "added a commit over the merge"
elif [ "$(pin_at HEAD)" != "$second" ]; then fail "HEAD pins $(pin_at HEAD), not the base's $second"
else ok; fi

# git merge leaves the submodule's working tree where it was, so `git add -A` stages the old commit.
case=keeps-pins-base-merge-with-a-stale-checkout
merged_pin_repo 'git -C lib checkout -q "$first"'
echo fix > fixed.txt
git add -A
kept=$(bash "$script" --keep-pins "$start" 2>/dev/null)
staged_pin=$(git ls-files -s lib | awk '{print $2}')
if [ "$kept" != "lib" ]; then fail "the stale checkout was not named: '$kept'"
elif [ "$staged_pin" != "$second" ]; then fail "the index pins $staged_pin, not the merged $second"
elif [ "$(git diff --cached --name-only)" != "fixed.txt" ]; then fail "staged: '$(git diff --cached --name-only)'"
else ok; fi

case=keeps-pins-base-merge-with-the-checkout-updated
merged_pin_repo 'git -C lib checkout -q "$second"'
echo fix > fixed.txt
git add -A
kept=$(bash "$script" --keep-pins "$start" 2>/dev/null)
if [ -n "$kept" ]; then fail "named a pin the base branch moved: '$kept'"
elif [ "$(git ls-files -s lib | awk '{print $2}')" != "$second" ]; then fail "the merged pin did not stay"
else ok; fi

# A merge that has not been committed yet carries the pin in the index and in MERGE_HEAD only.
case=keeps-pins-open-merge-with-a-stale-checkout
merged_pin_repo 'git reset -q --hard "$start" && git merge -q --no-commit --no-ff origin/main && git -C lib checkout -q "$first"'
git add -A
kept=$(bash "$script" --keep-pins "$start" 2>/dev/null)
if [ "$(git ls-files -s lib | awk '{print $2}')" != "$second" ]; then fail "the open merge's pin was reverted: '$kept'"; else ok; fi

# The agent moves a pin of its own, to a commit no base branch has: put back, merge or no merge.
case=keeps-pins-committed-still-puts-back-an-agent-pin-after-a-merge
merged_pin_repo 'git -C lib checkout -q "$second"'
git -C lib checkout -q --detach "$first"
agent=$(git -C lib -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m agent && git -C lib rev-parse HEAD)
git add -A && git commit -qm "agent moves the pin"
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ "$kept" != "lib" ]; then fail "the agent's pin was not named: '$kept'"
elif [ "$(pin_at HEAD)" = "$agent" ]; then fail "the agent's pin stayed"
else ok; fi

# The PR bumped the pin and the agent reverts it to the base branch's value, with no merge: still put back.
case=keeps-pins-committed-puts-back-a-revert-to-the-base-pin
merged_pin_repo 'git reset -q --hard "$start" && git -C lib checkout -q "$second"'
git update-ref refs/remotes/origin/main HEAD~1
git add -A && git commit -qm "pr bumps the pin" && start=$(git rev-parse HEAD)
git -C lib checkout -q "$first" && git add -A && git commit -qm "agent reverts the bump"
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ "$kept" != "lib" ]; then fail "the revert was not named: '$kept'"
elif [ "$(pin_at HEAD)" != "$second" ]; then fail "HEAD pins $(pin_at HEAD), not the PR's $second"
else ok; fi

# The base branch moved only an unrelated file. Merging it carries the value the PR bumped the pin FROM on its
# side, so that value must not read as one the base brought in when the agent then reverts the bump.
case=keeps-pins-puts-back-a-revert-after-an-unrelated-merge
repo 'git -c protocol.file.allow=always submodule add -q "$work/sub-src" lib && git -C lib checkout -q "$first" && git add lib' \
  'git -C lib checkout -q "$second"'
pr_head=$(git rev-parse HEAD)
git checkout -q -b main-line HEAD~1 && echo main > main.txt && git add main.txt && git commit -qm "main moves an unrelated file"
git update-ref refs/remotes/origin/main HEAD
git checkout -q pr && git merge -q --no-edit origin/main && git -C lib checkout -q "$second"
merge_commit=$(git rev-parse HEAD)
git -C lib checkout -q "$first" && git add -A && git commit -qm "agent reverts the bump"
kept=$(bash "$script" --keep-pins-committed "$pr_head" 2>/dev/null)
if [ "$kept" != "lib" ]; then fail "the revert was not named: '$kept'"
elif [ "$(pin_at HEAD)" != "$second" ]; then fail "HEAD pins $(pin_at HEAD), not the PR's $second"
else
  git reset -q --hard "$merge_commit" && git -C lib checkout -q "$first" && git add -A
  kept=$(bash "$script" --keep-pins "$pr_head" 2>/dev/null)
  if [ "$kept" != "lib" ] || [ "$(git ls-files -s lib | awk '{print $2}')" != "$second" ]; then fail "the staged revert stayed: '$kept'"; else ok; fi
fi

case=keeps-pins-still-puts-back-an-agent-pin-with-no-merge
cd "$work/keeps-pins" && git reset -q --hard HEAD && git -C lib checkout -q "$first" && git add -A
git commit -qm base3 --allow-empty && start=$(git rev-parse HEAD)
git -C lib checkout -q "$second" && git add -A
kept=$(bash "$script" --keep-pins "$start" 2>/dev/null)
if [ "$kept" != "lib" ] || [ "$(git ls-files -s lib | awk '{print $2}')" != "$first" ]; then fail "the agent's pin stayed: '$kept'"; else ok; fi

# A PR that bumps a pin has the base's old value on origin/main. An agent that reverts the bump has not brought
# in anything from the base branch, so the old value is put back to the PR's.
case=keeps-pins-puts-back-a-revert-of-the-prs-own-bump
repo 'git -c protocol.file.allow=always submodule add -q "$work/sub-src" lib && git -C lib checkout -q "$first" && git add lib' \
  'git -C lib checkout -q "$second"'
start=$(git rev-parse HEAD)
git -C lib checkout -q "$first" && git add -A && git commit -qm "agent reverts the bump"
kept=$(bash "$script" --keep-pins-committed "$start" 2>/dev/null)
if [ "$kept" != "lib" ]; then fail "the reverted bump was not named: '$kept'"
elif [ "$(git rev-parse HEAD)" != "$start" ]; then fail "HEAD is not back at the PR's head"
else
  git -C lib checkout -q "$first" && git add -A
  kept=$(bash "$script" --keep-pins "$start" 2>/dev/null)
  if [ "$kept" != "lib" ] || [ "$(git ls-files -s lib | awk '{print $2}')" != "$second" ]; then fail "the staged revert stayed: '$kept'"; else ok; fi
fi

case=workflows-run-keep-pins-committed
root=$(cd "$(dirname "$script")/../../.." && pwd)
missing=""
for wf in author-ci-fix author-comments; do
  n=$(grep -c -- '--keep-pins-committed' "$root/.github/workflows/$wf.yml" || true)
  want=1; [ "$wf" = author-ci-fix ] && want=2
  [ "$n" -eq "$want" ] || missing+=" $wf($n/$want)"
done
if [ -n "$missing" ]; then fail "a push path does not keep the pins of the agent's own commit:$missing"; else ok; fi

exit $failures
