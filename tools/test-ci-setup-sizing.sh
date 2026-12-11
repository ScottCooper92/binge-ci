#!/usr/bin/env bash
#
# Holds the ci-setup action's sizing ladder. Gradle's heap and the screenshot workers are chosen from the
# runner's usable memory, and a wrong rung is an out-of-memory kill in a consumer's build, not a Gradle
# error. This runs the two steps that decide it against each size, with the memory and the runner kind
# filled in the way the action's own expressions would.
#
# What it holds: a hosted runner keeps its settings whatever the memory says; an undetected runner (0) and
# one of 24 GB or more get the large rung; a runner under 12 GB gets the small one and a single worker;
# a runner from 12 to 23 GB keeps the middle rung; and the screenshot workers follow the same sizes. The
# runner's CI_SIZING_GB only lowers the detected memory, is ignored when unset, junk or not lower, and is never
# read on a hosted runner.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
action="$root/.github/actions/ci-setup/action.yml"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
pass() { echo "ok    $1"; }

python3 -I - "$action" "$work" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["runs"]["steps"]
for key, name in (("runner", "Identify the runner"), ("tune", "Tune Gradle for CI runners"), ("workers", "Size screenshot workers to runner RAM")):
    hits = [s for s in steps if s.get("name") == name]
    if len(hits) != 1:
        sys.exit(f"{name} is not in the action exactly once")
    open(f"{sys.argv[2]}/{key}.sh", "w").write(hits[0]["run"])
PY

# $1 hosted, $2 memory in GB: prints "<jvmargs>|<kotlin>|<workers max>|<screenshot workers>".
run() {
  local dir="$work/home-$1-$2"
  mkdir -p "$dir"
  : > "$dir/env"
  local sub="s/\${{ steps.runner.outputs.mem_gb }}/$2/g; s/\${{ steps.runner.outputs.hosted }}/$1/g"
  sed "$sub" "$work/tune.sh" > "$dir/tune.sh"
  sed "$sub" "$work/workers.sh" > "$dir/workers.sh"
  GRADLE_USER_HOME="$dir/gradle" bash "$dir/tune.sh" > /dev/null
  GITHUB_ENV="$dir/env" bash "$dir/workers.sh" > /dev/null
  local props="$dir/gradle/gradle.properties"
  printf '%s|%s|%s|%s' \
    "$(sed -n 's/^org.gradle.jvmargs=-\(Xmx[0-9a-z]*\) .*/\1/p' "$props")" \
    "$(sed -n 's/^kotlin.daemon.jvmargs=-//p' "$props")" \
    "$(sed -n 's/^org.gradle.workers.max=//p' "$props")" \
    "$(sed -n 's/^SCREENSHOT_MAX_WORKERS=//p' "$dir/env")"
}
check() { # $1 description, $2 hosted, $3 memory, $4 expected
  local got
  got=$(run "$2" "$3")
  [ "$got" = "$4" ] && pass "$1" || fail "$1: expected $4, got $got"
}

check "an 8 GB runner gets the small rung and one worker" false 8 "Xmx4g|Xmx768m|1|1"
check "a 1 GB runner gets the small rung" false 1 "Xmx4g|Xmx768m|1|1"
check "an 11 GB runner is still small" false 11 "Xmx4g|Xmx768m|1|1"
check "a 12 GB runner keeps the middle rung" false 12 "Xmx6g|Xmx1g|2|2"
check "a 23 GB runner keeps the middle rung" false 23 "Xmx6g|Xmx1g|2|2"
check "a 24 GB runner gets the large rung" false 24 "Xmx10g|Xmx2g|5|2"
check "a 28 GB runner gets four screenshot workers" false 28 "Xmx10g|Xmx2g|5|4"
check "a 40 GB runner gets six screenshot workers" false 40 "Xmx10g|Xmx2g|5|6"
check "an undetected runner gets the large rung and four workers" false 0 "Xmx10g|Xmx2g|5|4"
check "a hosted runner is the same whatever its memory" true 8 "Xmx4g|Xmx1g|2|2"
check "a hosted runner with more memory is the same" true 64 "Xmx4g|Xmx1g|2|2"

# The runner step reads the sizing variable; $1 RUNNER_ENVIRONMENT, $2 detected GB, $3 CI_SIZING_GB (may be empty).
# Prints the mem_gb it outputs and, on a second line, whether it logged anything about CI_SIZING_GB.
runner_mem() {
  local dir="$work/runner-$1-$2-${3:-unset}"
  mkdir -p "$dir"
  printf 'MemTotal: %s kB\n' $(( $2 * 1024 * 1024 )) > "$dir/meminfo"
  : > "$dir/out"
  local env_args=(RUNNER_ENVIRONMENT="$1" CI_SETUP_MEMINFO_PATH="$dir/meminfo" CI_SETUP_CGROUP_FILE="$dir/none" GITHUB_OUTPUT="$dir/out")
  if [ -n "$3" ]; then env_args+=(CI_SIZING_GB="$3"); fi
  env "${env_args[@]}" bash "$work/runner.sh" > "$dir/log"
  sed -n 's/^mem_gb=//p' "$dir/out"
  grep -c 'CI_SIZING_GB' "$dir/log" || true
}
check_runner() { # $1 description, $2 runner env, $3 detected, $4 CI_SIZING_GB, $5 expected mem_gb, $6 expected log lines
  local got
  got=$(runner_mem "$2" "$3" "$4" | tr '\n' ' ')
  [ "$got" = "$5 $6 " ] && pass "$1" || fail "$1: expected '$5 $6', got '$got'"
}
check_runner "CI_SIZING_GB unset leaves the detected memory alone and says nothing" self-hosted 32 "" 32 0
check_runner "a lower CI_SIZING_GB lowers the memory and logs it" self-hosted 32 10 10 1
check_runner "a CI_SIZING_GB above the detected memory changes nothing" self-hosted 8 32 8 1
check_runner "a CI_SIZING_GB equal to the detected memory changes nothing" self-hosted 8 8 8 1
check_runner "a non-numeric CI_SIZING_GB is ignored" self-hosted 32 lots 32 1
check_runner "a zero CI_SIZING_GB is ignored" self-hosted 32 0 32 1
check_runner "a CI_SIZING_GB with a leading zero is ignored" self-hosted 32 08 32 1
check_runner "an undetected runner takes CI_SIZING_GB" self-hosted 0 8 8 1
check_runner "an undetected runner with no CI_SIZING_GB stays undetected" self-hosted 0 "" 0 0
check_runner "an undetected runner ignores a junk CI_SIZING_GB" self-hosted 0 lots 0 1
check_runner "a negative CI_SIZING_GB is ignored" self-hosted 32 -4 32 1
check_runner "a decimal CI_SIZING_GB is ignored" self-hosted 32 10.5 32 1
check_runner "a hosted runner never reads CI_SIZING_GB" github-hosted 32 10 32 0
grep -q 'CI_SIZING_GB=8 (memory not detected)' "$work/runner-self-hosted-0-8/log" \
  && pass "the undetected line says so" || fail "the undetected sizing line is missing or wrong"
grep -q "leading zero" "$work/runner-self-hosted-32-08/log" \
  && pass "a leading zero is named as such" || fail "the leading-zero message is wrong"
grep -q 'sizing to CI_SIZING_GB=10 (detected 32 GB)' "$work/runner-self-hosted-32-10/log" \
  && pass "the sizing line names both values" || fail "the sizing line is missing or wrong"

# A consumer's own Kotlin daemon heap is never lowered: the larger of the rung's and the project's is kept, on a
# self-hosted runner only, and only for a plain -Xmx value.
kotlin_heap() { # $1 hosted, $2 memory, $3 the project's gradle.properties line (may be empty)
  local dir="$work/kotlin-$1-$2-$RANDOM"
  mkdir -p "$dir/proj"
  if [ -n "$3" ]; then printf '%s\n' "org.gradle.parallel=true" "$3" > "$dir/proj/gradle.properties"; fi
  sed "s/\${{ steps.runner.outputs.mem_gb }}/$2/g; s/\${{ steps.runner.outputs.hosted }}/$1/g" "$work/tune.sh" > "$dir/tune.sh"
  (cd "$dir/proj" && GRADLE_USER_HOME="$dir/gradle" bash "$dir/tune.sh" > /dev/null)
  sed -n 's/^kotlin.daemon.jvmargs=//p' "$dir/gradle/gradle.properties"
}
check_kotlin() { # $1 description, $2 hosted, $3 memory, $4 project line, $5 expected
  local got
  got=$(kotlin_heap "$2" "$3" "$4")
  [ "$got" = "$5" ] && pass "$1" || fail "$1: expected '$5', got '$got'"
}
check_kotlin "no project setting keeps the rung's heap" false 8 "" "-Xmx768m"
check_kotlin "a larger project heap is kept on the small rung" false 8 "kotlin.daemon.jvmargs=-Xmx2g" "-Xmx2g"
check_kotlin "a larger project heap is kept on the middle rung, in MB" false 16 "kotlin.daemon.jvmargs=-Xmx1536m" "-Xmx1536m"
check_kotlin "a larger project heap is kept on the large rung" false 32 "kotlin.daemon.jvmargs = -Xmx3g" "-Xmx3g"
check_kotlin "a larger project heap is kept on an undetected runner" false 0 "kotlin.daemon.jvmargs=-Xmx4g" "-Xmx4g"
check_kotlin "a smaller project heap does not lower the rung's" false 32 "kotlin.daemon.jvmargs=-Xmx512m" "-Xmx2g"
check_kotlin "an equal project heap changes nothing" false 16 "kotlin.daemon.jvmargs=-Xmx1g" "-Xmx1g"
check_kotlin "a project value with other options is not read" false 8 "kotlin.daemon.jvmargs=-Xmx4g -XX:+UseParallelGC" "-Xmx768m"
check_kotlin "a project value that is not a plain -Xmx is not read" false 8 "kotlin.daemon.jvmargs=-Xms4g" "-Xmx768m"
check_kotlin "a hosted runner keeps its own heap" true 8 "kotlin.daemon.jvmargs=-Xmx4g" "-Xmx1g"

props=$(cat "$work/home-false-8/gradle/gradle.properties")
for opt in "-XX:MaxMetaspaceSize=768m" "-XX:+UseParallelGC" "-XX:+HeapDumpOnOutOfMemoryError"; do
  grep -qF -- "$opt" <<<"$props" && pass "the small rung keeps $opt" || fail "the small rung lost $opt"
done
[ "$failures" -eq 0 ]
