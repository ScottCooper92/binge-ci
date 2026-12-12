#!/usr/bin/env bash
#
# Holds the step that drops actions/checkout's credential before an author agent runs. It must leave no
# credential in the git config whichever way the checkout kept one, fail when one is still there, and
# sit in every author agent job before the agent with the agent's own `if:` - never behind the
# toolchain or a gradlew check, which is the gap this closes. Runs the script against scratch repositories.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/.github/actions/drop-checkout-credential/drop-checkout-credential.sh"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

# One line per agent job: "<file> <job> <step index> <agent index> <same if> <names the toolchain or gradlew> <uses the action>".
python3 -I - "$root" > "$work/layout" <<'PY'
import re, sys, yaml
root = sys.argv[1]
want = {"author-ci-fix.yml": 2, "author-comments.yml": 1, "author-conflicts.yml": 1}
norm = lambda s: re.sub(r"\s+", " ", str(s)).strip()
for f, expected in want.items():
    wf = yaml.safe_load(open(f"{root}/.github/workflows/{f}"))
    found = 0
    for job, body in wf["jobs"].items():
        steps = body.get("steps", [])
        agents = [k for k, s in enumerate(steps) if "claude-code-action" in s.get("uses", "")]
        if not agents:
            continue
        found += 1
        agent = agents[0]
        drops = [k for k, s in enumerate(steps) if "drop-checkout-credential" in s.get("uses", "")]
        if len(drops) != 1:
            print(f, job, "NODROP", len(drops))
            continue
        d = drops[0]
        cond = norm(steps[d].get("if", ""))
        same = cond == norm(steps[agent].get("if", ""))
        # The agent's `if` in author-ci-fix also carries other skips; the drop may be wider, never narrower.
        weaker = all(part.strip() in norm(steps[agent].get("if", "")) for part in cond.split("&&")) and bool(cond)
        gated = bool(re.search(r"toolchain|gradlew", cond))
        print(f, job, d, agent, weaker, gated)
    if found != expected:
        print(f, "EXPECTED", expected, "FOUND", found)
PY
if grep -qE 'EXPECTED|NODROP' "$work/layout"; then fail "an agent job is missing the step: $(grep -E 'EXPECTED|NODROP' "$work/layout" | tr '\n' ';')"; fi
jobs=0
while read -r file job step agent implied gated; do
  jobs=$((jobs + 1))
  [ "$step" -lt "$agent" ] && ok "$file/$job: before the agent" || fail "$file/$job: the step must come before the agent"
  [ "$gated" = False ] && ok "$file/$job: not gated on the toolchain or a gradlew" || fail "$file/$job: the step is gated on the toolchain or a gradlew"
  [ "$implied" = True ] && ok "$file/$job: runs whenever the agent does" || fail "$file/$job: the step's conditions are not all the agent's"
done < <(grep -vE 'EXPECTED|NODROP' "$work/layout")
[ "$jobs" -eq 4 ] && ok "four agent jobs carry the step" || fail "expected four agent jobs, found $jobs"

# Each Gradle warm-up must come after it, so the PR's gradlew never runs beside the credential.
python3 -I - "$root" > "$work/warm" <<'PY'
import sys, yaml
root = sys.argv[1]
for f in ("author-ci-fix.yml", "author-comments.yml"):
    wf = yaml.safe_load(open(f"{root}/.github/workflows/{f}"))
    for job, body in wf["jobs"].items():
        steps = body.get("steps", [])
        names = [s.get("name", "") for s in steps]
        if "Warm the Gradle wrapper" in names:
            drop = next(k for k, s in enumerate(steps) if "drop-checkout-credential" in s.get("uses", ""))
            print(f, job, names.index("Warm the Gradle wrapper") > drop)
PY
[ "$(wc -l < "$work/warm")" -eq 3 ] || fail "expected three warm-up steps"
while read -r file job after; do
  [ "$after" = True ] && ok "$file/$job: the warm-up runs after the drop" || fail "$file/$job: the warm-up runs before the drop"
done < "$work/warm"

# Seed a repository the way each checkout version leaves it, run the script, and report what remains.
seed() { # seed <name> <extraheader yes|no> <includeif yes|no>
  local dir="$work/$1" tmp="$work/tmp-$1"
  mkdir -p "$dir" "$tmp"
  git -C "$dir" init -q
  if [ "$2" = yes ]; then git -C "$dir" config --local http.https://github.com/.extraheader "AUTHORIZATION: basic c2VjcmV0"; fi
  if [ "$3" = yes ]; then
    printf '[http "https://github.com/"]\n\textraheader = AUTHORIZATION: basic c2VjcmV0\n' > "$tmp/git-credentials-1.config"
    git -C "$dir" config --local "includeIf.gitdir:$dir/.git.path" "$tmp/git-credentials-1.config"
  fi
}
run_script() { (cd "$work/$1" && env -i PATH="$PATH" HOME="$work" RUNNER_TEMP="$work/tmp-$1" bash "$script" 2>&1); }
left() { git -C "$work/$1" config --local --get-regexp 'extraheader|^includeif' || true; }

for case in "v7 includeIf and file|no|yes" "older extraheader|yes|no" "both|yes|yes" "neither|no|no"; do
  IFS='|' read -r name eh inc <<<"$case"; key=${name// /-}
  seed "$key" "$eh" "$inc"
  rc=0; log=$(run_script "$key") || rc=$?
  if [ "$rc" -ne 0 ]; then fail "$name: the script failed: $log"; continue; fi
  [ -z "$(left "$key")" ] && ok "$name: nothing left in the git config" || fail "$name: left $(left "$key")"
  [ ! -e "$work/tmp-$key/git-credentials-1.config" ] && ok "$name: no credential file under RUNNER_TEMP" || fail "$name: the credential file is still there"
done

# A file outside RUNNER_TEMP is not this script's to delete, though the entry pointing at it goes.
seed outside no no
printf 'keep\n' > "$work/elsewhere.config"
git -C "$work/outside" config --local "includeIf.gitdir:$work/outside/.git.path" "$work/elsewhere.config"
rc=0; log=$(run_script outside) || rc=$?
[ "$rc" -eq 0 ] && [ -z "$(left outside)" ] && [ -e "$work/elsewhere.config" ] \
  && ok "a file outside RUNNER_TEMP is kept, its entry removed" || fail "outside RUNNER_TEMP: rc=$rc $log"

# The check must catch what the removal cannot: a credential in a form it did not unset fails the step.
seed stuck no no
git -C "$work/stuck" config --local http.https://example.com/.extraheader "AUTHORIZATION: basic c2VjcmV0"
rc=0; log=$(run_script stuck) || rc=$?
{ [ "$rc" -ne 0 ] && grep -q '^::error::' <<<"$log"; } && ok "an extraheader for another URL fails the step" || fail "a leftover credential passed: rc=$rc $log"

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all drop-checkout-credential cases pass"
