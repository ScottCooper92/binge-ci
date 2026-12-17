# CLAUDE.md

Conventions for this repository. The agent workflows read this file from `main` and treat
it as the source of truth; so should you.

## What this repository is

The shared CI for Binge and its companions: fourteen reusable workflows, the composite actions
they and the consumers need, the checks actionlint cannot do, and worked callers for the public
consumers. Five of the workflows are the bots, a review bot and four author bots. Three more are
shared steps a consumer would otherwise copy: the submodule-pin check, the consumer check and
the emulator lane. Then the weekly storage sweep, `fork-review.yml`, an advisory,
read-only review of a fork PR, and `upstream-watch.yml`, which opens an issue when a server the apps use ships a release, and `submodule-bump.yml`, which opens a PR moving a submodule pin to its branch head, `android-app-ci.yml`, the CI an Android app calls through a thin caller, `record-screenshots.yml`, which a maintainer runs to record frames on a CI runner, and `pick-runner.yml`, which chooses per run between a repository's own runners and the account's hosted minutes. Read `README.md` for the shape of it and
`MIGRATION.md` for how the consumers got here.

Most of it is shell and YAML, and it runs inside every repository that calls it. The one thing that builds is
`gradle-plugins/`: the shared Gradle gates, an included build the consumers apply by path.

## The one rule everything else serves

**A change here is a change in every consuming repository, and none of them will notice
until their next release.**

A reusable workflow's inputs, outputs, secrets and required permissions are its public
signature. A caller that no longer fits dies as `startup_failure` before a single step runs,
with nothing on the PR. So a PR that changes one says so in its body, keeps the worked
callers under `callers/` in step in the same commit, and names the consumer PRs that have to
follow. `tools/check-callers.sh` catches the mechanical part for the public consumers;
Binge's callers live in its own `.github/workflows/` and it cannot see them. The
`self-*.yml` callers are the exception: they pin a release tag and are checked against the
workflow at that tag, so they change in the release bump and never with the workflow.

The consumers follow `v1`, a moving alias: each pins the commit it names, with a `# v1`
comment, and moves when Renovate's digest update for it merges. This repository's own actions
and callers pin the immutable `vX.Y.Z` the release was cut at. Releasing is bumping those
pins in a PR from a `release/vX.Y.Z` branch and merging it - the one human step. `release-tag.yml` then
tags `vX.Y.Z` at the merge commit and moves `v1`, in that order, and refuses anything that is not
exactly that bump. `tools/check-internal-refs.sh` and `tag-check.yml` hold the order.

## Shell and YAML

- Every `run:` block and every script is bash with `set -euo pipefail`, or says why not: a
  step that must report on the PR whatever happens runs with `-e` off and guards each
  command itself.
- shellcheck at `--severity=warning` and actionlint both gate. No `# shellcheck disable=`,
  no lowered severity.
- A comment explains a *why* the code cannot: a permission a caller has to hold, a race in
  the Actions event model, a `set -e` interaction. Not what the next line does.
- Every outcome reports on the PR. A bot that fails silently restores exactly the condition
  it exists to remove, so every job has an `always()` reporter, and every comment it posts
  is deduped on a marker keyed to the PR head.
- Third-party actions are pinned to a full commit SHA with the version in a trailing
  comment. Self-references use the release tag and never `./` inside a reusable workflow or
  composite action - there a local path resolves against the caller's workspace. `ci.yml` runs
  only here, so it uses the actionlint action by `./`: a release PR pins a tag that does not
  exist until it merges.
- Workflow and caller files end in `.yml`. Every glob here says so.
- A path that governs an agent (`CLAUDE.md`, `.claude`, `.ai/` and the rest of the
  governed-paths list) is read from the base branch, never from the PR head. Keep it that
  way when adding a document the bots read.

## Gates

CI runs actionlint (with shellcheck) over the workflows and callers, shellcheck over the
scripts, `tools/check-callers.sh`, `tools/check-action-shell.sh`, `tools/check-action-env.sh`
and `tools/check-internal-refs.sh`, with `tools/test-internal-refs.sh` testing the last against
fixtures, `tools/check-token-permissions.sh`, which holds each app-token mint to its app's grant and the author bots' write token to the calling repository
(tested by `tools/test-token-permissions.sh`, which also runs the submodule fetch step against a stubbed `git`), `tools/test-check-callers.sh`, which runs the caller check against fixture callers for each shape of `permissions:` grant, `tools/test-merge-guards.sh`, which runs the
merge guards' offline checks against fixed inputs, `tools/test-governed-paths.sh`, which runs the governed-paths script against scratch
repositories, `tools/test-submodule-pins.sh`, which runs the submodule-pin check's step the same way,
`tools/test-fork-review.sh`, which holds `fork-review.yml` to the properties its safety rests on and runs its
shared `collect_pr` function against a stubbed `gh`, and `tools/test-download-actionlint.sh`, which runs the actionlint
action's download-and-verify script against a stubbed `gh`, `tools/test-upstream-watch.sh`, which runs the upstream-watch
script against a stubbed `gh`, `tools/test-submodule-bump.sh`, which runs the submodule-bump script against scratch repositories and a stubbed `gh`, `tools/test-body-checklist.sh`, which holds the author bot's PR-body edit to a checklist box and one line, `tools/test-rebuttal-cap.sh`, which holds the review bot's cap on reconsidering an unchanged head, `tools/test-agent-limits.sh`, which holds the steps that bound each agent job's network calls and print its last tool calls, `tools/test-claude-code-cache.sh`, which holds the step that lets a self-hosted runner reuse one Claude Code install and runs it against a stubbed installer, `tools/test-rerecord-comment.sh`, which builds the screenshot re-record comment from scratch repositories and holds the prompt's gate and the review rules for it, `tools/test-shard-screenshots.sh`, which holds the screenshot sharding action to putting every class in exactly one shard and to failing closed, `tools/test-changed-files.sh`, which holds the changed-files action to skipping a job only for a path in a closed set and to running everything when it cannot read the diff, `tools/test-android-app-ci.sh`, which holds the Android app workflow to running every job on its runner input and skipping a job `changes` did not clear, `tools/test-record-screenshots.sh`, which holds the screenshot recording workflow to starting only for a person with write access, never on the default branch, and committing nothing but PNG files without forcing the push, `tools/test-conflict-png.sh`, which holds the conflict bot's screenshot-only path to taking the default branch's frames, pushing, dispatching a recording for exactly their classes and saying so once, and to leaving any other conflict to the agent, `tools/test-conflict-generated.sh`, which holds the conflict bot's generated-file path to taking the default branch's copy only when every conflicted path is one the caller named, pushing, saying so once and leaving the regeneration to the CI-fix bot, and to leaving any other conflict to the agent, `tools/test-ci-fix-recording.sh`, which holds the CI-fix bot to standing down while a `record-screenshots` run is in progress on the branch, `tools/test-pin-only.sh`, which holds the pin-only action to answering `true` only for a pin to one tagged release and nothing else, `tools/test-renovate-preset.sh`, which holds the Renovate preset to offering only `v1.0.N` tags in one `agent` pull request, `tools/test-release-tag.sh`, which holds the release workflow to tagging only an exact self-reference bump, in order, and refusing everything else, `tools/test-pick-runner.sh`, which holds the runner router to staying on the caller's own runners unless none that carries every label is idle and the month's Actions minutes are under the line, and to staying on them whenever it cannot read either, unless the caller trusts its spending limit and only the usage is unreadable, `tools/test-new-frames.sh`, which holds the review bot's look at the screenshot frames a PR adds to listing added files only, capping them with a sample spread across the test classes, and leaving a frame the PR only changes to the re-record rules, `tools/test-ci-setup-sizing.sh`, which holds the CI setup action's sizing ladder, a small self-hosted runner getting the small heap and one worker and every other size keeping its rung, `tools/test-comment-decisions.sh`, which holds the comment bot to reading a maintainer's later reply as a decision and to never narrowing public visibility on a taste comment, `tools/test-robolectric-cache.sh`, which holds the Robolectric cache action to caching only on a hosted runner for a build that declares a version, restoring through a primary key no save writes, saving after the tests under a key that names the jars present, and fetching named jars with a retry, `tools/test-public-citation-rule.sh`, which holds the rule that keeps a private submodule's numbers and paths out of a public repository's text to being in every agent prompt that writes it, for any public caller, and to counting an unreadable visibility as public, `tools/test-device-smoke-logcat.sh`, which holds the device-smoke logcat capture to starting before the device, appending across adb restarts, stopping at a size cap and with the lane, and adding nothing when it is off, `tools/test-save-avd-cache.sh`, which holds the AVD cache to saving only for a miss, other emulator or system image revisions or an AVD created again, and to deleting superseded entries only after the save, `tools/test-check-r8-names.sh`, which holds the R8 name check to failing for a renamed or missing class, a look-alike name and an empty list, and the release job to running it only with a list of classes, after the release build, `tools/test-design-system-rule.sh`, which holds the review rule for reusing the design system behind its input and reading the index from the default branch, `tools/test-gradle-warm.sh`, which holds the Gradle wrapper warm-up in the author bots to retrying a failed download, failing the job when it cannot and running before the agent, `tools/test-drop-checkout-credential.sh`, which holds the step that drops the checkout's credential to leaving none in the git config, failing when one is left and running before the agent in every author agent job whatever the toolchain, and `tools/check-gate-lists.sh`, which fails when a list of these
gates here does not name one `ci.yml` runs (tested by `tools/test-check-gate-lists.sh`). It also runs `./gradlew build` in `gradle-plugins/`, which
compiles the gates and runs their unit and TestKit tests. There is no coverage floor, so do
not look for one and do not report a finding as though one had caught it.

A change to a gate's plugin id, extension or task names is a change in every consumer that
applies it, the same as a workflow's signature. `tag-check.yml` runs on pushes to `main` and on tags, not on PRs.

**Never silence a gate instead of fixing it.** Do not weaken a step in `ci.yml` or a check
in `tools/`, and do not touch a `uses:` pin to make `check-internal-refs.sh` pass - that is
a release, not a repair.

## Follow-ups

Anything worth doing that does not belong in the diff in front of you becomes a GitHub
issue, not a TODO comment and not a line in a PR description. The test is scope, not
severity. Dedupe against the open backlog before filing, and label it using the labels the
repository already has.

## Commits and pull requests

**Open every PR from `.github/pull_request_template.md`** (`gh pr create --body-file` it, then fill it in, or paste its checklist into your body). Tick only the checks you ran locally on the final head, and say what you left to CI and why. The review bot reads the ticks against this PR's earlier CI runs, so a ticked check that failed one of them is a finding.

- Conventional-commit subjects (`feat:`, `fix:`, `docs:`, `chore:`), imperative mood.
- One reviewable idea per PR. A release bump is a PR of its own.
- A PR that changes a workflow's signature, a caller, or what a bot posts says what it means
  for the consumers.
- Documentation here is plain, direct English - short sentences, one idea each.

## Agent workflows

The five bots run on this repository's own PRs too, through the `self-*.yml` callers in
`.github/workflows/`, and the weekly storage sweep has its own, `self-actions-storage-sweep.yml`.
All of them are pinned to the same release tag as the actions. A PR here is reviewed
by the reviewer the consumers run, never by the one it is changing. The bots act only on PRs
carrying the `agent` label, and `auto_merge` is off: everything here governs the agents, so
a merge is a human's decision.

**That label is maintainers-only.** Applying it grants an agent code execution with this
repository's secrets in scope. Do not apply it to a PR you have not read, and never to one
from a fork - the workflows refuse fork PRs, and on a public repository that guard is the
load-bearing control rather than a formality.
