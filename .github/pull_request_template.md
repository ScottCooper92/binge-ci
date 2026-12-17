## What and why

<!-- One short paragraph, then `Closes #N` (or `Part of #N`). Say what a change to a public signature means for consumers. -->

## Checked before pushing

<!-- Tick what you ran locally on the final head. If you couldn't run one (it runs out of memory, or needs the network), leave it unticked and say so. Don't tick a box you didn't run. -->
- [ ] actionlint (with shellcheck at warning) over `.github/workflows` and `callers/`
- [ ] `shellcheck --severity=warning .github/actions/*/*.sh tools/*.sh`
- [ ] `tools/check-callers.sh`, `tools/check-action-shell.sh`, `tools/check-action-env.sh`, `tools/check-internal-refs.sh`, `tools/check-token-permissions.sh`
- [ ] `tools/test-internal-refs.sh`, `tools/test-governed-paths.sh`, `tools/test-token-permissions.sh`, `tools/test-check-callers.sh`, `tools/test-merge-guards.sh`, `tools/test-submodule-pins.sh`, `tools/test-fork-review.sh`, `tools/test-download-actionlint.sh`, `tools/test-upstream-watch.sh`, `tools/test-submodule-bump.sh`, `tools/test-body-checklist.sh`, `tools/test-rebuttal-cap.sh`, `tools/test-agent-limits.sh`, `tools/test-claude-code-cache.sh`, `tools/test-rerecord-comment.sh`, `tools/test-shard-screenshots.sh`, `tools/test-changed-files.sh`, `tools/test-pin-only.sh`, `tools/test-record-screenshots.sh`, `tools/test-conflict-png.sh`, `tools/test-conflict-generated.sh`, `tools/test-ci-fix-recording.sh`, `tools/test-android-app-ci.sh`, `tools/test-design-system-rule.sh`, `tools/test-device-smoke-logcat.sh`, `tools/test-save-avd-cache.sh`, `tools/test-check-r8-names.sh`, `tools/test-public-citation-rule.sh`, `tools/test-robolectric-cache.sh`, `tools/test-comment-decisions.sh`, `tools/test-ci-setup-sizing.sh`, `tools/test-new-frames.sh`, `tools/test-pick-runner.sh`, `tools/test-gradle-warm.sh`, `tools/test-drop-checkout-credential.sh`, `tools/test-renovate-preset.sh`, `tools/test-release-tag.sh`, `tools/check-gate-lists.sh`, `tools/test-check-gate-lists.sh`
- [ ] `./gradlew build` in `gradle-plugins/`, if the gates changed
- [ ] The worked callers under `callers/` follow any signature change
- [ ] Left to CI, and why: <!-- e.g. `./gradlew build` needs the network and I have none -->
