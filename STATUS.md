# STATUS

Updated 2026-12-23.

## Last session handoff

- **What this is:** All the work for Mutineer 1.13.0 is merged into `main`, and the release is in progress.
- **What we finished:** The last two fixes are merged: the Prism dependency for Ruby 4.1 (#778) and the reload fix (#783).
- **What you do next:** Approve the `rubygems` publish step, then move the `v1` tag with the command that the run prints.

## The 1.13.0 release
- Eight work pull requests are in it: #751, #763, #761, #759, #740, #766, #778 and #783.
- A maintainer agreed to this release in chat on 2026-12-23. That yes covers 1.13.0 only, and this file is not an approval. Steps 1 to 4 and the checks before them are in "Releasing" in `AGENTS.md`. A maintainer does steps 5 and 6.
- #723 and #724 are closed as not planned. #597 and #699 are in `backlog`. #597 needs a decision: build the rule or close it.

## After 1.13.0
- Review #745 (`--daemon` runs RSpec, from meganemura). It was planned for 1.13.0 and now goes in the next version. It is behind `main`, so it needs a new CI run.
- Finish #775 (a limit for stuck pool workers, closes #774). It is a draft, and the full CI has not run on it.
- Review #767 (test folder rules for sources outside the project root, from Tips4tripsapp). It conflicts with `main`.

## Mutineer 2.0
- 2.0 is on `integration/v2.0` and is not released. The checklist is #284.
- Next 2.0 step: work through the open items of #284. Start with a Postgres app test, or write down why we skip it.
- The next 2.0 run is prepared and has not started: `/ba-orchestration-run mutineer/2026-12-06-v2.0-release-blockers`.

## Open for Claude
- (nothing open)

## Open for Codex
- (nothing open)

## Open for Grok
- (nothing open)
