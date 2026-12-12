#!/usr/bin/env bash
#
# Newer actions/checkout versions keep the credential in a file under RUNNER_TEMP that an includeIf
# entry in the repository's config points at; older ones keep it in http.<url>.extraheader. Both go,
# and the script fails if either is still there, so the step cannot pass with the token in reach.
set -euo pipefail

git config --local --unset-all http.https://github.com/.extraheader || true
while read -r key path; do
  git config --local --unset-all "$key"
  case "$path" in "$RUNNER_TEMP"/*) rm -f -- "$path" ;; esac
done < <(git config --local --get-regexp '^includeif\..*\.path$' || true)

if git config --local --get-regexp '(^http\..*extraheader$|^includeif\.)' >/dev/null; then
  echo "::error::A checkout credential is still in the git config, so branch code would run beside it."
  exit 1
fi
echo "No checkout credential is left in the git config."
