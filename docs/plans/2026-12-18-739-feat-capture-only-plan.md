# Plan: `mutineer run --capture-only` saves the coverage map and runs no mutant (#739)

Planned by: Claude Opus 5.5, effort high, 2026-12-18.
Build on: Claude Opus 5.5, effort medium.

This plan describes `main` at 37fe99d8 (v1.12.0) plus pull request #740
(#558, the recipe that reuses main's coverage map). **Build only after #740 is
merged**: the recipe change below edits a section that #740 adds.

## What and why

The #558 recipe saves the coverage map on `main` and restores it on pull
requests. Today the job on `main` must run every mutant (`since: none`) to save
that map. The app that raised #558 has a 25-minute job limit, and a full scan
does not fit in it. `--capture-only` builds the map, runs the clean check,
saves the map and stops. No mutant runs.

## What the code does today

- `CLI.execute` (`lib/mutineer/cli.rb`) counts the unpaired mutants
  (`JobPlan.unpaired_counts`), calls `Runner.execute`, then builds the report.
- `Runner.execute` (`lib/mutineer/runner.rb`) collects the jobs first under
  `--since`, and returns before the capture when there is no job. Without
  `--since`, it boots, builds the map (`build_or_load` or `build_via_fork`),
  calls `JobPlan.abort_if_unclean!`, then collects the jobs and runs them.
- `DaemonBackend.execute` (`lib/mutineer/daemon_backend.rb`) collects the jobs
  first and returns when there is none. `prepare_run` then boots one daemon,
  provisions the worker databases and reads the map back from it.
- `CoverageMap#save` (`lib/mutineer/coverage_map/skeleton_digest.rb`) writes
  nothing when a clean check failed (`@failed_clean_tests` not empty). So a
  red suite already leaves no new map. No new code is needed for that.

## Decisions (recommended options, taken)

1. **A flag only, no `.mutineer.yml` key.** It changes what a run does, like
   `--dry-run`. A file key would turn every run into a capture.
2. **`--since` and `since:` are ignored.** The map must cover every source, so
   the pull request run can reuse it. Set `config.since = nil` in `CLI.run`
   after `validate!`. `since_paired_tests` then has no effect, because it needs
   `--since`.
3. **No report.** The run prints one stdout line and exits 0. It writes no
   JSON, HTML or human report, and no `--output` file.
4. **The "no effect" warning skips `--format` and `--output`.** The v1 Action
   always passes both (`action.yml` lines 478 and 479), so a warning would
   print on every CI run. The docs say that no report is written. The warning
   covers `--baseline`, `--threshold`, `--only`, `--fail-fast`, `--matrix` and
   `--since`, and prints only when the flag was typed: `config.explicit?(key)`
   and `config.origin(key)` starts with `--`. (`origin` alone returns the flag
   name for an unset value too.) One line names all of them.
5. **Usage errors (exit 2):** `--capture-only` with `--dry-run`, with
   `--test-command` (it builds no map), or with `--coverage-from` when
   `JobPlan.coverage_from_reused?(config)` is true (the run would reuse a map,
   not capture one). A run with no tests stays exit 2, as today.
6. **Daemon: one daemon, no workers.** Call `prepare_run` with
   `worker_count` 1. Do not start a worker daemon. A `nil` map or a map with
   `fallback?` true exits 1 with
   `mutineer: --capture-only could not build the coverage map`.
7. **The stdout line:**
   `mutineer: coverage map saved to <cache_dir>/coverage.json (<N> test files). No mutant ran.`
   `<cache_dir>` is the path as the user gave it (default `.mutineer`). When
   capture failed for some test files, add
   ` Capture failed for <K> test files; the next run captures them again.`
   The run still exits 0: the map is saved, and the next run retries them.

## Build steps (one commit each)

### 1. The flag and its checks

- `lib/mutineer/config.rb`: add
  `ConfigOption.new(field: :capture_only, type: :bool, flag: "--capture-only")`
  beside `:dry_run` (line 81, no `yaml_key`). Add `:capture_only` to the
  struct list (line 125) and `self.capture_only ||= false` beside line 154.
- `lib/mutineer/cli.rb`:
  - `BANNER`: one entry after `--coverage-from`.
  - Option parser: `o.on("--capture-only") { opts[:capture_only] = true }`
    beside `--dry-run` (line 202).
  - `validate!`: the three usage errors from decision 5.
  - New `warn_unused_capture_only_settings(config)`, called beside
    `warn_unused_dry_run_settings` (line 616). One line:
    `[mutineer] --capture-only runs no mutant, so <flags> have no effect; ignoring them.`
  - `CLI.run`: `config.since = nil if config.capture_only`, after `validate!`.
- Tests in `test/cli_test.rb`: the flag parses; each usage error exits 2 with
  its message; the warning prints once and names each typed flag; a flag from
  `.mutineer.yml` (such as `threshold:`) prints no warning.

### 2. In-process run

- `Runner.execute`: after `JobPlan.abort_if_unclean!` (the line after the map
  build), when `config.capture_only`:
  `return [AggregateResult.new([]), {}, { capture_only: true, timing: timing, test_files: config.tests.size, failed_test_files: coverage_map.failed_test_files.size }]`.
  Do not call `JobPlan.collect_jobs`. Because `since` is nil, `since_scope` is
  nil and `mutant_sources` is nil, so the clean check is the wide one.
  Keep the `ensure` block as it is (it restores `PARALLEL_WORKERS` and the
  output filter).
- `CLI.execute`: when `config.capture_only`, skip
  `JobPlan.unpaired_counts` (it parses every source for nothing). After
  `Runner.execute`, when `extras[:capture_only]`, print the stdout line from
  decision 7 and return 0 before the reporter.
- Tests (`test/cli_test.rb` or a new `test/capture_only_test.rb`):
  - On the standalone fixture: the run writes `coverage.json`, runs no mutant
    (assert `aggregate.total` is 0, not only the exit code), and prints the
    stdout line.
  - A later normal run on the same tree is a full cache hit (no capture line,
    no `capturing every test` line).
  - A later `--since` run after a same-line method-body edit recaptures only
    the tests of that source. This is the #558 recipe end to end.
  - Red suite: the run exits with the clean-check error, and a fresh cache
    directory has no `coverage.json`.
  - `--capture-only --since HEAD~1` captures every source (the `since` value
    is ignored) and prints the "no effect" line.

### 3. Daemon run

- `DaemonBackend.execute`: when `config.capture_only`, skip `collect_jobs`,
  `scope_since` and the `jobs.empty?` return. Compute `abs_tests`, call
  `prepare_run(config, abs_tests, 1, timing)`, quit `prepare_client` in the
  existing `ensure`, and apply decision 6. Return the same extras as step 2.
- Check during the build: `client.provision(1)` must not copy a worker
  database. If it does, skip `provision` for capture-only and say why in a
  comment.
- Test under `rake test:daemon` (`test/fixtures/rails_app`): capture-only with
  `--daemon` saves the map, starts one daemon (count the boots), and a later
  in-process `--daemon` run is a cache hit.

### 4. Docs and the recipe (same push as the code)

- `docs/cli.md`: the flag in the flag table, the three usage errors, the
  ignored flags, and that no report is written.
- `docs/ci.md`, section "Reuse main's coverage map on pull requests" (from
  #740): on the push event, replace `since: none` with
  `extra-args: "--capture-only"`. Add
  `format: ${{ github.event_name == 'push' && 'human' || 'json' }}`, so the
  push job's step summary does not say "Mutineer did not produce a report".
  Remove the sentence that limits the recipe to jobs where a full scan fits
  the time limit. Say the flag needs mutineer 1.13.0 or later (an older gem
  exits 2 with an unknown option).
- `CHANGELOG.md`: an Unreleased "Added" entry.
- `test/docs_contract_test.rb` fails until the flag is in the docs.

## Risks and checks

- **The two runs must use the same inputs.** The map on `main` is reused only
  when the pull request run has the same sources, `--require` files, strategy,
  framework and test list. With `since_paired_tests` on, the pull request run
  narrows its test list, so it sees removed tests. Say this in the recipe:
  keep `since_paired_tests` off, or accept a recapture of the removed tests.
- **No silent wrong result.** Capture-only scores no mutant, so it cannot give
  a false kill or a false survivor. The score model does not change.
- **The Fizzy sample** (`rake fizzy:sample`) does not change: no normal run
  changes.

## Gate

Full local gate (`rake test`, the load smoke, `rake yard:strict`), plus
`rake test:daemon` for step 3. Every new method and constant needs a YARD
comment. Then the author self-check, `/ce-code-review`, `/fit-review` and the
local `cubic review` before the pull request is marked ready.
