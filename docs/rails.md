# Rolling out Mutineer on a Rails app

Start with one Rails model, then add checks to CI when you understand the results.
This guide covers four stages. Stop at the stage that fits your team.

`mutineer init --rails` writes `.mutineer.yml` and prints the first run command.
It does not replace a file you already wrote.
Pass `--force` to replace one.

See the [CI guide](https://github.com/davidteren/mutineer/blob/main/docs/ci.md#github-action) and
[agent recipes](https://davidteren.github.io/mutineer/agentic-coding.html#action) for all Action inputs.

## One model locally

Add `gem "mutineer", group: :test, require: false` to your Gemfile and run `bundle install`.
Create the configuration, then run Mutineer on one model and its test:

```sh
RAILS_ENV=test bundle exec mutineer init --rails
RAILS_ENV=test bundle exec mutineer run app/models/order.rb --test test/models/order_test.rb
```

Review each survivor. Add a test for a missed behaviour, or record why the change
is equivalent before ignoring it. Start without a score threshold.
Full first-run steps: [First run to steady state](https://github.com/davidteren/mutineer/blob/main/docs/getting-started.md).

## Report-only in CI

Run Mutineer in CI and keep the report.
Leave the score gate off (`threshold` stays 0).
A red test suite still fails. A surviving mutant does not.

## A pull request gate

Scope the run to the pull request and fail when it adds a survivor.
Use `--since origin/main`, `--baseline`, and `--no-fail-fast`.

`--since` checks the lines the pull request changed.
With `--since`, the `--baseline` gate fails the job only when a new survivor appears or the run is incomplete.
That run does not check a score drop.
The score drop check is for a full run.
A run with other operators, or one that does not select a source file of the baseline run that still exists, skips the score check.
When a pull request changes tests, run a full scan of the chosen sources on that
pull request's commit before merging. Use `--no-since` with `--baseline` to check
for new survivors and a score drop, including in code whose source did not change.
A scheduled scan on the default branch refreshes the baseline; it does not check
the pull request's tests before merge.
For the first baseline and each refresh, follow the [baseline recipe](agentic-coding.md#ci-gate-fail-a-pr-only-when-it-makes-things-worse).
Leave `baseline:` and `only:` unset in `.mutineer.yml` for this workflow.
Pass the baseline in the PR command or Action input, and use `--no-fail-fast`.
Write a separate candidate and review it before replacing the saved report.
Use the same sources as your CI gate (`app/models` in the workflow below), with
the same test files, operators, Rails mode, strategy, daemon setting, and
environment. Run the Rails refresh with
`RAILS_ENV=test bundle exec mutineer run app/models --rails` plus the recipe's
remaining flags for the workflow shown below. Pass the same strategy or daemon
options if your workflow changes those defaults. Replace `.mutineer` in the
recipe paths if your `cache_dir` differs. Keep `only:` unset for the PR checks too.

## A threshold on chosen folders

Set `--threshold` on the folders whose score you trust, such as `app/models`.
Leave a new folder at report-only until its score is stable.
Raise the threshold only after the report stays green.

## GitHub Actions

This workflow runs Mutineer on a Rails app. It uses the app’s bundle and
scans all chosen sources on every pull request.

```yaml
name: Mutation testing
"on": pull_request
jobs:
  mutineer:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: "3.4"
          bundler-cache: true
      # A database-backed app also needs the database service and a
      # `bin/rails db:prepare` step from your test workflow.
      - uses: davidteren/mutineer@v1
        env:
          RAILS_ENV: test
        with:
          sources: app/models
          since: none
          rails: true
          use-bundler: true
          extra-args: "--no-fail-fast"
```

For report-only CI, leave `threshold` at 0 and `baseline` unset in both the workflow
and `.mutineer.yml`. To reject new survivors, first save a full run from the default
branch as `.mutineer/baseline.json` and make that file available in CI. Then set
`baseline: .mutineer/baseline.json` in the Action's `with:` inputs. Keep the key
unset in `.mutineer.yml`. Keep `since: none` to scan all chosen sources
on every pull request, including when only tests change. This avoids a workflow
edit for each PR, but can take longer than a scan of changed source lines. Add a
`threshold` when the chosen folders are ready.

```yaml
name: Mutation testing
"on": pull_request
jobs:
  mutineer:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: "3.4"
          bundler-cache: true
      # A database-backed app also needs the database service and a
      # `bin/rails db:prepare` step from your test workflow.
      - uses: davidteren/mutineer@v1
        env:
          RAILS_ENV: test
        with:
          sources: app/models
          since: none
          rails: true
          use-bundler: true
          baseline: .mutineer/baseline.json
          extra-args: "--no-fail-fast"
```

On `pull_request` events, omitting `since:` normally scans changed source lines
against the PR's base commit. The Action tries the base branch tip if needed. If
neither base resolves, it warns and supplies no `--since` override; any `since:`
setting in `.mutineer.yml` can still apply. `since: none` forces a full scan.

## GitLab CI

This GitLab job reports on Rails models paired with conventionally named tests.
Use a Linux or macOS runner with Ruby 3.4 or later, and prepare the test database
as you do for the test suite.

```yaml
mutineer:
  stage: test
  script:
    - RAILS_ENV=test bundle exec mutineer run app/models --rails --no-since --no-fail-fast --threshold 0 --format json
```

Models without a conventionally named test are skipped with a warning, even if
other tests cover them. The report counts those models and their mutants.
To include a model covered by differently named tests,
pass the relevant test files explicitly. For example:

```sh
RAILS_ENV=test bundle exec mutineer run app/models/order.rb --test test/integration/checkout_test.rb --test test/integration/refunds_test.rb --rails --no-since --no-fail-fast --threshold 0 --format json
```

Replace these paths with the model and tests in your app.

Leave `baseline` unset in `.mutineer.yml` for report-only CI. For a pull request
check, keep `--no-fail-fast` and fetch the target branch before adding `--since origin/main` (replace `main`
with that branch’s name), and supply a baseline from a full run on that branch.
When tests change, keep `--no-since` to check the pull request's full source scope.
Add `--threshold 90` when the chosen folders are ready.

## Parallel tests

Mutineer sets `PARALLEL_WORKERS=1`, so `parallelize` in `test_helper.rb` starts no Rails workers during a mutant run.
A `--test-command` script that sets `PARALLEL_WORKERS` again turns the workers back on.
Details: [Rails parallel tests, Spring, Bootsnap, and Redis](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#rails-parallel-tests-spring-bootsnap-and-redis).

## Daemon

A Minitest `--rails` run uses the daemon by default. It gives each worker its own test database.
A written `--daemon` works with Minitest or RSpec on a SQLite file, PostgreSQL, or MySQL 8 (`mysql2` or `trilogy`).
MariaDB and MySQL 9 or later are not tested: `--daemon` prints a warning and runs.
If Mutineer cannot read the server version, it prints a warning and runs.
On MySQL older than 8.0 (such as 5.7), the default daemon prints one warning and runs one daemon worker on the test database itself; a written `--daemon` stops the run before it copies any database.
Pass `--no-daemon` (or set `daemon: false`) there.
On a SQLite primary with Rails 7.1 or later, each worker copies every SQLite file database in `config/database.yml`, except those shared through `shared_databases`. So an app whose test databases are all SQLite files runs in parallel.
A shared database and all other names for its file use the base file, unless it is the primary file. Every name for the primary file uses the worker copy, even if an alias is listed in `shared_databases`.
On Rails 7.0, an extra database outside `shared_databases` means one worker, and only the primary database is copied. A parallel run that shares extra databases scores every mutant `error`: the shared-connection check needs Rails 7.1 or later.
On Postgres or MySQL, an app with an extra database outside `shared_databases` runs one worker. On Rails 7.1 or later, it can run in parallel when `shared_databases` lists every extra database and the tests never use those databases.
A mutant scores `error` when a shared database still holds a connection after its tests, or ran SQL during them.
Transactional tests open a connection to every database with a test pool, so check that caveat first.
On a SQLite primary, a SQLite connection to a file that is not a plain file in `config/database.yml` (an inline hash, or a `file:` name) is refused when the app registers it at boot, and so is a SQLite file config with a custom config class (no `_database=`): a written `--daemon` stops the run, and the default daemon runs one daemon worker on the test database instead, with one warning. When a test opens such an inline or `file:` connection and it is still registered when the tests end, the mutant scores `error`, also with one worker.
Any other connection that is not in `config/database.yml`, or a second class on the primary database (except on a SQLite primary with Rails 7.1 or later, where that class follows the worker copy), gives one worker when the app registers it at boot. When a test first opens it in a parallel run, the mutants whose tests open it score `error`.
See [More than one database](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#more-than-one-database).
On another adapter, the default daemon runs one daemon worker on the test database, with one warning, and a written `--daemon` stops the run with an error before it scores any mutant.
The [support matrix](https://github.com/davidteren/mutineer#is-it-production-ready) lists each case.
When that matrix says your app does not fit, set `daemon: false` in `.mutineer.yml` (the `init --rails` template has the line) to stay in-process and serial.

## Class-body macros

The operators `macro_removal` and `macro_option_removal` remove a class-body macro, such as `has_many` or `validates`, or one of its options ([#397](https://github.com/davidteren/mutineer/issues/397)).
They are off by default. In 2.0 they run with `--test-command`, and with `--daemon --strategy full_reload` on Minitest.
`strategy` has no key in `.mutineer.yml`, so a daemon command needs `--strategy full_reload`. A run from a file that names the operators, without that flag, exits 2.
The external command must boot Rails itself (for example `bin/rails test %{files}`). `--strategy redefine` with `--test-command` exits 2. `strategy` is not a `.mutineer.yml` key.
`--test-command` also exits 2 when `.mutineer.yml` sets `rails: true` or `boot:`, and no flag turns `rails` off for one run ([#660](https://github.com/davidteren/mutineer/issues/660)), so take those lines out for this run.
Pass a wide `--test` that includes every test directory and root-level test file the app uses, such as `--test test/models --test test/controllers`. Only the test files of the run judge a macro mutant. On the daemon, each macro mutant runs those files except a failed capture and a test that reached the source through a class from before the reload. A test the map does not see can still miss the mutant ([#683](https://github.com/davidteren/mutineer/issues/683), the macro form of [#668](https://github.com/davidteren/mutineer/issues/668)).
If the clean run fails with `Gem::LoadError` for `uri`, your Mutineer has issue [#611](https://github.com/davidteren/mutineer/issues/611): no setting of Mutineer avoids it, so update to a release with its fix.
The command and the limits: [Class-body macros](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#class-body-macros).
