# CI: changed code and baselines

Use changed lines for faster CI checks and a saved baseline to catch regressions.

| Check | Behaviour |
|-------|-----------|
| Changed code | `--since REF` mutates lines changed since a Git ref. The GitHub Action defaults to the PR base. |
| Baseline | `--baseline FILE` compares a saved JSON report and fails on new survivors or an incomplete run. A full run (`--no-since` or `since: none`, and no `--only`) with the operators of the baseline run, and each of its source files that still exists, also fails on a score drop. Not with `--fail-fast` (exit 2). |

## Changed code only

```sh
bundle exec mutineer run lib --since origin/main
```

Untracked files are scored in full unless Git ignores them. Override `.mutineer.yml`’s `since:` for one run:

```sh
bundle exec mutineer run lib --no-since
```

A `--since` run still captures coverage for the tests of every source you pass.
From 2.0, a `--since` run with no `--threshold` above 0 and no `--baseline` runs only the tests of the changed sources (`since_paired_tests`).
A run with a `threshold` above 0 keeps every test, unless `since_paired_tests` is `true`.
A run with a `baseline` always keeps every test.
It applies to in-process and `--daemon` runs whose tests Mutineer paired.
`--test`, `--test-command`, `--baseline`, `--coverage-from` on an in-process `--rails` or `--boot` run, and a dry run keep the full test list.
Every source still loads.
See [Tests of the changed sources](cli.md#tests-of-the-changed-sources).

```sh
RAILS_ENV=test bundle exec mutineer run app --rails --since origin/main
```

The GitHub Action sets no `threshold` by default, so a default pull-request run uses only the paired tests.
A `threshold` above 0 or a `baseline` input keeps every test, as does `extra-args: "--no-since-paired-tests"`.
To narrow a `threshold` run anyway, set `since_paired_tests: true` in `.mutineer.yml`, or pass `extra-args: "--since-paired-tests"`.
A narrowed run keeps its coverage map in the `since` folder of the cache directory, so the full-run map stays.

### A survivor that appears only with `since_paired_tests`

A narrowed run does not run a test that pairs only with an unchanged source.
A mutant that only such a test kills shows as `survived` or `no_coverage`.
A mutant that only such a test covers, and does not kill, shows as `no_coverage` instead of `survived`.
`no_coverage` is outside the score, so a narrowed `--threshold` gate can pass where a full run fails.
So a run with a `--threshold` above 0 keeps every test unless the key is `true`.
A `--baseline` run does not narrow: it keeps every test, so its new-survivor check sees that mutant as `survived`.
With a written `true`, stderr says the setting has no effect, except on a dry run, which runs no tests.

1. Find the `[mutineer] --since: running` line in the log. It gives the test file counts.
2. Run the same command with `--no-since-paired-tests`, which beats the `.mutineer.yml` key.
3. If the mutant is killed there, a test paired with another source kills it. Add that test to the [`tests:` map](cli.md#extra-tests-for-a-source) for the changed source. If it survives there, it is a real survivor.

A full run (`--no-since`) sees both cases.

A `--baseline` run never shows this case, because it does not narrow.
The limits are in #552.

## Baseline

Leave `only:` and `baseline:` unset in `.mutineer.yml` when you create or refresh the baseline; pass the baseline only to the PR gate. Create and refresh the saved JSON report with the [full-run baseline recipe](https://davidteren.github.io/mutineer/agentic-coding.html#ci-gate).
Use the gate’s sources, test files and operators.
A gate run with other operators, or one that does not select a source file of the baseline run that still exists, skips the score check and says so. New survivors still fail it. It does not detect other test files (#816).
A source whose paired test file is gone keeps the score check, so a pull request that deletes that test file fails when the score falls. The two scores are then over different mutants: the run passes when the score does not fall (#816). Stderr names such a source, and `summary.unpaired_sources` counts it.
A report from a `--since`, `--fail-fast` or `--only` run can leave out survivors, so it exits 2 as a baseline.

```sh
mutineer run app/ --no-since --no-fail-fast --baseline .mutineer/baseline.json   # exit 1 on NEW survivors or a score drop, exit 3 on an incomplete run
```

A `--baseline` run must not stop at the first survivor. With `fail_fast` on, Mutineer 2.0 exits 2 before the run. Pass `--no-fail-fast`, as the commands on this page do.

`--baseline` reports new survivors by [mutant id](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids). It checks score drops only on full runs: a `--since` run and an `--only` run skip that check.
With `--threshold`, the worse result sets the exit code.

Directories or multiple sources run in one boot, with results per source. Tests pair by convention:

| Source or condition | Pairing |
|---------------------|---------|
| `app/foo/bar.rb` | `test/foo/bar_test.rb` and unclaimed `test/foo/bar_*_test.rb`, such as `bar_upsert_test.rb` |
| `app/models/concerns/storage/totaled.rb` | Prefer `test/models/concerns/storage/totaled_test.rb` or a pairable `test/models/concerns/storage/totaled_*_test.rb`. With no pairable test there, try the same names at `test/models/storage/`, plus `test/models/storage/test_totaled.rb` or `spec/models/storage/totaled_spec.rb`. A split owned by a longer source does not count. A longer source, such as `totaled_bytes.rb`, keeps its file when it pairs with that file. A model keeps a split file it already pairs with. A concern that was skipped can now run and change a score. |
| `user_session.rb` exists beside `user_session_test.rb` | The test stays with `user_session.rb` |
| `bar_upsert.rb` exists | `bar_upsert_guards_test.rb` stays with `bar_upsert.rb` |
| A spec already pairs | It stays as that one file |
| `packs/catalog/app/models/item.rb`, and no test by the rules above | `packs/catalog/test/models/item_test.rb` or `packs/catalog/spec/models/item_spec.rb`. The same split, `test/lib/`, concern and longer-source rules apply inside the pack, with `packs/catalog` as the root. A source at `packs/<pack path>/lib/` works the same way |

In `mutineer run`, a folder source leaves out these test files:

- A `test` or `spec` folder below it that sits beside an `app` or `lib` folder and is not inside one. So `mutineer run packs` leaves out `packs/catalog/test/`, and `mutineer run .` leaves out the top-level `test/`.
- With `--test`, each file of the test list.
- With `--test`, each folder named `test`, `spec` or `tests` that a `--test` path goes through, wherever that folder is. So `mutineer run . --test tests` leaves out all of `tests/`. A glob before the folder name, as in `--test 'packs/*/tests/**/*_test.rb'`, names each folder it matches that holds a file of that glob. The glob must spell the folder name: `tests`, `{test,tests}` and `[t]ests` count. A segment with `*` or `?` does not. Each part of a brace counts, also a part that holds a slash, such as `{lib,tests/unit}` (#750). A `--test` path that exists as typed, such as `component[1]/tests`, is that path and not a glob. A pack whose `tests/` holds no file of the glob, only a helper, is not named.

For a folder outside the project root, the folder rules start at the typed folder. For example, `mutineer run ../other --dry-run` leaves out `../other/test/` when it sits beside `../other/lib/`. When the path from the project root to the typed folder goes through a folder named `app` or `lib`, such as `../other/lib` or a folder in an installed gem, only the `--test` rules apply. Relative `--test` paths still start at the project root.

This is the same with and without `--test-command`. Stderr then prints one line with the count and only the first left-out path, such as `[mutineer] folder sources: left out 1 file, such as packs/catalog/test/models/item_test.rb (...)`. The other paths are counted but not named (#706). To keep the files of a left-out test folder as sources, type that folder too. A file of the `--test` list that a folder source yields is always left out.

A source pattern, such as `'lib/**/*.rb'`, follows the same rules (#644). They start at its literal head: the leading folders of the pattern with no `*`, `?`, `[` or `{`. So `mutineer run '**/*.rb'` leaves out the top-level `test/` as `mutineer run .` does, and `mutineer run 'test/**/*.rb'` with no `--test` keeps its files, as typing `test` does. The files that a pattern leaves out are counted on the same `[mutineer] folder sources: left out` line.

Any other test file in a folder source is still read as a source (#705). Examples: a test beside its source, a test folder inside `lib/` that the list does not name, or `tests/` with `--test '**/*_test.rb'`, because that glob names no folder. Pack roots other than `packs/` need a `tests:` map (#554).

A source with no paired test is skipped. The report counts its mutants. If that count fails, `unpaired_sources[].mutants` is `null` in JSON. These mutants are excluded from the score. They join the unrun-share warning unless `--fail-fast` is set.
A `tests:` map in `.mutineer.yml` adds its test files when the run holds a matching source; see [Extra tests for a source](cli.md#extra-tests-for-a-source).
For a `--baseline` gate, use the sources of the run that wrote the baseline.
### GitHub Action

The composite action (`action.yml`) runs the CLI:

```yaml
- uses: actions/checkout@v4
- uses: ruby/setup-ruby@v1
  with: { ruby-version: "3.4", bundler-cache: true }
- uses: davidteren/mutineer@v1
  with:
    sources: lib/
    baseline: .mutineer/baseline.json
    extra-args: "--no-fail-fast"
    threshold: "90"
```

Keep `--no-fail-fast` in `extra-args` when `.mutineer.yml` sets `fail_fast: true`. Without it the step fails with exit 2, and the reason is in the step log.
On `pull_request` this normally checks changed lines only. If the PR base cannot be resolved (the Action also tries the base branch tip), it warns and supplies no `--since` override. A `since:` setting in `.mutineer.yml` can still apply. With none, the run is a full scan. A changed-lines run cannot see a weakened test on unchanged code, so set `since: none` for any pull request that changes tests.

A pull request run uses `--since`, so the empty-run rule applies to it: it passes when the changed lines hold no mutant, and exits 3 when the sources it was given hold no mutant at all, or when every mutant on a changed line is in a source with no paired test. Pass `extra-args: --allow-empty` when such a run is expected. The upgrade steps are in the [CHANGELOG](https://github.com/davidteren/mutineer/blob/main/CHANGELOG.md) ("Upgrade from 1.x").

**Default change:** `pull_request` events use changed lines against the exact PR base commit. This excludes `pull_request_target`.
The Action fetches the commit for shallow checkouts, falling back to the base branch tip.

| `since` | Scope |
|---------|-------|
| Default on `pull_request` | Changed lines |
| `none` | Full scan |
| Explicit ref | Changed lines against that ref; the ref must be in the checkout (fetch it, or use `fetch-depth: 0`) |

A coverage cache (`.mutineer/`) that CI restores from an earlier run is reused only when the commit of that run is in the checkout, so use `fetch-depth: 0`. A map that a `pull_request` run saved at its merge commit is not reused by a later run: that commit is not in the next checkout, and the run captures every test with a line that says so ([#603](https://github.com/davidteren/mutineer/issues/603)).

| Default JSON output | Result |
|---------------------|--------|
| Step summary | Score table, then, when they apply, a `Dropped:` line for dropped repeats, a `Ran at load after tests:` line for `summary.ran_at_load_tested` above 0 (Mutineer 2.0 or later), an `Unpaired:` line for sources with no paired test (absent for a report from a CLI older than 1.9.0), the baseline line, a note when no mutant was in scope for the diff, and up to 20 survivors |
| PR diff annotations | Up to 50 survivors; `error` when the gate fails, `warning` when it passes |
| `report` output | Report path; `human` and `html` formats require the `output` input |

The CLI logs progress every 10%, in every format.

### Rails workflow

Rails needs `mutineer` in the Gemfile, `rails: true` and `use-bundler: true`.
Without these inputs, the Action runs a standalone gem without booting your app.
Save this as `.github/workflows/mutineer.yml`:

```yaml
name: Mutineer
on: pull_request

jobs:
  mutineer:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4", bundler-cache: true }
      - uses: davidteren/mutineer@v1
        env:
          RAILS_ENV: test
        with:
          sources: app/models
          rails: "true"
          use-bundler: "true"
          baseline: .mutineer/baseline.json
          extra-args: "--no-fail-fast"
```

### Rails with PostgreSQL

Before Mutineer boots Rails, add a database service, set `DATABASE_URL` and prepare the schema.
Match names and versions to your test workflow:

```yaml
jobs:
  mutineer:
    runs-on: ubuntu-latest
    services:
      postgres:
        image: postgres:16
        env:
          POSTGRES_PASSWORD: postgres
        ports: ["5432:5432"]
        options: >-
          --health-cmd pg_isready --health-interval 10s
          --health-timeout 5s --health-retries 5
    env:
      RAILS_ENV: test
      DATABASE_URL: postgres://postgres:postgres@localhost:5432/app_test
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4", bundler-cache: true }
      - run: bin/rails db:prepare
      - uses: davidteren/mutineer@v1
        with:
          sources: app/models
          rails: "true"
          use-bundler: "true"
          baseline: .mutineer/baseline.json
          extra-args: "--no-fail-fast"
```

### Action inputs

From [`action.yml`](https://github.com/davidteren/mutineer/blob/main/action.yml):

| Input | Default | What it does |
|-------|---------|--------------|
| `sources` | required | Space-separated files, directories or globs. The CLI expands a glob, so `**` matches every directory level |
| `test` | `""` | Test files, directories or globs. Empty pairs by convention and applies any `tests:` map in `.mutineer.yml`. The CLI expands a glob, so `**` matches every directory level |
| `since` | `""` | Git ref; PR base on `pull_request`; `none` scans all |
| `threshold` | `""` | Fail below this score |
| `baseline` | `""` | Saved `--format json` report |
| `baseline-epsilon` | `""` | Allowed score drop; CLI default 0 |
| `operators` | `""` | Comma-separated operators; empty uses Tier-1 (default set) |
| `framework` | `""` | `minitest` or `rspec`; empty auto-detects |
| `strategy` | `""` | `reload`, `redefine` or `full_reload` (`full_reload` needs the daemon and Minitest; see `docs/rails-setup.md`) |
| `jobs` | `""` | Parallel workers; empty uses CPU count. `--test-command`, `--fail-fast`, or an in-process `rails` run forces one worker |
| `rails` | `"false"` | Boot `config/environment`. Minitest uses the daemon; `--no-daemon` in `extra-args` keeps the run in-process |
| `format` | `"json"` | `human`, `json`, or `html`; JSON enables summaries and annotations |
| `output` | `""` | Report path; cannot be the baseline file |
| `extra-args` | `""` | Appended flags, such as `--no-daemon` |
| `working-directory` | `"."` | Project root |
| `use-bundler` | `"false"` | Run `bundle exec mutineer`; required for `rails: true` |
| `version` | `""` | Gem version without Bundler; empty uses the newest 2.x gem |

In YAML, quote a value that starts with `*`, `{` or `[`, because YAML reads that character itself:

```yaml
with:
  sources: '**/*.rb'
```

The `@v2` Action runs only mutineer 2.x: 2.0.0 or later, and below 3.0.
Without Bundler, the `version` input sets the gem version.
With `use-bundler: "true"`, `Gemfile.lock` sets it.
An empty `version` installs the newest 2.x gem.
A 1.x gem, from `version` or from the Gemfile, stops the step with exit 2, and the error names `davidteren/mutineer@v1`.
A gem from 3.0 also stops the step with exit 2 (issue #568).
A prerelease counts as its release: 2.0.0.rc1 runs and 3.0.0.rc1 stops.
On a self-hosted runner, the Action pins the newest installed 2.x gem that fits `version` (issue #693).
When it cannot pin, the plain command runs the newest installed gem, and the same check applies to that gem.
If that gem is outside 2.x, the step stops: uninstall it from the runner, or set `use-bundler: "true"` with a Gemfile that pins a 2.x gem.
When the Action cannot read the gem version, the step shows the error of `mutineer --version` and stops with exit 2.
With an `output`, the Action asks `mutineer config` for the baseline path, and for the cache directory when the folder of `output` does not exist.
When that command fails, the step shows its error and stops with exit 2.

The Action passes each word of `sources`, `test` and `extra-args` to the CLI as typed (2.0, #406, #644).
The CLI expands a glob in a source or in a `--test` value, and `**` matches every directory level.
In 1.x, bash expanded it and `**` matched one level, so a 2.0 run can select more source files, and more or fewer test files.
In 2.0, `**` does not enter a symlinked directory, so a run can also select fewer source files: pass that directory as its own source.
More source files can give more mutants and another score, so check a `threshold` and a `baseline` after the move.
A relative pattern is read from `working-directory`. A source pattern that matches no `.rb` file exits 2.
A test pattern that matches a directory (`test/*`, `test/*/`) no longer runs the tests in that directory, because the CLI's glob keeps files only. The run warns, names up to three such directories and counts the rest (issue #648): pass the directory or use `test/**/*_test.rb`.
No input brings the bash expansion back: write a narrower pattern when the count on stderr (`source pattern <glob>: N .rb files` or `--test <glob>: N test files`) is too high.
A source pattern in `extra-args` follows the same rules. Another word with a pattern character, such as an `--only` value, reaches the CLI as written.

## Reuse main's coverage map on pull requests

A pull request run can reuse the coverage map that a run on `main` saved. When the pull request changes only method bodies of the sources, with no added or removed line, and test files (except a method that runs while its file loads), the run captures again only the tests that cover a changed source, and the changed tests, not every test ([#558](https://github.com/davidteren/mutineer/issues/558)).
Any other file that git lists as changed, except `.mutineer.yml` and the cache folder, captures every test: a `CHANGELOG.md`, a doc, a workflow file, a view or a lock file. So the saving is largest for pull requests that change code only; a pull request that also updates the CHANGELOG captures every test, as it does today without the cache.
Of 133 merged pull requests of one Rails app that change a source ([measured 27 Nov 2026](https://github.com/davidteren/mutineer/issues/558#issuecomment-7218718356)), 11 (8%) changed only tests, docs and method bodies, with no added or removed line. A changed doc still captures every test, so expect a saving on at most that share.
Four rules make this work:

1. Pass the **same source folders** on `main` and on the pull request. Let `--since` (the Action's default on `pull_request`) pick the changed lines. Do not pass only the changed files as sources: standalone capture loads every source, so another source list changes what each test ran, and the run captures every test.
2. Only `main` saves the cache. A map that a `pull_request` run saves at its merge commit is not reused by a later run ([#603](https://github.com/davidteren/mutineer/issues/603)).
3. Check out with `fetch-depth: 0`. The run reuses a map only when the commit that saved it is in the checkout.
4. Turn `since_paired_tests` off on the pull request, with `--no-since-paired-tests` (or `since_paired_tests: false` in `.mutineer.yml`). In 2.0 it is on by default for a `--since` run with no `--threshold` above 0 and no `--baseline`. A run that narrows its tests keeps its map in `<cache_dir>/since/`, so it does not reuse the map from `main`. With another `cache_dir`, restore and save `coverage.json` in that folder.

On a push to `main`, this workflow runs `mutineer run --capture-only` ([#739](https://github.com/davidteren/mutineer/issues/739)). It captures the map for every source, runs the clean check, saves the map and runs no mutant. It ignores `--since`, also a `since:` key in `.mutineer.yml`. It exits 0 when the map is saved, and 3 when the clean check fails or the capture of a test file fails, so `main` keeps no map from a red suite or a failed capture. The flag needs mutineer 1.13.0 or later; an older gem exits 2 with `invalid option`. Before 2.0, the run exits 1, not 3, for these failures.

The `pull_request` workflow tests GitHub's merge commit of the pull request's head into its base. It restores the map that `main` saved at the base commit (`github.event.pull_request.base.sha`), and the merge checkout holds that commit. When `main` saved no map at that commit, it restores the newest map from `main`.

```yaml
name: Mutineer
on:
  push:
    branches: [main]
  pull_request:

jobs:
  mutineer:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4", bundler-cache: true }
      - uses: actions/cache/restore@v6
        if: github.event_name == 'pull_request'
        with:
          path: .mutineer/coverage.json
          key: mutineer-coverage-${{ runner.os }}-${{ github.event.pull_request.base.sha }}
          restore-keys: mutineer-coverage-${{ runner.os }}-
      - uses: davidteren/mutineer@v1
        with:
          sources: lib/                     # the same folders on main and on pull requests
          use-bundler: "true"               # mutineer and your test framework in the Gemfile
          format: ${{ github.event_name == 'push' && 'human' || 'json' }}
          extra-args: ${{ github.event_name == 'push' && '--capture-only' || '--no-fail-fast --no-since-paired-tests' }}
      - uses: actions/cache/save@v6
        if: github.event_name == 'push'
        with:
          path: .mutineer/coverage.json
          key: mutineer-coverage-${{ runner.os }}-${{ github.sha }}
```

The push job uses `format: human`. A capture-only run writes no report, so with `format: json` the Action's step summary says `Mutineer did not produce a report (exit 0)`. With `format: human` the Action passes no `--output` and writes nothing to the step summary; the result line is in the job log. Issue [#764](https://github.com/davidteren/mutineer/issues/764) tracks an Action input for this run. A `threshold` or `baseline` input on the shared step has no effect on the push job: the run prints one `has no effect with --capture-only` line for it. The save step runs only when the capture succeeded (exit 0). A failed capture deletes the map it saved, including a `--daemon` capture that ends with an empty map ([#758](https://github.com/davidteren/mutineer/issues/758)), except under `--strategy full_reload`, which saves the empty map and exits 0. An interrupted run can still leave a `coverage.json` or a `.tmp` file in the cache folder. So do not save the cache after a failed step.

When the run recaptures only part of the map, it prints `[mutineer] coverage cache: recaptured N of M test files; kept K.`
When no map was restored, the run captures every test with no line; the log of the restore step says it found no cache. A map that the `restore-keys` fallback takes from a newer `main` commit sees `main`'s later changes as changed files, so that run usually captures every test.
When it cannot reuse a restored map, it prints one line that says why and ends with `capturing every test.` The common causes:

| Change in the pull request | What the line names |
|----------------------------|---------------------|
| A file that a test loads and that is not a source (a helper, a support file) | That file. Issue [#738](https://github.com/davidteren/mutineer/issues/738) tracks this limit |
| Any other file that git lists as changed, except `.mutineer.yml` and the cache folder (a view, a fixture, a lock file, a doc, the CHANGELOG, a Ruby file no test loads) | That file ([#595](https://github.com/davidteren/mutineer/issues/595)) |
| A class-body edit, a method added or removed, or a method body that gained or lost lines | The source |
| A method that ran while its file loaded | The source |
| An added or removed source file, or another source list | The sources it adds or drops |
| A map from an older Mutineer, or a cache file that is not a saved map | That cause |
| A `--require` file, the boot file, the strategy, the load paths, the framework, the test seed, or a Mutineer version that records the map another way | The inputs it checks |
| An added or removed test that pairs with a source by name (`test/models/card_test.rb` for `app/models/card.rb`) | That the paired tests differ |
| Another `PARALLEL_WORKERS` value | Both values |
| A changed source, in a `--daemon` run where the app's bundle has no `prism` gem (possible from Ruby 4.1) | That cause, and the `gem "prism"` fix ([#777](https://github.com/davidteren/mutineer/issues/777)) |
| A changed source, and a map saved when Prism could not parse that file, or by a `--daemon` run without `prism` | That the map has no record of the file's shape. This run records it ([#777](https://github.com/davidteren/mutineer/issues/777)) |
| A commit that is not in the checkout | The commit, and the `fetch-depth: 0` fix |

## Refresh the baseline

Schedule a full scan on `main`. The PR gate reads the committed `.mutineer/baseline.json`, so the refresh ends with a manual step: download the artifact, check that `summary.score` is not null and `no_verdict` is empty, then commit it as `.mutineer/baseline.json` in a pull request.
Never overwrite the baseline read by the same step.

```yaml
name: Mutineer baseline
on:
  schedule:
    - cron: "0 3 * * 1"
  workflow_dispatch:

jobs:
  baseline:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with: { ruby-version: "3.4", bundler-cache: true }
      # A database-backed app also needs the database service, DATABASE_URL and
      # `bin/rails db:prepare` steps from the PostgreSQL recipe above.
      - uses: davidteren/mutineer@v1
        env:
          RAILS_ENV: test
        with:
          sources: app/models
          since: none
          rails: "true"
          use-bundler: "true"
          extra-args: "--no-fail-fast"
          output: mutineer-baseline.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: mutineer-baseline
          path: mutineer-baseline.json
```

More recipes, including GitLab CI: [Rails rollout guide](rails.md) and [AI agents and CI](agentic-coding.md).

**Prompt for your coding agent**

```text
Set up Mutineer in CI for this repo. 1) On main, run a full scan with --no-since --no-fail-fast --format json --output .mutineer/baseline.json. Check that summary.score is not null and no_verdict is empty, then commit the file (git add -f if .mutineer/ is ignored). 2) Add a pull_request workflow using davidteren/mutineer@v1 with sources set to our main code folder, the baseline input pointing at .mutineer/baseline.json, and extra-args "--no-fail-fast" (for Rails also rails: "true" and use-bundler: "true", plus the database setup from our test workflow); use since: none when a pull request changes tests. 3) Add a scheduled workflow on main that runs a full scan with since: none and uploads the JSON report as an artifact. Never write the report onto the baseline file in the same step.
```

## Timeouts and the score

The score is `killed / (killed + survived)`.

| Rule | Behaviour |
|------|-----------|
| Tests exceed `--timeout` | The mutant receives `timeout`, neither killed nor survived. On the daemon the limit is the written `--timeout`, and at least 60 seconds. A macro mutant can get a longer limit there (see [the CLI reference](cli.md)). `--timeout` does not apply to `--test-command` |
| An in-process worker hangs outside the test run | Mutineer stops it 60 seconds after `--timeout`, names the method on stderr, and scores the mutant `timeout` |
| Score exclusions | `timeout`, `no_coverage`, `uncapturable`, `unplaceable`, `ran_at_load`, `errored`, skipped and ignored mutants |
| Timeout counts | Human report: `Timeout:`; JSON: `summary.timeout` |
| `--threshold` failure | Exit 3 when multiple mutants lack verdicts and exceed 10% of attempted mutants |
| Nothing scored | Exit 3 under `--threshold` when something broke |

Timeouts cannot distinguish a mutant’s hang from a slow suite, so they never count as kills.
Raise `--timeout` if tests need longer to catch mutants.

A short timeout excludes mutants from the score and can fail the gate.