# STATUS

Updated 2026-12-20.

## Last session handoff

- **What this is:** Mutineer 1.13.0 is built and merged into `main`, but it is not released yet.
- **What we finished:** All six 1.13.0 pull requests are merged: #751, #763, #761, #759, #740 and #766.
- **What you do next:** Decide if 1.13.0 goes out now, or waits for the two open contributor pull requests (#745 and #767).

## Before the 1.13.0 release
- Run `bundle exec rake fizzy:sample` on a clean, current `main`. The 1.13.0 run did not run it.
- Review #745 (`--daemon` runs RSpec, from meganemura). Its 16 checks are green.
- Review #767 (test folder rules for sources outside the project root, from Tips4tripsapp). It shows only 5 checks, so check that the full CI ran.
- Five issues still have the `v1.13.0` label and are not built: #597, #699, #712, #723 and #724. Move them to a later label.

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
