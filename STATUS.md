# STATUS

Updated 2026-12-30.

## Last session handoff

- **What this is:** Mutineer 1.15.0 is released, and 2.0 is the next large piece of work.
- **What we finished:** The gem is on RubyGems, the GitHub Release exists, and the `v1` tag points at 1.15.0.
- **What you do next:** Review #804, a fix from an outside contributor for a wrong 2.0 warning.

## After 1.15.0
- Review #804 (from hphugosm). It closes #788: an empty `--since` run warns about a 2.0 error that 2.0 does not give. CI is green on its head commit, and its four review threads are resolved. It has no labels, and only the contributor can push to its branch.
- Five backlog issues need a decision from a maintainer:
  - #355: which checks must pass before a merge into `main`.
  - #597: a method edit that adds or removes a line makes the next run capture every test again.
  - #692: `--since` misses a weak new test when the code it tests did not change.
  - #762: `--boot` with redefine can fail the clean check, because sources load before the test sets its options.
  - #764: an Action input for a run that only captures coverage.

## Mutineer 2.0
- 2.0 is on `integration/v2.0` and is not released. The checklist is #284.
- The 2.0 run has started. #792 is in 1.15.0, and #797 brought 1.12.0 into `integration/v2.0`.
- First 2.0 step: do the two checks that #797 did not get before its merge, or record that they are waived. They are the review of its last commits (`65453809..25e2f8cd`, which change `lib/`) and the verifier. The run folder has no report of either one.
- Then: merge 1.13.0 into `integration/v2.0` (group 20-V2 of the run), and after that 1.14.0 and later (group 20-V3).
- To continue the run, start a new session with `/ba-orchestration-run mutineer/2026-12-06-v2.0-release-blockers`. Its worklist does not yet show that #792 and #797 are merged.

## Open for Claude
- (nothing open)

## Open for Codex
- (nothing open)

## Open for Grok
- (nothing open)
