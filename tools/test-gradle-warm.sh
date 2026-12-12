#!/usr/bin/env bash
#
# Holds the "Warm the Gradle wrapper" step the author-ci-fix and author-comments agent jobs run before the
# agent starts. It must retry a failed wrapper download, fail the job loudly when it cannot, skip a checkout
# with no gradlew, and sit after the toolchain set-up and before anything that starts the agent. The step is
# copied into three jobs, so the copies are held identical. Runs the step against a stubbed `gradlew`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

# Writes each copy of the step to $work/step.N.sh, and prints "<file> <job> <index of the step> <index of the
# toolchain step> <index of the build-cache step> <index of the first step that runs claude-code-action>".
python3 -I - "$root" "$work" > "$work/layout" <<'PY'
import sys, yaml
root, work = sys.argv[1], sys.argv[2]
n = 0
for f, jobs_expected in (("author-ci-fix.yml", 2), ("author-comments.yml", 1)):
    wf = yaml.safe_load(open(f"{root}/.github/workflows/{f}"))
    found = 0
    for job, body in wf["jobs"].items():
        steps = body.get("steps", [])
        names = [s.get("name", "") for s in steps]
        if "Warm the Gradle wrapper" not in names:
            continue
        found += 1
        n += 1
        i = names.index("Warm the Gradle wrapper")
        open(f"{work}/step.{n}.sh", "w").write(steps[i]["run"])
        tool = max(k for k, s in enumerate(steps) if s.get("name", "").startswith("Set up the build toolchain") or s.get("name") == "Set up Gradle")
        cache = names.index("Use the build cache (read-only)")
        agent = next(k for k, s in enumerate(steps) if "claude-code-action" in s.get("uses", ""))
        cond = steps[i].get("if", "")
        print(f, job, i, tool, cache, agent, "toolchain" in cond and "none" in cond)
    if found != jobs_expected:
        print(f, "EXPECTED", jobs_expected, "FOUND", found)
PY
if grep -q EXPECTED "$work/layout"; then fail "a copy of the step is missing: $(grep EXPECTED "$work/layout")"; fi

while read -r file job step tool cache agent guarded; do
  [ "$guarded" = "True" ] || fail "$file/$job: the step is not skipped for toolchain none"
  [ "$step" -gt "$tool" ] && [ "$step" -gt "$cache" ] && ok "$file/$job: after the toolchain and the build cache" \
    || fail "$file/$job: the step must come after the toolchain set-up and the cache step"
  [ "$step" -lt "$agent" ] && ok "$file/$job: before the agent" || fail "$file/$job: the step must come before the agent"
done < <(grep -v EXPECTED "$work/layout")

copies=$(find "$work" -name 'step.*.sh' | wc -l)
[ "$copies" -eq 3 ] && ok "three copies of the step" || fail "expected three copies, found $copies"
first=$(md5sum < "$work/step.1.sh")
same=true
for f in "$work"/step.*.sh; do [ "$(md5sum < "$f")" = "$first" ] || same=false; done
[ "$same" = true ] \
  && ok "the copies are identical" || fail "the copies differ"

# The stubbed wrapper fails its first $FAILS invocations, counted in a file; `sleep` and `timeout` are stubbed so
# the test neither waits nor depends on coreutils' timeout.
mkdir -p "$work/bin"
printf '#!/usr/bin/env bash\necho "$*" >> "$WORK/sleeps"\n' > "$work/bin/sleep"
printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' > "$work/bin/timeout"
chmod +x "$work/bin/sleep" "$work/bin/timeout"

# The PR's gradlew must not run beside the checkout's write credential: seed both ways a checkout keeps one, and
# have the stubbed wrapper write down what git config it can still see.
cred_dir=$(mktemp -d -p "$work")
git -C "$cred_dir" init -q
mkdir -p "$work/tmp"
printf '[http "https://github.com/"]\n\textraheader = AUTHORIZATION: basic c2VjcmV0\n' > "$work/tmp/git-credentials-1.config"
git -C "$cred_dir" config --local http.https://github.com/.extraheader "AUTHORIZATION: basic c2VjcmV0"
git -C "$cred_dir" config --local "includeIf.gitdir:$cred_dir/.git.path" "$work/tmp/git-credentials-1.config"
printf '#!/bin/sh\ngit config --local --get-regexp "extraheader|^includeif" > "%s/seen" || : > "%s/seen"\n' "$cred_dir" "$cred_dir" > "$cred_dir/gradlew"
log=$(cd "$cred_dir" && env -i PATH="$work/bin:$PATH" WORK="$work" RUNNER_TEMP="$work/tmp" bash "$work/step.1.sh" 2>&1) \
  || fail "credential case: the step failed: $log"
[ -f "$cred_dir/seen" ] && [ ! -s "$cred_dir/seen" ] && ok "no checkout credential is in the git config when gradlew runs" \
  || fail "gradlew ran beside a credential: $(cat "$cred_dir/seen" 2>/dev/null)"
[ ! -e "$work/tmp/git-credentials-1.config" ] && ok "the credential file under RUNNER_TEMP is removed" || fail "the credential file is still there"
run_step() { # run_step <name> <expected rc> <failures before success|none for no gradlew> [expected attempts]
  local name=$1 want=$2 fails=$3 attempts=${4:-} dir rc=0 log
  dir=$(mktemp -d -p "$work"); : > "$work/sleeps"; : > "$dir/calls"
  if [ "$fails" != none ]; then
    cat > "$dir/gradlew" <<SH
#!/bin/sh
echo call >> "$dir/calls"
[ "\$(wc -l < "$dir/calls")" -gt $fails ]
SH
  fi
  log=$(cd "$dir" && env -i PATH="$work/bin:$PATH" WORK="$work" bash "$work/step.1.sh" 2>&1) || rc=$?
  [ "$rc" -eq "$want" ] || { fail "$name: expected rc=$want, got $rc: $log"; return; }
  if [ -n "$attempts" ] && [ "$(wc -l < "$dir/calls")" -ne "$attempts" ]; then
    fail "$name: expected $attempts attempts, got $(wc -l < "$dir/calls")"; return
  fi
  if [ "$want" -ne 0 ]; then grep -q '^::error::' <<<"$log" || { fail "$name: no ::error:: line"; return; }; fi
  ok "$name"
}

run_step "wrapper downloads at once: one attempt" 0 0 1
run_step "two failures then success: retried" 0 2 3
run_step "three failures: fails the job with an error" 1 3 3
[ "$(wc -l < "$work/sleeps")" -eq 2 ] && ok "backs off between attempts, not after the last" || fail "expected two sleeps, got $(wc -l < "$work/sleeps")"
run_step "no gradlew: skipped, not failed" 0 none

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all gradle-warm cases pass"
