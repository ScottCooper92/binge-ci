#!/usr/bin/env bash
#
# Every `with:` key in a caller must be a declared input of the reusable workflow it
# calls, every required secret must reach it, and every secret it passes must be declared
# there - GitHub refuses a call that passes an undeclared secret, at startup. Two trees of callers, checked against two
# different things. The worked ones under callers/ are checked against the WORKING TREE:
# consumers follow `v1`, which moves to this commit at release, so a caller that no longer fits
# is fixed in the same PR. This repository's own self-*.yml pin an immutable vX.Y.Z and run
# against THAT, so each is checked against the workflow at the tag it pins, read with
# `git show`. Checking a self caller against the tree would fail it for a signature it never
# calls, and "fixing" it to match would be the startup_failure below at run time. ci.yml
# fetches the tags for this. The one PR on which the tag cannot resolve is the release bump,
# which pins the tag it is about to create; there the tree stands in, since the tag is cut
# at that very commit. A checkout with NO tags is the other way for the same `git show` to
# fail, and it is not the same answer: it fails loudly rather than standing the tree in,
# because silently doing so is the skew this whole branch exists to catch.
#
# This exists because actionlint cannot see across a REMOTE reusable-workflow
# reference. For a local `./.github/workflows/x.yml` call it validates the inputs;
# for `ScottCooper92/binge-ci/...@v1` it cannot fetch the target, so a caller
# passing a misspelled or removed input is accepted silently here and fails at run
# time in the consuming repo - the one place the failure is expensive.
#
# `secrets: inherit` satisfies the secret check by definition. It is accepted but
# not preferred: naming the three secrets passes exactly those, where `inherit`
# hands the called workflow every secret the caller holds.
#
# It also checks PERMISSIONS, which is the one that cost a debugging session. A reusable
# workflow cannot be granted more than its caller holds, and a caller with no `permissions:`
# block gets the repository default - `contents: read`, with no `actions`. A called workflow
# declaring `actions: read` then dies as `startup_failure`: no log, no annotation, no job, and
# nothing on the PR. Nothing else in the toolchain sees it. actionlint cannot, because the
# reference is remote; the called workflow's own CI cannot, because it is not the caller.
#
# Permissions are compared as `name: level` pairs, not names: `actions: write` in the workflow
# is not met by `actions: read` in the caller, and `contents: write` is not met by the default.
# `write` satisfies `read`. The grant is the calling job's own `permissions:` block when it has one, which REPLACES
# the workflow's rather than adding to it, and the top-level block otherwise (#285). Input TYPES are checked too - a caller passing `'50'` to a
# `type: number` input, or `'false'` to a boolean, is the same startup_failure with no log.
#
# And the EVENT. GitHub restricts `pull_request_target` on a public repository by default, and a caller
# that uses it ends in `startup_failure` with nothing on the PR (#515). The check cannot ask GitHub
# whether a repository is public, so it is told: BINGE_CI_PUBLIC_CALLERS is a space-separated list of
# the callers/<name>/ directories whose repository is public, and the default is the five public
# consumers. This repository is public, so every self-*.yml is held to it. A consumer that becomes
# public is added to the default here, or named in the variable, in the same change.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
public_callers=${BINGE_CI_PUBLIC_CALLERS-binge-seerr binge-design-system binge-companions binge-archive ephyra}
shopt -s nullglob

keys() { # $1=file  $2=start regex  $3=stop regex  $4=key indent  $5=key charclass
  awk -v start="$2" -v stop="$3" -v ind="$4" -v cc="$5" '
    $0 ~ start {f=1; next}
    f && $0 ~ stop {f=0}
    f && $0 ~ "^" ind cc "+:" { line=$0; sub(/:.*/,"",line); gsub(/ /,"",line); print line }
  ' "$1" | sort -u
}

# A `permissions:` block as `name:level` lines. $1=file, $2=indent of the `permissions:` key (0 for
# the workflow, 4 for a job), $3=the job to read (empty for the workflow's own block). A scalar form
# (`write-all`, `read-all`) prints `*:write` or `*:read`, which stands for every name at that level.
perm_block() {
  awk -v want="$3" -v ind="$2" '
    function indent(l) { match(l, /^ */); return RLENGTH }
    ind == 4 && /^  [A-Za-z0-9_-]+:/ { job = $0; sub(/:.*/, "", job); gsub(/ /, "", job) }
    ind == 0 && /^permissions:/ { scalar($0); f = 1; next }
    ind == 4 && job == want && /^    permissions:/ { scalar($0); f = 1; next }
    f && /^ *$/ { next }
    f && /^ *#/ { next }
    f && indent($0) <= ind { f = 0 }
    f && /^ *[a-z-]+: *[a-z]+/ { line = $0; sub(/[[:space:]]+#.*/, "", line); sub(/^ +/, "", line); gsub(/ /, "", line); print line }
    function scalar(l) {
      sub(/[[:space:]]+#.*/, "", l)
      if (l ~ /write-all/) print "*:write"
      else if (l ~ /read-all/) print "*:read"
      else if (l ~ /\{ *[a-z]/) {
        sub(/^[^{]*\{/, "", l); sub(/\}.*/, "", l); gsub(/ /, "", l)
        n = split(l, pairs, ",")
        for (i = 1; i <= n; i++) if (pairs[i] ~ /^[a-z-]+:[a-z]+$/) print pairs[i]
      }
    }
  ' "$1" | sort -u
}

# The job a caller puts its binge-ci `uses:` line in. A caller has one such job; a scheduled report
# or a second job beside it is not the one GitHub checks the grant of.
calling_job() {
  awk '
    /^jobs:/ {j=1; next}
    j && /^  [A-Za-z0-9_-]+:/ { job=$0; sub(/:.*/, "", job); gsub(/ /, "", job) }
    j && /^    uses: *ScottCooper92\/binge-ci\// { print job; exit }
  ' "$1"
}

# Whether a job states its own `permissions:` at all. A job's block REPLACES the workflow's rather
# than adding to it, so one present with nothing in it (`permissions: {}`) grants nothing.
job_has_permissions() { # $1=file $2=job
  awk -v want="$2" '
    /^  [A-Za-z0-9_-]+:/ { job=$0; sub(/:.*/, "", job); gsub(/ /, "", job) }
    job == want && /^    permissions:/ { found=1 }
    END { exit !found }
  ' "$1"
}

# What the caller actually grants the reusable workflow: its calling job's own block when it has one,
# else the workflow's top-level block.
perm_pairs() {
  local job
  job=$(calling_job "$1")
  if [ -n "$job" ] && job_has_permissions "$1" "$job"; then
    perm_block "$1" 4 "$job"
  else
    perm_block "$1" 0 ""
  fi
}

# What the reusable workflow declares: its top-level block, as before.
needed_pairs() { perm_block "$1" 0 ""; }

# Each declared input's `type`, as `name:type` lines.
input_types() {
  awk '
    /^    inputs:/ {f=1; next}
    /^    secrets:/ {f=0}
    f && /^      [a-z_]+:/ { name=$0; sub(/:.*/,"",name); gsub(/ /,"",name) }
    f && /^        type: */ { t=$0; sub(/.*type: */,"",t); gsub(/ /,"",t); if (name != "") print name ":" t }
  ' "$1"
}

# The literal a caller passes for one input, or nothing when it is absent or block-scalar.
with_value() { # $1=caller  $2=input
  awk -v k="$2" '
    /^    with:/ {f=1; next}
    f && /^    [a-z]/ {f=0}
    f && index($0, "      " k ":") == 1 { v=$0; sub("^      " k ": *", "", v); print v; exit }
  ' "$1"
}

fail=0
callers=(callers/*/*.yml .github/workflows/self-*.yml)
if [ ${#callers[@]} -eq 0 ]; then
  echo "FAIL no callers found under callers/*/ - nothing was checked."
  exit 1
fi

pinned=$(mktemp)
views=$(mktemp -d)
trap 'rm -rf "$pinned" "$views"' EXIT

# A caller may hold more than one job that calls a binge-ci workflow: a `runner` job calling
# pick-runner.yml, then the bot job that takes its output. Each is checked on its own against the
# workflow it calls, so one job's inputs are never read as another's. A view is the file's header
# (triggers, top-level permissions) plus that one job, so the checks below read it as they always
# read a whole caller. Prints one view path per calling job, in file order.
split_jobs() { # $1=file
  awk -v dir="$views" -v base="$(basename "$1")" -v tag="$(printf '%s' "$1" | cksum | cut -d' ' -f1)" '
    function flush() {
      if (job != "" && buf ~ /\n    uses: *ScottCooper92\/binge-ci\//) {
        n++; out = dir "/" tag "." n "." job ".yml"
        printf "%s%s", head, buf > out; close(out); print out
      }
      buf = ""
    }
    !injobs { head = head $0 "\n" }
    /^jobs:/ { injobs = 1; next }
    injobs && /^  [A-Za-z0-9_-]+:/ { flush(); job = $0; sub(/:.*/, "", job); gsub(/ /, "", job) }
    injobs { buf = buf "\n" $0 }
    END { flush() }
  ' "$1"
}
# Read once for the self-caller branch below, which has to tell an uncut tag from a tagless
# checkout and has only a failed `git show` to go on.
have_tags=$(git tag -l | sed -n 1p)
for orig in "${callers[@]}"; do
 mapfile -t job_views < <(split_jobs "$orig")
 if [ ${#job_views[@]} -eq 0 ]; then
   echo "FAIL $orig"; echo "     no ScottCooper92/binge-ci/.github/workflows/<x>.yml@<ref> uses: line"; fail=1; continue
 fi
 for caller in "${job_views[@]}"; do
  label=$orig
  [ ${#job_views[@]} -gt 1 ] && label="$orig (job $(basename "$caller" .yml | cut -d. -f3-))"
  # The target comes from the `uses:` line, not the caller's filename: a self caller is
  # named for its role here (self-review.yml), not for the workflow it calls.
  uses=$(grep -oE 'ScottCooper92/binge-ci/\.github/workflows/[a-z-]+\.yml@[^[:space:]]+' "$caller" | sed -n 1p)
  target=".github/workflows/$(basename "${uses%@*}")"
  ref="${uses##*@}"
  if [ -z "$uses" ]; then
    echo "FAIL $label"; echo "     no ScottCooper92/binge-ci/.github/workflows/<x>.yml@<ref> uses: line"; fail=1; continue
  fi
  case "$orig" in
    callers/*)
      reusable="$target"
      against="the working tree"
      if [ ! -f "$reusable" ]; then
        echo "FAIL $label"; echo "     no reusable workflow at $reusable"; fail=1; continue
      fi
      ;;
    *)
      if git show "${ref}:${target}" > "$pinned" 2>/dev/null; then
        reusable="$pinned"
        against="$ref"
      elif [ -z "$have_tags" ]; then
        echo "FAIL $label"
        echo "     no tags in this checkout, so $ref cannot be resolved and this caller cannot"
        echo "     be checked against the workflow it pins. ci.yml uses fetch-tags: true;"
        echo "     locally, git fetch --tags."
        fail=1; continue
      elif [ -f "$target" ]; then
        # The release PR pins the tag it is about to create, and the tag is cut AFTER the
        # merge - so on that PR the ref cannot resolve, and the tree is what the tag will
        # contain. A pin naming a tag that never gets cut is tag-check.yml's to catch, on the
        # tag push, where existence can be required.
        reusable="$target"
        against="the tree ($ref not cut yet)"
      else
        echo "FAIL $label"; echo "     no reusable workflow at $target, at $ref or in the tree"; fail=1; continue
      fi
      ;;
  esac
  inputs=$(keys  "$reusable" '^    inputs:'  '^    secrets:' '      ' '[a-z_]')
  # Secret names in any case: device-smoke's `local_properties` is lowercase, and an uppercase-only
  # read made it invisible on both sides.
  secrets=$(keys "$reusable" '^    secrets:' '^ ? ? ? ?[a-z]' '      ' '[A-Za-z_]')
  # Only `required: true` secrets must be passed; an optional one may be left out.
  required_secrets=$(awk '
    /^    secrets:/ {f=1; next}
    f && /^ ? ? ? ?[a-z]/ {f=0}
    f && /^      [A-Za-z_]+:/ { name=$0; sub(/:.*/,"",name); gsub(/ /,"",name) }
    f && /^        required: *true/ { if (name != "") print name }
  ' "$reusable" | sort -u)
  # The `with:` block ends at the next key at its own depth or shallower, not only at
  # `secrets:`, so a second job in the caller (a scheduled report, say) is not read as inputs.
  used=$(keys    "$caller"   '^    with:'    '^ ? ? ? ?[a-z]' '      ' '[a-z_]')
  # Inputs with `required: true` and no default. Omitting one is a run-time failure in
  # the consuming repo, which is the same class of silence the undeclared-input check
  # exists for, arrived at from the other side.
  required=$(awk '
    /^    inputs:/ {f=1; next}
    /^    secrets:/ {f=0}
    f && /^      [a-z_]+:/ { name=$0; sub(/:.*/,"",name); gsub(/ /,"",name); req=0 }
    f && /^        required: *true/ { if (name != "") print name }
  ' "$reusable" | sort -u)
  # Whether this caller's repository is public, and the trigger is read from the non-comment lines only.
  is_public=false
  case "$orig" in
    .github/workflows/self-*) is_public=true ;;
    callers/*/*) case " $public_callers " in *" $(basename "$(dirname "$orig")") "*) is_public=true ;; esac ;;
  esac
  bad_event=""
  if [ "$is_public" = true ] && grep -qE '^[^#]*\bpull_request_target\b' "$caller"; then
    bad_event="pull_request_target in a public repository's caller; use pull_request"
  fi
  inherit=false
  if grep -qE '^    secrets: *inherit *$' "$caller"; then
    inherit=true
    passed="$secrets"
  else
    passed=$(keys "$caller" '^    secrets:' '^ ? ? ? ?[a-z]' '      ' '[A-Za-z_]')
  fi

  # Permissions the called workflow declares, against what the caller grants itself. A
  # caller with no block holds the repository default, which is `contents: read` and nothing
  # else, so that is the one pair a caller with no block need not state.
  needs_perms=$(needed_pairs "$reusable")
  has_perms=$(perm_pairs "$caller")
  # The `contents: read` default is the repository's, which a caller gets only with NO block at all: a
  # block on the job or at the top level makes every permission it leaves out `none`, `contents` included.
  has_block=false
  caller_job=$(calling_job "$caller")
  if grep -q '^permissions:' "$caller" || { [ -n "$caller_job" ] && job_has_permissions "$caller" "$caller_job"; }; then
    has_block=true
  fi
  missing_perms=""
  while IFS=: read -r name level; do
    [ -n "$name" ] || continue
    got=$(printf '%s\n' "$has_perms" | awk -F: -v n="$name" '$1 == n { print $2 }')
    [ -z "$got" ] && got=$(printf '%s\n' "$has_perms" | awk -F: '$1 == "*" { print $2 }')
    [ -z "$got" ] && [ "$name" = contents ] && [ "$has_block" = false ] && got="read"
    case "$got" in
      "$level"|write) ;;
      *) missing_perms+="$name: $level " ;;
    esac
  done <<<"$needs_perms"

  # A quoted scalar reaching a `number` or `boolean` input is a string to GitHub, and it
  # refuses the call at startup with no log. `${{ }}` and bare literals pass.
  bad_types=""
  while IFS=: read -r name type; do
    [ -n "$name" ] || continue
    case "$type" in number|boolean) ;; *) continue ;; esac
    value=$(with_value "$caller" "$name")
    case "$value" in
      \'*|\"*) bad_types+="$name ($type, passed quoted) " ;;
    esac
  done <<<"$(input_types "$reusable")"

  bad=$(comm -23 <(printf '%s\n' "$used")     <(printf '%s\n' "$inputs")   | grep -v '^$')
  unset_req=$(comm -23 <(printf '%s\n' "$required") <(printf '%s\n' "$used")     | grep -v '^$')
  missing=$(comm -23 <(printf '%s\n' "$required_secrets")  <(printf '%s\n' "$passed")   | grep -v '^$')
  undeclared_secrets=""
  if [ "$inherit" = false ]; then
    undeclared_secrets=$(comm -13 <(printf '%s\n' "$secrets") <(printf '%s\n' "$passed") | grep -v '^$')
  fi
  if [ -n "$bad" ] || [ -n "$missing" ] || [ -n "$undeclared_secrets" ] || [ -n "$unset_req" ] || [ -n "$missing_perms" ] || [ -n "$bad_types" ] || [ -n "$bad_event" ]; then
    fail=1; echo "FAIL $label"
    [ -n "$bad" ]           && echo "     undeclared inputs:   $(echo "$bad")"
    [ -n "$unset_req" ]     && echo "     required not passed: $(echo "$unset_req")"
    [ -n "$missing" ]       && echo "     secrets not passed:  $(echo "$missing")"
    [ -n "$undeclared_secrets" ] && echo "     undeclared secrets:  $(echo "$undeclared_secrets")"
    [ -n "$missing_perms" ] && echo "     permissions the caller must declare: ${missing_perms% }"
    [ -n "$bad_types" ]     && echo "     inputs of the wrong type: ${bad_types% }"
    [ -n "$bad_event" ]     && echo "     trigger: $bad_event"
  else
    echo "ok   $label  ($(printf '%s\n' "$used" | grep -c .) inputs, $(printf '%s\n' "$passed" | grep -c .) secrets, against $against)"
  fi
 done
done
exit $fail
