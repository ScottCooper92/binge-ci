#!/usr/bin/env bash
#
# Runs merge-guards.sh's offline subcommands against fixed inputs. `buildable` decides whether the
# review bot may treat a PR as one CI never builds, and with `merge_unbuilt` on, whether it may merge
# one with no build behind it. A path it lets through wrongly merges unbuilt code.
set -euo pipefail

guards="$(cd "$(dirname "$0")/.." && pwd)/.github/actions/merge-guards/merge-guards.sh"
export GH_REPO=fixture/fixture
failures=0
# Binge's paths-ignore, in its regex form.
regex='\.md$|^LICENSE$|^\.gitignore$|^tools/|^\.ai/|^docs/design/'

# Passes when `buildable` prints exactly the expected paths, one per line, for the given input.
expect() {
  local name=$1 input=$2 want=$3 got
  got=$(printf '%s' "$input" | bash "$guards" buildable "$regex")
  if [ "$got" = "$want" ]; then
    echo "ok    $name"
  else
    echo "FAIL  $name: expected [$want], got [$got]"
    failures=1
  fi
}

expect all-unbuilt $'README.md\ndocs/design/a.png\n.ai/agents/guide.md\ntools/x.sh\nLICENSE\n' ''
expect one-buildable $'README.md\napp/src/main/A.kt\n' 'app/src/main/A.kt'
# A rename lists both sides; moving source into docs/ still names the source.
expect rename-out-of-source $'docs/design/A.kt\napp/src/main/A.kt\n' 'app/src/main/A.kt'
# Anchors hold: a path that merely contains an ignored directory name is built.
expect anchored $'app/tools/x.kt\nsrc/docs/design/y.kt\n' $'app/tools/x.kt\nsrc/docs/design/y.kt'
# A workflow's Markdown README is unbuilt by the regex; the merge gate refuses workflow paths itself.
expect workflow-markdown $'.github/workflows/README.md\n' ''
expect blank-lines $'\n\nREADME.md\n\n' ''
# The regex reaches jq as a value: a backslash escape must not break the program.
expect regex-escape $'a.md\nab\n' 'ab'

if bash "$guards" method squash && ! bash "$guards" method fast-forward 2>/dev/null; then
  echo "ok    method"
else
  echo "FAIL  method: squash must pass and fast-forward must fail"
  failures=1
fi

# pin-only: the exemption from `hold`. A stubbed `gh` answers from fixture files, so every condition is tested alone.
# The author has to be the pin bot, the check run has to be a success from github-actions on this very head, and a
# `hold` a person applied is never lifted. Anything that is not all three is `no`.
stub=$(mktemp -d)
trap 'rm -rf "$stub"' EXIT
sha=1111111111111111111111111111111111111111
other=2222222222222222222222222222222222222222

# Prints the answer for the fixture set in the environment.
pin_answer() {
  PATH="$stub:$PATH" bash "$guards" pin-only 7 "$sha" binge-ci-pin-only 'renovate[bot]' 2>&1
}
pin_case() { # name expected
  local got
  got=$(pin_answer)
  if [ "$got" = "$2" ]; then echo "ok    pin-only: $1"; else echo "FAIL  pin-only: $1: expected [$2], got [$got]"; failures=1; fi
}
checks() { # head conclusion app
  printf '{"check_runs":[{"head_sha":"%s","conclusion":"%s","app":{"slug":"%s"}}]}' "$1" "$2" "$3" > "$stub/checks.json"
}
export FIX_CHECKS="$stub/checks.json" FIX_EVENTS="$stub/events.json" FIX_LABELS="$stub/labels.json" FIX_PR="$stub/pr.json"
export FIX_TOKEN_SEEN="$stub/token-seen"
# The stub applies --jq itself, as the real gh does, so the guard's filters run against the fixtures.
cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
jq_filter=""
args=("$@")
for i in "${!args[@]}"; do [ "${args[$i]}" = "--jq" ] && jq_filter="${args[$((i + 1))]}"; done
case "$*" in
  *"/check-runs"*) echo "${GH_TOKEN:-}" > "$FIX_TOKEN_SEEN"; src=$FIX_CHECKS ;;
  *"/issues/7/events"*) src=$FIX_EVENTS ;;
  *"/issues/7"*) [ -z "${FIX_FAIL_LABELS:-}" ] || { echo "HTTP 502" >&2; exit 1; }; src=$FIX_LABELS ;;
  *"/pulls/7"*) src=$FIX_PR ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
if [ -n "$jq_filter" ]; then jq -r "$jq_filter" "$src"; else cat "$src"; fi
STUB
chmod +x "$stub/gh"
echo '{"labels":[{"name":"agent"}]}' > "$stub/labels.json"
echo '[]' > "$stub/events.json"
echo '{"user":{"login":"renovate[bot]","type":"Bot"}}' > "$stub/pr.json"
checks "$sha" success github-actions
pin_case "a bot's PR, a green check on the head, no hold" yes
checks "$sha" neutral github-actions
pin_case "the check is neutral" no
checks "$sha" failure github-actions
pin_case "the check failed" no
checks "$other" success github-actions
pin_case "the green check is for another commit" no
checks "$sha" success some-other-app
pin_case "the check came from another app" no
echo '{"check_runs":[]}' > "$stub/checks.json"
pin_case "no check run at all" no
checks "$sha" success github-actions
echo '{"user":{"login":"a-person","type":"User"}}' > "$stub/pr.json"
pin_case "the PR is a person's" no
echo '{"user":{"login":"other[bot]","type":"Bot"}}' > "$stub/pr.json"
pin_case "the PR is another bot's" no
echo '{"user":{"login":"renovate[bot]","type":"Bot"}}' > "$stub/pr.json"
echo '{"labels":[{"name":"hold"}]}' > "$stub/labels.json"
echo '[{"event":"labeled","label":{"name":"hold"},"actor":{"type":"Bot"}}]' > "$stub/events.json"
pin_case "hold applied by a bot" yes
echo '[{"event":"labeled","label":{"name":"hold"},"actor":{"type":"User"}}]' > "$stub/events.json"
pin_case "hold applied by a person" no
echo '[{"event":"labeled","label":{"name":"hold"},"actor":{"type":"Bot"}},{"event":"labeled","label":{"name":"hold"},"actor":{"type":"User"}}]' > "$stub/events.json"
pin_case "hold applied by a bot, then again by a person" no
echo '[{"event":"labeled","label":{"name":"agent"},"actor":{"type":"User"}},{"event":"labeled","label":{"name":"hold"},"actor":{"type":"Bot"}}]' > "$stub/events.json"
pin_case "a person labelled something else, a bot labelled hold" yes
echo '[]' > "$stub/events.json"
pin_case "hold with no event to say who applied it" no
# The check run is read with the workflow's own token when ACTIONS_TOKEN is passed, not the reviewer app's.
checks "$sha" success github-actions
echo '{"labels":[{"name":"agent"}]}' > "$stub/labels.json"
GH_TOKEN=app-token ACTIONS_TOKEN=workflow-token PATH="$stub:$PATH" bash "$guards" pin-only 7 "$sha" binge-ci-pin-only 'renovate[bot]' > /dev/null
if [ "$(cat "$stub/token-seen")" = "workflow-token" ]; then echo "ok    pin-only: the check run is read with the workflow's token"; else echo "FAIL  pin-only: the check run was read with [$(cat "$stub/token-seen")]"; failures=1; fi
# An unreadable answer is an error, not a yes. The label read is one of them: it must not skip the who-applied check.
echo '[{"event":"labeled","label":{"name":"hold"},"actor":{"type":"User"}}]' > "$stub/events.json"
checks "$sha" success github-actions
echo '{"labels":[{"name":"hold"}]}' > "$stub/labels.json"
got=$(FIX_FAIL_LABELS=1 PATH="$stub:$PATH" bash "$guards" pin-only 7 "$sha" binge-ci-pin-only 'renovate[bot]' 2>/dev/null) && rc=0 || rc=$?
if [ "$rc" != 0 ] && [ "$got" != yes ]; then echo "ok    pin-only: an unreadable label read fails closed"; else echo "FAIL  pin-only: a failed label read answered [$got], exit $rc"; failures=1; fi
echo 'not json' > "$stub/checks.json"
if PATH="$stub:$PATH" bash "$guards" pin-only 7 "$sha" binge-ci-pin-only 'renovate[bot]' > /dev/null 2>&1; then
  echo "FAIL  pin-only: an unreadable check list answered"; failures=1
else
  echo "ok    pin-only: an unreadable check list fails closed"
fi

# The merge step has to call the guard behind an input that is empty by default, and the label must still hold
# everything else: the only way past it is that one call.
wf="$(cd "$(dirname "$0")/.." && pwd)/.github/workflows/bot-review.yml"
if python3 -I - "$wf" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
inp = re.search(r"\n      pin_only_check:\n(.*?)\n      pin_only_author:", t, re.S).group(1)
assert "default: ''" in inp, "pin_only_check must be off by default"
assert t.count('"$GUARDS" pin-only "$PR" "$REVIEWED_SHA" "$PIN_ONLY_CHECK" "$PIN_ONLY_AUTHOR"') == 1
assert t.count('"$GUARDS" pin-only "$pr" "$head" "$PIN_ONLY_CHECK" "$PIN_ONLY_AUTHOR"') == 1, "the release sweep must apply the exemption"
assert t.count('hold "the \\`hold\\` label is set."') == 1
assert 'if [ -n "$PIN_ONLY_CHECK" ]' in t
PY
then echo "ok    bot-review reaches the pin-only guard only behind pin_only_check, and the label still holds otherwise"
else echo "FAIL  bot-review's hold exemption is not wired as expected"; failures=1; fi

exit "$failures"
