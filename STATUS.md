# STATUS

Updated 2026-12-30.

## Last session handoff

- **What this is:** Mutineer 1.15.0 is released, and 2.0 is the next large piece of work.
- **What we finished:** The gem is on RubyGems, the GitHub Release exists, and the `v1` tag points at 1.15.0.
- **What you do next:** Review #804, a fix from an outside contributor for a wrong 2.0 warning.

## The 1.15.0 release
- It has 10 work pull requests: #787, #792, #793, #794, #795, #798, #799, #800, #801 and #802. The release pull request is #803.
- The yes for this release covers 1.15.0 only, and this file is not an approval. The steps are in "Releasing" in `AGENTS.md`.

## After 1.15.0
- Review #804 (from hphugosm, closes #788). CI is green on its head commit, and its four review threads are resolved. It has no labels, and only the contributor can push to its branch.
- These backlog issues need a decision from a maintainer: #355, #597, #692, #762 and #764.

## Mutineer 2.0
- 2.0 is on `integration/v2.0` and is not released. The checklist is #284.
- The 2.0 run has started. #792 is in 1.15.0, and #797 brought 1.12.0 into `integration/v2.0`.
- Next 2.0 step: merge 1.13.0 into `integration/v2.0` (group 20-V2 of the run). Then merge 1.14.0 and later (group 20-V3).
- To continue the run, start a new session with `/ba-orchestration-run mutineer/2026-12-06-v2.0-release-blockers`. Its worklist does not yet show that #792 and #797 are merged.

## Open for Claude
- (nothing open)

## Open for Codex
- (nothing open)

## Open for Grok
- (nothing open)
