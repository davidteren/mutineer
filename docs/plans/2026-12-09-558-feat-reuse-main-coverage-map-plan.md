# Plan: reuse a coverage map from main on a pull request (#558)

Planned by: Claude Opus 5.5, effort medium, 2026-12-09.
Build on: Claude Opus 5.5, effort medium.

This plan describes `main` at c107e3a8, before the build. Pull request #740
built it; where the build differs, a "Built:" note says how.

## What is left

These steps are merged on `main` (c107e3a8):

- #595 (closed): the cache sees an edit to a file that is not Ruby.
- #594 (closed, #722): under `--since`, the clean check runs only the tests of
  the sources that hold a mutant.
- #597 (closed, #726): a method-body edit that adds or removes lines
  recaptures only the tests of that source.
- #421 (closed): partial recapture.

So a pull request run that restores main's `.mutineer/` and passes the same
source folders as main (`mutineer run app --since origin/main`) already gets a
partial recapture. Three gaps stop the issue's "Done when":

1. **Silent fallbacks.** `Cache#partial_plan` (`lib/mutineer/coverage_map/cache.rb`)
   returns nil in about twelve places. Only the moved-lines and load-change
   cases print a reason. "Done when" item 2 needs a reason for every case.
2. **No CI recipe.** `docs/ci.md` and `README.md` have no "capture on main,
   restore on pull requests" recipe.
3. **No end-to-end test** of the exact "Done when" item 1: map saved at a main
   commit, a pull request commit changes one method body, the run recaptures
   only the tests that cover that source.

## Decisions (recommended options, taken)

- **No superset-of-sources reuse.** The issue proposed that a map over more
  sources could serve a run over fewer. Do not build it. The source list is
  in `run_inputs_digest` on purpose: standalone capture loads every source, so
  a smaller list changes the load lines. The recipe passes the same folders on
  main and on the pull request and lets `--since` pick the lines. Say this in
  the docs, as the answer to the issue's CI setup that passes only changed files.
- **Key the saved map by the merge base** (open question 2). The pull request
  restores the cache saved at `git merge-base origin/main HEAD`, with a prefix
  fallback to the newest main cache. Only main saves the cache: a pull request
  run's merge commit is not in a later checkout (#603).
  Built: the key is `github.event.pull_request.base.sha`, the base commit
  that the merge checkout holds, so no merge-base step is needed.
- **A changed file outside the sources** (open question 1): keep the current
  rule, capture every test, and now say which file. Per-test load records stay
  out of scope; #738 tracks them, and the docs limit names it.

## Build order (one commit each)

### Commit 1: every partial-recapture fallback says why

File: `lib/mutineer/coverage_map/cache.rb`, and the caller in
`lib/mutineer/coverage_map/capture_reuse.rb#cached_or`.

- Change `partial_plan` to return either a plan Hash or a reason String
  (or nil only when there is no cache). Keep the existing warnings that
  `moved_sources`, `remap_moved_lines`, `run_time_line_reader` and
  `warn_load_change` print; make those paths return their reason instead of
  printing, so one place prints. Do not print twice.
- `cached_or` prints one line when a cache existed but the plan is a reason:
  `[mutineer] coverage cache: <reason>; capturing every test.` Use the same
  form as the existing `work_tree_refusal` line. When `apply_partial` returns
  false (load snapshot diverged), print a reason too.
- Reasons, one per nil return (plain words, name the file where one exists):
  - not a saved map with partial-recapture keys / timings malformed:
    "the saved map is from an older Mutineer".
  - `parallel_workers_match?` false: "PARALLEL_WORKERS differs from the saved map".
  - `standalone_load_lines_current?` false: say the load-line record is out of date.
  - `run_inputs` differs: "the sources, --require files, boot file, load
    paths, framework, test seed or another run input (such as the preload
    state) differ from the saved map". If cheap, name
    the source list case separately ("the run's source list differs"), because
    that is the CI mistake this issue is about.
  - `dependencies_match?(except: sources)` false: name the first changed
    loaded file outside the run's sources (add a small helper that returns it
    instead of a Boolean; keep `dependencies_match?` for its other callers).
  - source list differs from the cached one.
  - skeleton changed: "the class body of <file> changed" (not only a method body).
  - `moved_sources` nil without its own message (table missing or row count
    changed): the older-map reason (an added or removed method changes the
    skeleton first, so a row count that differs means a damaged table).
  - `pairing_sets_changed?`: "the tests paired with a source changed".
  - recapture covers every test: "every test changed or covers a changed source".
- Silence stays for: no cache file, and a full cache hit.
- Tests in `test/coverage_map_test.rb` (or `test/partial_recapture_rule_test.rb`,
  follow where #421/#597 tests live): one test per reason that asserts the
  stderr line, built like the existing partial-recapture tests. Assert the
  mechanism: the run then captures every test (the "recaptured" count equals
  the test count, or the existing full-capture signal).

### Commit 2: end-to-end test of the main-to-pull-request flow

Test in `test/coverage_map_work_tree_test.rb` (it already makes git repos).

- Git repo with two sources and their tests, commit on `main`, run once with a
  cache dir (this is "main's capture").
- New commit (the pull request): change one method body in source A, add a line.
- Run again with `--since main` over the same folders, reusing the cache dir.
- Assert: only A's covering tests are recaptured (the
  `[mutineer] coverage cache: recaptured N of M` line or the map state), B's
  entries are kept, and the map equals a fresh full capture key for key.
- Second case: the pull request also changes a file outside the sources that
  a test loads. Assert every test is captured and the stderr line names that
  file.

### Commit 3: the CI recipe

- `docs/ci.md`: new section "Reuse main's coverage map on pull requests".
  Two GitHub Actions jobs:
  - push to `main`: checkout with `fetch-depth: 0`, run
    `mutineer run app --rails --no-since ...` (or the same command the project
    uses), then `actions/cache/save` of `.mutineer/` with key
    `mutineer-coverage-${{ runner.os }}-${{ github.sha }}`.
  - `pull_request`: checkout with `fetch-depth: 0`, a step that sets
    `base=$(git merge-base origin/${{ github.base_ref }} HEAD)`, then
    `actions/cache/restore` with key `mutineer-coverage-${{ runner.os }}-<base>`
    and `restore-keys: mutineer-coverage-${{ runner.os }}-`, then the run with
    the **same source folders** and `--since origin/<base_ref>`. No save step.
  - List when the run still captures every test, each with its message: a
    changed file outside the sources (a helper, a view, a lock file), a class
    body edit, a new or removed source, a changed boot file or run option,
    a different PARALLEL_WORKERS. Point at the follow-up issue (#738) for per-test
    load records.
  - Say: do not pass only the changed files as sources; that changes the
    source list and every test is captured.
  - Replace the paragraph at `docs/ci.md` line ~120 only if it now repeats the
    new section; keep the #603 fact.
  - Use `actions/cache` v4 syntax. Check the current major with Context7 or
    the action's README before writing it.
- `README.md`: one line in the CI part that links the new section.
- If the GitHub Action (`action.yml`) docs mention caching, add the same link.
- Check docs copies: `rake site:build` publishes `docs/`; run the website
  checks in AGENTS.md "Website checks" because `docs/` changed.

### Commit 4: CHANGELOG

Add an "Unreleased" entry: fallbacks name their reason; CI recipe for reusing
main's map. Follow the existing CHANGELOG style.

## Gates

- Commit level: the changed test files.
- Push level: `bundle exec rake test`, load smoke, `bundle exec rake yard:strict`
  (every new method and constant needs a docstring), website checks.
- Ready level: author self-check skill, then the pre-PR gate
  (`/dt-ship-pre-pr-gate`: ce-code-review, `fit-review` with
  `plan:docs/plans/2026-12-09-558-feat-reuse-main-coverage-map-plan.md`,
  `cubic review` local), local CI green.
- Open as a draft into `main`, labels `enhancement`, `priority: high`,
  `risk: medium`, `v1.12.0`, body `Closes #558`, What/Why/How first,
  "Built by: Claude Opus 5.5, effort medium". Mark ready when the gate is
  clean, then follow "After the pull request is open" in AGENTS.md.
  Never merge.

## Out of scope (#738 and the Decisions above)

- Superset-of-sources reuse (see Decisions).
- Per-test load records (follow-up issue #738).
- A cache input in the GitHub Action itself.
