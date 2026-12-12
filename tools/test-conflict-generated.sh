#!/usr/bin/env bash
#
# Holds the conflict bot's generated-file path in author-conflicts.yml. When every unmerged path matches the
# caller's `generated_files` globs, the bot takes the default branch's copies, pushes the merge, says so once
# on the PR and leaves the regeneration to author-ci-fix. Anything else is left to the agent. The step is
# inline in a reusable workflow, so this runs it against scratch repositories and a stubbed `gh`, one case
# per outcome, and holds what keeps the agent steps and the input off when they should be.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
workflow="$root/.github/workflows/author-conflicts.yml"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
pass() { echo "ok    $1"; }

python3 - "$workflow" "$work/step.sh" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
steps = wf["jobs"]["resolve"]["steps"]
hits = [s for s in steps if s.get("id") == "generated"]
if len(hits) != 1:
    sys.exit("the generated-file step is not in the workflow exactly once")
run = hits[0]["run"].replace("${{ runner.temp }}", "$TEMP_DIR").replace("${{ matrix.pr }}", "7")
open(sys.argv[2], "w").write(run)
PY

# The step is off with no list, runs only where the frames step did not take the merge, and the steps that
# merge or resolve are skipped once it has.
python3 - "$workflow" <<'PY' || failures=$((failures + 1))
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
inputs = wf.get("on", wf.get(True))["workflow_call"]["inputs"]
steps = wf["jobs"]["resolve"]["steps"]
if inputs.get("generated_files", {}).get("default") != "":
    print("FAIL  generated_files is not an input that defaults to empty"); sys.exit(1)
names = [s.get("name", "") for s in steps]
gen = names.index("Take the default branch's copy of generated files")
png = names.index("Take the default branch's screenshot frames")
cond = " ".join(str(steps[gen]["if"]).split())
if gen < png:
    print("FAIL  the generated-file step runs before the frames step"); sys.exit(1)
for need in ("inputs.generated_files != ''", "steps.png.outputs.taken != 'true'", "steps.merge.outputs.clean != 'true'", "steps.merge.outputs.governed != 'true'"):
    if need not in cond:
        print(f"FAIL  the step's condition lacks {need}"); sys.exit(1)
later = [s for s in steps[gen + 1:] if s.get("id") in ("governed_note", "claude", "agent_token", "cc_cache", "commit")
         or s.get("name") in ("Rewrite the governed paths to the base's copy", "Commit or bail out", "Resolve with Claude")]
missing = [s["name"] for s in later if "steps.generated.outputs.taken != 'true'" not in str(s.get("if"))]
if missing or not later:
    print("FAIL  steps that still run after the files were taken: " + ", ".join(missing)); sys.exit(1)
print("ok    off without a list, after the frames step, and every merging or resolving step is skipped once it took the files")
PY

# What the path relies on: the push starts the PR's CI, and author-ci-fix acts on a failed pull_request run of it.
python3 - "$root" <<'PYEOF' || failures=$((failures + 1))
import sys, yaml
wf = yaml.safe_load(open(f"{sys.argv[1]}/.github/workflows/author-ci-fix.yml"))
cond = " ".join(str(wf["jobs"]["fix"]["if"]).split())
for need in ("workflow_run.conclusion == 'failure'", "workflow_run.event == 'pull_request'"):
    if need not in cond:
        print(f"FAIL  author-ci-fix's fix job no longer runs on {need}; the generated-file path leaves the regeneration to it"); sys.exit(1)
print("ok    author-ci-fix runs on a failed pull_request CI run, which the stale file causes")
PYEOF

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=Dev GIT_AUTHOR_EMAIL=dev@example.com GIT_COMMITTER_NAME=Dev GIT_COMMITTER_EMAIL=dev@example.com

mkdir "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
case "$1 $2" in
  "api repos/o/r/contents/.github/workflows/author-ci-fix.yml"*) [ "${STUB_NO_CIFIX:-}" = 1 ] && exit 1; echo author-ci-fix.yml ;;
  "api repos/o/r/issues/7/comments"*) printf '%s\n' "${STUB_COMMENTS:-}" ;;
  "pr comment") cat > "$GH_COMMENT" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"

# A fresh origin, a main with generated files and a branch off it; main and the branch each then change the
# files named, and the branch merges main so the conflict is open.
build() {
  local d="$work/$1"; shift
  rm -rf "$d"; mkdir -p "$d"
  git init -q --bare -b main "$d/origin.git"
  git clone -q "$d/origin.git" "$d/repo" 2> /dev/null
  (
    cd "$d/repo"
    git checkout -q -b main
    mkdir -p app/gen
    for f in translation-hashes.txt app/gen/hashes.txt app/gen/other.txt src.kt; do printf base > "$f"; done
    git add -A && git commit -q -m base && git push -q origin main
    git checkout -q -b feature/x
    for f in "$@"; do printf branch > "$f"; done
    git add -A && git commit -q -m "feat: the branch" && git push -q origin feature/x
    git checkout -q main
    for f in "$@"; do printf main > "$f"; done
    git add -A && git commit -q -m "feat: main" && git push -q origin main
    git checkout -q feature/x
    git branch -q --set-upstream-to=origin/feature/x
    git merge origin/main --no-edit > /dev/null 2>&1 || true
    git diff --name-only -z --diff-filter=U > "$d/unmerged-paths"
  )
}
run_step() { # $1 case dir; the rest, env assignments
  local d="$work/$1"; shift
  : > "$d/out"; : > "$d/gh.log"; : > "$d/comment"
  (
    cd "$d/repo"
    env -i PATH="$work/bin:$PATH" HOME="$d" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      GIT_AUTHOR_NAME=Dev GIT_AUTHOR_EMAIL=dev@example.com GIT_COMMITTER_NAME=Dev GIT_COMMITTER_EMAIL=dev@example.com \
      TEMP_DIR="$d" GITHUB_OUTPUT="$d/out" GH_LOG="$d/gh.log" GH_COMMENT="$d/comment" \
      GH_TOKEN=tok GH_REPO=o/r SHA=abc123 DEFAULT_BRANCH=main \
      GENERATED_FILES=$'translation-hashes.txt\napp/gen/*.txt' "$@" \
      bash "$work/step.sh" > "$d/step.log" 2>&1
  ) || return 1
}
expect() { # $1 description, $2 condition
  if (set -e; eval "$2") > /dev/null 2>&1; then pass "$1"; else fail "$1"; fi
}
untouched() { # $1 case dir: left to the agent
  local d=$work/$1
  expect "  nothing was pushed or committed" '[ "$(git -C "$d/origin.git" rev-parse feature/x)" = "$(git -C "$d/repo" rev-parse HEAD)" ] && [ "$(git -C "$d/repo" rev-list --parents -1 HEAD | wc -w)" -eq 2 ]'
  expect "  nothing was posted" '! grep -q "^gh pr comment" "$d/gh.log"'
  expect "  the merge is still in progress for the agent" 'git -C "$d/repo" rev-parse -q --verify MERGE_HEAD'
  expect "  and it says nothing was taken" '! grep -q taken "$d/out"'
}

echo "-- one generated file"
build one translation-hashes.txt
d=$work/one
run_step one || fail "the step failed: $(tail -3 "$d/step.log")"
expect "  reports it took the file" 'grep -qx taken=true "$d/out"'
expect "  the merge is a commit with both parents, on the branch" '[ "$(git -C "$d/repo" rev-list --parents -1 HEAD | wc -w)" -eq 3 ]'
expect "  the file is the default branch copy" '[ "$(cat "$d/repo/translation-hashes.txt")" = main ]'
expect "  and it was pushed" '[ "$(git -C "$d/repo" rev-parse HEAD)" = "$(git -C "$d/origin.git" rev-parse feature/x)" ]'
expect "  the comment carries the marker keyed to the head" 'head -n 1 "$d/comment" | grep -qx "<!-- conflict-generated:abc123 -->"'
expect "  names the file and the CI-fix bot" 'grep -q "translation-hashes.txt" "$d/comment" && grep -q "CI-fix bot" "$d/comment"'
expect "  posts exactly one comment" '[ "$(grep -c "^gh pr comment" "$d/gh.log")" -eq 1 ]'
expect "  nothing is dispatched" '! grep -q "workflow run" "$d/gh.log"'
expect "  and the token is not in the log" '! grep -q tok "$d/step.log" "$d/gh.log"'

echo "-- a glob that crosses a directory, two files"
build two translation-hashes.txt app/gen/hashes.txt
d=$work/two
run_step two || fail "the step failed: $(tail -3 "$d/step.log")"
expect "  both files are the default branch copy" '[ "$(cat "$d/repo/translation-hashes.txt")" = main ] && [ "$(cat "$d/repo/app/gen/hashes.txt")" = main ]'
expect "  the comment names both" 'grep -q "translation-hashes.txt" "$d/comment" && grep -q "app/gen/hashes.txt" "$d/comment"'

echo "-- the comment is not repeated for the same head"
build dup translation-hashes.txt
d=$work/dup
run_step dup STUB_COMMENTS='<!-- conflict-generated:abc123 -->' || fail "the step failed"
expect "  the merge still landed" 'grep -qx taken=true "$d/out"'
expect "  no second comment" '! grep -q "^gh pr comment" "$d/gh.log"'

echo "-- a generated file and a source file conflict together"
build mixed translation-hashes.txt src.kt
run_step mixed || fail "the step failed"
untouched mixed

echo "-- a file the list does not name"
build unnamed app/gen/other.txt src.kt
run_step unnamed GENERATED_FILES=translation-hashes.txt || fail "the step failed"
untouched unnamed

echo "-- no list"
build empty translation-hashes.txt
run_step empty GENERATED_FILES= || fail "the step failed"
untouched empty

echo "-- the consumer has no author-ci-fix workflow"
build nocifix translation-hashes.txt
run_step nocifix STUB_NO_CIFIX=1 || fail "the step failed"
untouched nocifix

echo "-- a file the default branch deleted"
d=$work/deleted
build deleted translation-hashes.txt
(
  cd "$d/repo" && git merge --abort
  git checkout -q main && git rm -q translation-hashes.txt && git commit -q -m "chore: drop it"
  git checkout -q feature/x
  git merge main --no-edit > /dev/null 2>&1 || true
  git diff --name-only -z --diff-filter=U > "$d/unmerged-paths"
)
run_step deleted || fail "the step failed"
expect "  a modify/delete conflict is left to the agent" '! grep -qx taken=true "$d/out" && git -C "$d/repo" rev-parse -q --verify MERGE_HEAD'

echo "-- a push that is rejected"
build rejected translation-hashes.txt
d=$work/rejected
printf '#!/bin/sh\nexit 1\n' > "$d/origin.git/hooks/pre-receive"; chmod +x "$d/origin.git/hooks/pre-receive"
if run_step rejected; then fail "a rejected push passed"; else pass "a rejected push fails the step"; fi
expect "  and nothing is posted" '! grep -q "^gh pr comment" "$d/gh.log"'

[ "$failures" -eq 0 ]
