#!/usr/bin/env bash
#
# Holds the AVD cache to saving only when it helps. restore-avd-cache restores the newest entry and records
# its key and the AVD's fingerprint; save-avd-cache reads the emulator and system image revisions the run ended
# with, compares, and saves only for a miss, an entry with other revisions or an AVD created again. This runs the
# two actions' shell steps against a scratch SDK and AVD tree and a stubbed `gh`, so no device is needed.
#
# What it holds: a hit on a current entry neither saves nor deletes; a miss saves; a hit on an older emulator or
# system image saves, and so does a restored `-v1` entry; an AVD that was created again saves; a run whose SDK
# shows no revisions saves nothing; the save and the cleanup run only when the decision says so, the cleanup after
# the save and only on entries of this device, and no step deletes before the save.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
restore_action="$root/.github/actions/restore-avd-cache/action.yml"
save_action="$root/.github/actions/save-avd-cache/action.yml"
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
failures=0
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
pass() { echo "ok    $1"; }
check() { # description expected got
  if [ "$3" = "$2" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

python3 -I - "$restore_action" "$save_action" "$work" <<'PY'
import sys, yaml
restore, save, work = sys.argv[1:4]
r = yaml.safe_load(open(restore))["runs"]["steps"]
s = yaml.safe_load(open(save))["runs"]["steps"]
state = [x for x in r if "avd-cache-state" in x.get("run", "")]
decide = [x for x in s if x.get("id") == "decide"]
cleanup = [x for x in s if "gh cache" in x.get("run", "")]
saves = [x for x in s if str(x.get("uses", "")).startswith("actions/cache/save@")]
for what, hits in (("state", state), ("decide", decide), ("cleanup", cleanup), ("save", saves)):
    if len(hits) != 1:
        sys.exit(f"the {what} step is not in the actions exactly once")
open(f"{work}/state.sh", "w").write(state[0]["run"])
open(f"{work}/decide.sh", "w").write(decide[0]["run"])
open(f"{work}/cleanup.sh", "w").write(cleanup[0]["run"])
order = [s.index(x) for x in (decide[0], saves[0], cleanup[0])]
before = [x for x in s[: order[1]] if "gh cache delete" in x.get("run", "")]
open(f"{work}/shape", "w").write("\n".join([
    "ordered" if order == sorted(order) else "out of order",
    saves[0]["if"], cleanup[0]["if"], str(len(before)), saves[0]["with"]["key"],
]) + "\n")
PY
mapfile -t shape < "$work/shape"
want_if="\${{ steps.decide.outputs.save == 'true' }}"
check "the decision comes before the save and the save before the cleanup" ordered "${shape[0]}"
check "the save runs only when the decision says so" "$want_if" "${shape[1]}"
check "the cleanup runs only when the decision says so" "$want_if" "${shape[2]}"
check "nothing deletes before the save" 0 "${shape[3]}"
check "the save writes the decided key" '${{ steps.decide.outputs.key }}' "${shape[4]}"

if grep -q 'restore-keys' "$restore_action"; then pass "the restore looks up by prefix"; else fail "the restore has no restore-keys"; fi
if grep -qF -- '-v2-emu' "$restore_action"; then pass "the restore prefix is the one the save writes"; else fail "the restore prefix is not -v2-emu"; fi

base=gmd-avd-owner/repo-Linux-smokeApi34-34-aosp-atd-main
sdk="$work/sdk"
export HOME="$work/home"
export RUNNER_TEMP="$work/temp"
mkdir -p "$HOME" "$RUNNER_TEMP"

make_sdk() { # $1 emulator revision, $2 image revision
  rm -rf "$sdk"
  mkdir -p "$sdk/emulator" "$sdk/system-images/android-34/aosp_atd/x86_64"
  printf 'Pkg.Desc=Android Emulator\nPkg.Revision=%s\n' "$1" > "$sdk/emulator/source.properties"
  printf 'Pkg.Desc=System image\nPkg.Revision=%s\n' "$2" > "$sdk/system-images/android-34/aosp_atd/x86_64/source.properties"
}
make_avd() { # $1 mtime of the AVD's config.ini
  rm -rf "$HOME/.android"
  mkdir -p "$HOME/.android/avd/gradle-managed/smokeApi34.avd"
  : > "$HOME/.android/avd/gradle-managed/smokeApi34.avd/config.ini"
  touch -d "@$1" "$HOME/.android/avd/gradle-managed/smokeApi34.avd/config.ini"
}
restore() { # $1 matched key from the restore, empty for a miss
  rm -rf "$RUNNER_TEMP/avd-cache-state"
  DEVICE=smokeApi34 MATCHED_KEY=$1 bash "$work/state.sh"
}
decide() { # prints "save|key"
  : > "$work/out"
  ROOT=$sdk BASE=$base DEVICE=smokeApi34 API_LEVEL=34 GITHUB_RUN_ID=99 GITHUB_RUN_ATTEMPT=1 GITHUB_OUTPUT="$work/out" bash "$work/decide.sh" > "$work/decide.log"
  printf '%s|%s' "$(sed -n 's/^save=//p' "$work/out")" "$(sed -n 's/^key=//p' "$work/out")"
}
cur="$base-v2-emu35.2.10-img4"
new="$cur-r99-1"
old="$cur-r5-1"

make_sdk 35.2.10 4; make_avd 1000; restore "$old"
check "a hit on a current entry does not save" "false|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore ""
check "a miss saves" "true|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$base-v2-emu34.6.2-img4"
check "a hit with an older emulator saves" "true|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$base-v2-emu35.2.10-img3"
check "a hit with an older system image saves" "true|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$base-v1"
check "a restored entry from before the revisions joined the key saves" "true|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$old"; make_avd 2000
check "a restored AVD that was created again saves under a key the restore did not hold" "true|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$old"; make_avd 1000
check "an AVD with the same config.ini mtime is the same AVD" "false|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$old"; make_sdk 36.1.2 4
check "the emulator moving on during the run saves under the new key" "true|$base-v2-emu36.1.2-img4-r99-1" "$(decide)"

make_sdk 35.2.10 4; rm -rf "$HOME/.android"; restore ""; make_avd 1000
check "a first run with no AVD at restore saves" "true|$new" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; restore "$old"; rm -rf "$sdk"; mkdir -p "$sdk"
check "a run whose SDK shows no revision saves nothing" "false|" "$(decide)"

make_sdk 35.2.10 4; make_avd 1000; rm -rf "$RUNNER_TEMP/avd-cache-state"
check "a run with no restore state counts as a miss" "true|$new" "$(decide)"

# The cleanup: a stubbed gh lists keys and records deletes.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "cache list") cat "$STUB_KEYS" ;;
  "cache delete")
    echo "$3" >> "$STUB_DELETED"
    [ "$3" = "$STUB_FAIL" ] && exit 1
    exit 0 ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$work/bin/gh"
run_cleanup() { # $1 key to keep, $2 key whose delete fails; the listed keys come on stdin
  cat > "$work/keys"
  : > "$work/deleted"
  PATH="$work/bin:$PATH" STUB_KEYS="$work/keys" STUB_DELETED="$work/deleted" STUB_FAIL="${2:-}" \
    GH_TOKEN=x GH_REPO=owner/repo BASE=$base KEEP=$1 bash "$work/cleanup.sh" > "$work/cleanup.log" 2>&1
  paste -sd' ' "$work/deleted"
}
got=$(run_cleanup "$cur" <<LIST
$cur
$base-v2-emu34.6.2-img4
$base-v1
${base}x-v2-emu1-img1
gmd-avd-owner/repo-Linux-smokeApi34-34-aosp-atd-develop-v2-emu1-img1
LIST
)
check "the cleanup removes the older and the -v1 entries and keeps the new one and other devices'" "$base-v2-emu34.6.2-img4 $base-v1" "$got"
got=$(run_cleanup "$new" <<LIST
$old
$new
LIST
)
check "the cleanup removes the old entry of the same revisions once the new one is saved" "$old" "$got"
got=$(run_cleanup "$cur" "$base-v1" <<LIST
$base-v1
$cur
$base-v2-emu34.6.2-img4
LIST
)
check "a failed delete does not stop the rest" "$base-v1 $base-v2-emu34.6.2-img4" "$got"
if grep -q '^::warning::' "$work/cleanup.log"; then pass "a failed delete is reported"; else fail "a failed delete is not reported"; fi
got=$(run_cleanup "$cur" < /dev/null)
check "no entries means no delete" "" "$got"

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
