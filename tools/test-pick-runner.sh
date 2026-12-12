#!/usr/bin/env bash
#
# Holds pick-runner.yml's routing step. Spending minutes nobody can count is the costly error, so most
# cases are about staying on own runners: pinned jobs, no token, no quota, an unreadable API, a month past
# the line. Hosted is chosen only when no own runner that carries every label is idle AND usage is under
# the line, or the usage is unreadable and the caller opted into trust_spending_limit. Runs the workflow's own step against a stubbed `gh`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
workflow="$root/.github/workflows/pick-runner.yml"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

python3 -I - "$workflow" "$work/step.sh" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
steps = wf["jobs"]["pick"]["steps"]
run = next(s["run"] for s in steps if s.get("id") == "pick")
open(sys.argv[2], "w").write(run)
PY

# The stub answers from fixture files; a missing fixture is an API failure.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *actions/runners*)
    # runners-<owner>__<repo>.json when present, else the one list every repository shares.
    repo=$(sed -E 's#.*repos/([^/]+)/([^/]+)/actions/runners.*#\1__\2#' <<<"$*")
    f="$FIXTURES/runners-$repo.json"; [ -f "$f" ] || f="$FIXTURES/runners.json" ;;
  *billing/usage*) f="$FIXTURES/usage.json" ;;
  *) exit 1 ;;
esac
[ -f "$f" ] && cat "$f" || exit 1
SH
chmod +x "$work/bin/gh"

runner() { # runner <name> <online|offline> <true|false busy> <labels...>
  local name=$1 status=$2 busy=$3; shift 3
  jq -n --arg n "$name" --arg s "$status" --argjson b "$busy" --args '{name:$n,status:$s,busy:$b,labels:[$ARGS.positional[]|{name:.}]}' "$@"
}
runners() { jq -s '{total_count: length, runners: .}' > "$FIXTURES/runners.json"; }
usage() { jq -n --argjson q "$1" '{usageItems:[{product:"actions",unitType:"Minutes",quantity:$q},{product:"git_lfs",unitType:"GigabyteHours",quantity:99999}]}' > "$FIXTURES/usage.json"; }

# expect <name> <own|hosted|error> [VAR=value...]
expect() {
  local name=$1 want=$2 out got rc; shift 2
  out="$work/out"; : > "$out"
  rc=0
  env -i PATH="$work/bin:$PATH" FIXTURES="$FIXTURES" GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY=/dev/null \
    OWN='["self-hosted","app-build"]' HOSTED='["ubuntu-latest"]' OWN_HOSTS= HOST_REPOS= SLOT_WEIGHT=0 HOST_SLOTS=2 PIN_OWN=false INCLUDED=3000 MAX_PCT=90 TRUST_LIMIT=false \
    GH_TOKEN=token REPO=o/r OWNER=o "$@" bash "$work/step.sh" >/dev/null 2>&1 || rc=$?
  if [ "$want" = error ]; then
    [ "$rc" -ne 0 ] && ok "$name" || fail "$name: expected a failure, got rc=0"
    return
  fi
  got=$(sed -n 's/^kind=//p' "$out")
  [ "$rc" -eq 0 ] && [ "$got" = "$want" ] && ok "$name" || fail "$name: expected $want, got '${got}' (rc=$rc)"
  if [ "$got" = hosted ]; then
    grep -qx 'runner=\["ubuntu-latest"\]' "$out" || fail "$name: hosted output is not the hosted runs-on"
  elif [ "$got" = own ]; then
    grep -qx 'runner=\["self-hosted","app-build"\]' "$out" || fail "$name: own output is not the own runs-on"
  fi
}

export FIXTURES="$work/fx"
reset() { rm -rf "$FIXTURES"; mkdir -p "$FIXTURES"; }

reset
{ runner a online true self-hosted Linux X64 app-build; runner b online true self-hosted Linux X64 app-build; } | runners
usage 100
expect "all own busy, usage under the line: hosted" hosted
expect "pin_own keeps a run on own runners whatever the queue and usage" own PIN_OWN=true
expect "no token: own" own GH_TOKEN=
expect "included_minutes 0: own" own INCLUDED=0
usage 2700
expect "usage at the line (90% of 3000): own" own
usage 2699
expect "usage just under the line: hosted" hosted
expect "a lower max_usage_percent moves the line" own MAX_PCT=50

reset
usage 100
{ runner a online true self-hosted Linux X64 app-build; runner b online false self-hosted Linux X64 app-build; } | runners
expect "one own runner idle: own" own
{ runner a online false SELF-HOSTED linux x64 APP-BUILD; } | runners
expect "labels match case-insensitively" own
{ runner a online false self-hosted Linux X64 other-build; runner b online true self-hosted app-build; } | runners
expect "an idle runner without every label does not count" hosted
{ runner a offline false self-hosted app-build; } | runners
expect "own runners all offline: hosted" hosted
printf '{"total_count":0,"runners":[]}' > "$FIXTURES/runners.json"
expect "no own runners registered: hosted" hosted

reset
usage 100
expect "runners unreadable: own" own
{ runner a online true self-hosted app-build; } | runners
rm "$FIXTURES/usage.json"
expect "usage unreadable: own" own
expect "usage unreadable, trust_spending_limit: hosted" hosted TRUST_LIMIT=true
expect "trust_spending_limit still needs a token" own TRUST_LIMIT=true GH_TOKEN=
expect "trust_spending_limit still needs included_minutes" own TRUST_LIMIT=true INCLUDED=0
expect "trust_spending_limit still honours pin_own" own TRUST_LIMIT=true PIN_OWN=true
{ runner a online false self-hosted app-build; } | runners
expect "trust_spending_limit with an idle own runner: own" own TRUST_LIMIT=true
{ runner a online true self-hosted app-build; } | runners
rm -f "$FIXTURES/runners.json"
expect "trust_spending_limit with runners unreadable: own" own TRUST_LIMIT=true
{ runner a online true self-hosted app-build; } | runners
usage 2700
expect "trust_spending_limit does not override a readable usage past the line" own TRUST_LIMIT=true
printf '{"usageItems":[]}' > "$FIXTURES/usage.json"
expect "no Actions usage yet this month: hosted" hosted

# --- Choosing a host. The label after the shared ones is the host; slot-N is a runner's weight. ---
HOSTS='[["self-hosted","app-build","big"],["self-hosted","app-build","small"]]'
repo_runners() { # repo_runners <owner__repo>: stdin runners, written as that repository's list
  jq -s '{total_count: length, runners: .}' > "$FIXTURES/runners-$1.json"
}
# expect_runner <name> <expected runner JSON|error> [VAR=value...]
expect_runner() {
  local name=$1 want=$2 out got rc; shift 2
  out="$work/out"; : > "$out"; rc=0
  env -i PATH="$work/bin:$PATH" FIXTURES="$FIXTURES" GITHUB_OUTPUT="$out" GITHUB_STEP_SUMMARY=/dev/null \
    OWN='[]' HOSTED='["ubuntu-latest"]' OWN_HOSTS="$HOSTS" HOST_REPOS= SLOT_WEIGHT=0 HOST_SLOTS=2 PIN_OWN=false INCLUDED=3000 MAX_PCT=90 TRUST_LIMIT=false \
    GH_TOKEN=token REPO=o/r OWNER=o "$@" bash "$work/step.sh" >/dev/null 2>&1 || rc=$?
  if [ "$want" = error ]; then
    [ "$rc" -ne 0 ] && ok "$name" || fail "$name: expected a failure, got rc=0"
    return
  fi
  got=$(sed -n 's/^runner=//p' "$out")
  [ "$rc" -eq 0 ] && [ "$got" = "$want" ] && ok "$name" || fail "$name: expected $want, got '${got}' (rc=$rc)"
}
BIG='["self-hosted","app-build","big"]'; SMALL='["self-hosted","app-build","small"]'
HOSTED_OUT='["ubuntu-latest"]'

reset
usage 100
{ runner a online false self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
expect_runner "host 1 free: host 1" "$BIG"
{ runner a online true self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
expect_runner "host 1 full, host 2 free: host 2" "$SMALL"
# Both hosts full, and hosted minutes spent: the least loaded host queues the job.
usage 2900
{ runner a online true self-hosted app-build big slot-2; runner b online true self-hosted app-build small slot-1; runner c online false self-hosted app-build small slot-1; } | runners
expect_runner "both full, no hosted minutes left: the less loaded host" "$SMALL"
{ runner a online true self-hosted app-build big slot-1; runner b online true self-hosted app-build big slot-1; runner c online true self-hosted app-build small slot-1; runner d online true self-hosted app-build small slot-1; } | runners
expect_runner "a tie goes to the first host" "$BIG"
# A busy runner on a host that has no idle one of ours still takes its slot.
usage 100
{ runner a online true self-hosted app-build big slot-2; runner b online true self-hosted app-build small slot-2; } | runners
expect_runner "every host full, minutes left: hosted" "$HOSTED_OUT"

# A host with no online runner of the caller's is never the least loaded.
usage 2900
{ runner a online true self-hosted app-build big slot-2; runner b offline false self-hosted app-build small slot-2; } | runners
expect_runner "both full, host 2's runner offline: host 1" "$BIG"
{ runner a online true self-hosted app-build big slot-2; } | runners
expect_runner "both full, the caller has no runner on host 2: host 1" "$BIG"

# Weights: a weight-2 job needs both slots free.
usage 2900
{ runner a online false self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
repo_runners o__other < <(runner x online true self-hosted other big slot-1)
expect_runner "weight-2 job, host 1 has one slot used by another repo: host 2" "$SMALL" HOST_REPOS='["o/other"]'
expect_runner "weight-1 job, same load: host 1" "$BIG" HOST_REPOS='["o/other"]' SLOT_WEIGHT=1
repo_runners o__other < <({ runner x online true self-hosted other big slot-1; runner y online true self-hosted other small slot-1; })
expect_runner "weight-2 job, one slot used on both: the first host queues it" "$BIG" HOST_REPOS='["o/other"]'
{ runner a online false self-hosted app-build big slot-1; runner b online false self-hosted app-build small slot-1; } | runners
rm -f "$FIXTURES"/runners-*.json
expect_runner "weight comes from the idle runner's slot-N label" "$BIG"
repo_runners o__other < <({ runner x online true self-hosted other big slot-2; })
expect_runner "a weight-1 job (slot-1 runner) beside a busy slot-2 runner: the host is full" "$SMALL" HOST_REPOS='["o/other"]'
expect_runner "a slot_weight input overrides the label" "$SMALL" HOST_REPOS='["o/other"]' SLOT_WEIGHT=1
rm -f "$FIXTURES"/runners-*.json
{ runner a online true self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
expect_runner "host_repos naming only the caller works" "$SMALL" HOST_REPOS='["o/r"]'

# An unreadable repository leaves the loads unknown: the first host with an idle runner wins, and nothing fails.
{ runner a online false self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
rm -f "$FIXTURES"/runners-*.json
repo_runners o__good < <(runner x online true self-hosted other big slot-2)
mv "$work/bin/gh" "$work/bin/gh-real"
cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in *repos/o/unreadable/*) exit 1 ;; esac
exec "$(dirname "$0")/gh-real" "$@"
SH
chmod +x "$work/bin/gh"
expect_runner "an unreadable host repository: first host with an idle runner, not the least loaded" "$BIG" HOST_REPOS='["o/good","o/unreadable"]'
{ runner a online true self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
expect_runner "unreadable repository, first host's runner busy: the host that has an idle one" "$SMALL" HOST_REPOS='["o/unreadable"]'
mv "$work/bin/gh-real" "$work/bin/gh"

# The existing policies still hold with hosts, and what they output is still a real label set.
reset
usage 100
{ runner a online true self-hosted app-build big slot-2; runner b online true self-hosted app-build small slot-2; } | runners
expect_runner "pin_own, all full: the least loaded host, here the first" "$BIG" PIN_OWN=true
expect_runner "no token: the first host" "$BIG" GH_TOKEN=
expect_runner "included_minutes 0, all full: the least loaded host, here the first" "$BIG" INCLUDED=0
{ runner a online true self-hosted app-build big slot-2; runner b online true self-hosted app-build small slot-1; runner c online false self-hosted app-build small slot-1; } | runners
expect_runner "pin_own, all full: the less loaded host" "$SMALL" PIN_OWN=true
expect_runner "included_minutes 0, all full: the less loaded host" "$SMALL" INCLUDED=0
{ runner a online true self-hosted app-build big slot-2; runner b online false self-hosted app-build small slot-2; } | runners
expect_runner "pin_own, host 2 free: host 2, never hosted" "$SMALL" PIN_OWN=true
expect_runner "included_minutes 0, host 2 free: host 2" "$SMALL" INCLUDED=0
expect_runner "no token, host 2 free: still the first host" "$BIG" GH_TOKEN= PIN_OWN=true
{ runner a online true self-hosted app-build big slot-2; runner b online true self-hosted app-build small slot-2; } | runners
rm "$FIXTURES/runners.json"
expect_runner "runners unreadable: the first host" "$BIG"
{ runner a online true self-hosted app-build big slot-2; runner b online true self-hosted app-build small slot-2; } | runners
rm "$FIXTURES/usage.json"
expect_runner "all full, usage unreadable: the least loaded, here the first" "$BIG"
expect_runner "all full, usage unreadable, trust_spending_limit: hosted" "$HOSTED_OUT" TRUST_LIMIT=true
expect_runner "own_hosts that is not an array fails" error OWN_HOSTS=big
expect_runner "own_hosts with an empty set fails" error OWN_HOSTS='[[]]'
expect_runner "host_repos that is not an array fails" error HOST_REPOS=o/other
expect "own empty and own_hosts unset fails" error OWN='[]'

expect "own that is not a JSON array fails" error OWN=app-build
expect "hosted that is not a JSON array fails" error HOSTED=ubuntu-latest

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all pick-runner cases pass"
