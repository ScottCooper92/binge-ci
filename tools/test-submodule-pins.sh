#!/usr/bin/env bash
#
# Runs submodule-pins.yml's check step against scratch repositories, one per case it has to tell
# apart. The step is inline in a reusable workflow, so a change to it would otherwise surface only in
# a consumer's live run, on a real PR.
#
# The upstream submodule has main A-B-C, a branch D off C and a branch E off B. The base commit pins
# B; each case's PR commit pins another one. `gh` is stubbed to report the PR's labels.
set -euo pipefail

workflow="$(cd "$(dirname "$0")/.." && pwd)/.github/workflows/submodule-pins.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

# The step's script: everything under its `run: |`, the last block in the file.
awk '/^        run: \|/ { buf = ""; f = 1; next } f { sub(/^          /, ""); buf = buf $0 "\n" } END { printf "%s", buf }' "$workflow" > "$work/step.sh"

# Scratch repositories reached over file://. The step fetches pins by SHA, which a GitHub remote
# allows and a local one does not unless told to.
export GIT_CONFIG_COUNT=3
export GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always
export GIT_CONFIG_KEY_1=uploadpack.allowAnySHA1InWant GIT_CONFIG_VALUE_1=true
export GIT_CONFIG_KEY_2=init.defaultBranch GIT_CONFIG_VALUE_2=main
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

git init -q "$work/sub"
(
  cd "$work/sub"
  for c in A B C; do git commit -q --allow-empty -m "$c" && git tag "$c"; done
  git checkout -q -b d C && git commit -q --allow-empty -m D && git tag D
  git checkout -q -b e B && git commit -q --allow-empty -m E && git tag E
  git checkout -q main
)

git init -q "$work/super"
(
  cd "$work/super"
  git submodule --quiet add "$work/sub" sub
  git -C sub checkout -q B && git add -A && git commit -q -m base && git tag base
  for pin in A B C D E; do
    git -C sub checkout -q "$pin" && git add sub && git commit -q --allow-empty -m "pin $pin"
    git tag "pin-$pin" && git reset -q --hard base && git submodule --quiet update
  done
)

# A base commit pinning an object the upstream never had, as when the base pin was force-pushed away.
(
  cd "$work/super"
  git reset -q --hard base && git submodule --quiet update
  git update-index --cacheinfo 160000,"$(printf '%040d' 1)",sub
  git commit -q -m "base pinning a missing object" && git tag base-missing
  git reset -q --hard base && git submodule --quiet update
)

mkdir "$work/bin"
printf '#!/bin/sh\necho "{\\"labels\\":[$LABELS]}"\n' > "$work/bin/gh"
chmod +x "$work/bin/gh"

# A remote that is unreachable, as when the runner's DNS drops: the submodule's URL names a path
# that does not exist. A `sleep` stub stands in for the backoff, and on its first call creates the
# path from a copy of the upstream, so a case can have the remote come back between tries. No network.
cat > "$work/bin/sleep" <<SLEEP
#!/bin/sh
if [ -n "\${REMOTE_RETURNS:-}" ] && [ ! -e "$work/flaky" ]; then
  cp -R "$work/sub" "$work/flaky"
fi
SLEEP
chmod +x "$work/bin/sleep"
export FETCH_DELAYS="1 1 1"

# $1 the case, $2 the commit to check out as the PR, $3 its labels as JSON objects, $4 pass|fail,
# $5 the base commit (default `base`), $6 text the output must contain (default none),
# $7 text it must not (default none).
check() {
  local case=$1 dir="$work/checkout-$1" out rc base=${5:-base} want=${6:-} nowant=${7:-}
  rm -rf "$work/flaky"
  git clone -q "$work/super" "$dir"
  git -C "$dir" checkout -q "$2"
  git -C "$dir" submodule --quiet update --init
  if [ -n "${UNREACHABLE:-}" ]; then git -C "$dir/sub" config remote.origin.url "$work/flaky"; fi
  set +e
  out=$(cd "$dir" && PATH="$work/bin:$PATH" LABELS=$3 PR_NUMBER=1 HOLD_LABEL=hold \
    BASE_SHA=$(git rev-parse "$base") bash "$work/step.sh" 2>&1)
  rc=$?
  set -e
  if { { [ "$4" = pass ] && [ "$rc" -eq 0 ]; } || { [ "$4" = fail ] && [ "$rc" -ne 0 ]; }; } &&
    { [ -z "$want" ] || grep -qF -- "$want" <<<"$out"; } &&
    { [ -z "$nowant" ] || ! grep -qF -- "$nowant" <<<"$out"; }; then
    echo "ok    $case"
  else
    echo "FAIL  $case: expected $4${want:+ with \"$want\"}, exit $rc"
    sed 's/^/      /' <<<"$out"
    failures=1
  fi
}

held='{"name":"hold"}'
check unchanged base '' pass
check same-pin pin-B '' pass
check forward-merged pin-C '' pass
check rolled-back pin-A '' fail
check rolled-back-held pin-A "$held" pass
check forward-unmerged pin-D '' fail
check forward-unmerged-held pin-D "$held" pass
check unmerged-off-the-base pin-E '' fail
check unmerged-off-the-base-held pin-E "$held" pass
check rolled-back-says-so pin-A '' fail base "does NOT descend"
check base-pin-missing pin-C '' fail base-missing "could not compare"
check base-pin-missing-is-not-a-rollback pin-C '' fail base-missing "not known to be a rollback"
check base-pin-missing-held pin-C "$held" pass base-missing

# A failed fetch is not a verdict on the pin. The remote is down for the first try and back for the next.
export UNREACHABLE=1
REMOTE_RETURNS=1 check fetch-fails-then-succeeds pin-C '' pass base "is merged into" "could not fetch"
REMOTE_RETURNS=1 check fetch-fails-then-succeeds-unmerged pin-D '' fail base "NOT an ancestor"
# Every try fails: the infrastructure message, never "unmerged", and hold does not excuse it.
check fetch-keeps-failing pin-B '' fail base "could not fetch sub to check its pin" "NOT an ancestor"
check fetch-keeps-failing-says-infrastructure pin-B '' fail base "Infrastructure failure" "Unmerged submodule"
check fetch-keeps-failing-held pin-B "$held" fail base "could not fetch sub to check its pin" "Unmerged submodule"
check fetch-keeps-failing-unmerged-pin pin-D '' fail base "could not fetch sub to check its pin" "NOT an ancestor"
unset UNREACHABLE

exit "$failures"
