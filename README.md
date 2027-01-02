# Mutineer

[![Gem Version](https://img.shields.io/gem/v/mutineer?logo=rubygems&color=e23b3b)](https://rubygems.org/gems/mutineer)
[![CI](https://github.com/davidteren/mutineer/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/davidteren/mutineer/actions/workflows/ci.yml)
[![mutation score at least 85%](https://img.shields.io/badge/mutation%20score-at%20least%2085%25-67286a)](https://github.com/davidteren/mutineer/actions/workflows/ci.yml)
[![GitHub Marketplace](https://img.shields.io/badge/Marketplace-Mutineer%20Ruby-2da44e?logo=githubactions&logoColor=white)](https://github.com/marketplace/actions/mutineer-ruby)
[![Socket](https://img.shields.io/badge/Socket-security%20report-0a66c2?logo=socket&logoColor=white)](https://socket.dev/rubygems/package/mutineer)

**Find bugs your tests would miss.** Mutineer changes your Ruby code and runs your Minitest or RSpec tests.
Changes that still pass reveal possible test gaps. This is **mutation testing**.

**Features**

- **Minitest and RSpec.** Detected from test filenames; override with `--framework`.
- **Rails support.** `--rails` boots once. A Minitest run uses the daemon by default: each worker gets its own SQLite file, PostgreSQL, or MySQL 8 test database. RSpec does the same with a written `--daemon`. `--no-daemon` runs in-process, one mutant at a time.
- **Focused tests.** Runs tests that reach each changed line, likely and fast tests first. Stops at the first failure by default.
- **PR checks.** `--since origin/main` checks changed lines; `--baseline` gates new survivors, and score drops on full runs (no `--only`) with the operators of the baseline run and each of its source files that still exists. When tests change, run a full scan (`--no-since`).
- **CI and agents.** GitHub Action, versioned JSON, stable mutant ids, clear exit codes, and one runtime gem dependency (`prism`).

📖 **[davidteren.github.io/mutineer →](https://davidteren.github.io/mutineer/)**: overview, operators, and usage.

## Quick start

Plain Ruby:

```sh
gem install mutineer
mutineer run lib/discount.rb --test test/discount_test.rb
```

Rails: add to your `Gemfile` test group:

```ruby
gem "mutineer", group: :test, require: false
```

Install, create `.mutineer.yml`, and check one model:

```sh
bundle install
RAILS_ENV=test bundle exec mutineer init --rails
RAILS_ENV=test bundle exec mutineer run app/models/order.rb --rails
```

Without `--test`, `app/models/order.rb` pairs with `test/models/order_test.rb` or `spec/models/order_spec.rb`.
A concern at `app/models/concerns/storage/totaled.rb` pairs with `test/models/concerns/storage/totaled_test.rb` or an unclaimed split test such as `test/models/concerns/storage/totaled_bytes_test.rb`.
With no test there, it pairs with `test/models/storage/totaled_test.rb`, an unclaimed split test such as `test/models/storage/totaled_bytes_test.rb`, `test/models/storage/test_totaled.rb`, or `spec/models/storage/totaled_spec.rb`.
A pack source such as `packs/catalog/app/models/item.rb`, with no test by those rules, pairs by the same rules inside its pack, such as `packs/catalog/test/models/item_test.rb`.
See [Quick start](https://github.com/davidteren/mutineer/blob/main/docs/quick-start.md).

## Documentation

| Guide | What it covers |
|-------|----------------|
| [Quick start](https://github.com/davidteren/mutineer/blob/main/docs/quick-start.md) | Install, run, fix a survivor |
| [First run to steady state](https://github.com/davidteren/mutineer/blob/main/docs/getting-started.md) | One file through changed-code CI |
| [Reading results](https://github.com/davidteren/mutineer/blob/main/docs/results.md) | Reports, survivors, suppression, mutant ids, kill matrix |
| [Set up Rails, the daemon, and databases](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md) | Rails, daemon, databases, Spring, Bootsnap, Ruby < 3.4 |
| [Roll out on a Rails app](https://github.com/davidteren/mutineer/blob/main/docs/rails.md) | Four stages from model to CI gate |
| [CI: changed code and baselines](https://github.com/davidteren/mutineer/blob/main/docs/ci.md) | `--since`, `--baseline`, reusing main's coverage map on pull requests, Action inputs, timeouts |
| [CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md) | Flags, defaults, `.mutineer.yml` |
| [Comparison](https://github.com/davidteren/mutineer/blob/main/docs/comparison.md) | Mutineer, Mutant, other Ruby tools, fit-check prompt |
| [AI agents and CI](https://davidteren.github.io/mutineer/agentic-coding.html) | Agent loop and CI recipes |
| [JSON schema](https://davidteren.github.io/mutineer/json-schema.html) | Versioned report contract |
| [STABILITY.md](https://github.com/davidteren/mutineer/blob/main/STABILITY.md) | Release guarantees |

## Is it production-ready?

Check your database and framework before adding a CI gate.
Mutineer requires Ruby 3.4 or later. In-process runs require Linux or macOS for forks.
Plain Ruby projects without databases support parallel runs.
In the Status column, `supported` means parallel runs work and `serial only` runs one mutant at a time.

<!-- contract:support-matrix -->
| Ruby | Database | Framework | Parallelism | Status |
| --- | --- | --- | --- | --- |
| 3.4 or later | SQLite file | Minitest | supported | supported |
| 3.4 or later | SQLite file | RSpec | supported with a written `--daemon` | supported |
| 3.4 or later | PostgreSQL | Minitest | supported | supported |
| 3.4 or later | PostgreSQL | RSpec | supported with a written `--daemon` | supported |
| 3.4 or later | MySQL 8 | Minitest | supported | supported |
| 3.4 or later | MySQL 8 | RSpec | supported with a written `--daemon` | supported |
| 3.4 or later | MariaDB | Minitest | not tested | not tested |
| 3.4 or later | MySQL 9 or later | Minitest | not tested | not tested |
| 3.4 or later | SQLite in memory | Minitest | not supported | serial only |
| 3.4 or later | SQLite in memory | RSpec | not supported | serial only |
| 3.4 or later | more than one database, all SQLite files | Minitest | supported on Rails 7.1 or later | supported |
| 3.4 or later | more than one database, with an extra one that no worker copies (a Postgres or MySQL primary, a database that is not a SQLite file, or Rails 7.0) outside `shared_databases` | Minitest | one worker | serial only |
| 3.4 or later | more than one database, the extra ones in `shared_databases` (`.mutineer.yml` only) | Minitest | supported on Rails 7.1 or later | supported, unless the test environment registers a pool for a shared database, or a test runs SQL on one (each such mutant scores `error`) |
| 3.4 or later | more than one database | RSpec | as the Minitest rows, with a written `--daemon` | as the Minitest rows |

This matrix is for a Rails app on Ruby 3.4 or later. A plain Ruby project
with no database runs in parallel with either framework.
`not supported` means `--daemon` cannot run that cell; `not tested` means no CI
job runs it. SQLite file means a plain filesystem path, not `:memory:` or a `file:` URI.

- A Minitest `--rails` run uses the daemon by default (`reload`, one worker per CPU). `--no-daemon` is serial on
  every row. An in-process run uses `redefine` unless you write `--strategy`. RSpec uses the daemon
  only with a written `--daemon`. `--matrix` and `--coverage-from` runs are in-process and serial.
- When the default daemon cannot set up worker databases (SQLite in memory, or a PostgreSQL role that cannot create
  databases), the run prints one warning and runs one daemon worker on the test database itself. A written `--daemon` exits 3 instead.
  An app with an extra database that no worker copies runs one daemon worker, with the default daemon and with `--daemon`.
- CI compares each mutant by id between `--jobs 8` and `--jobs 1` on PostgreSQL 16 and MySQL 8. The proof on three
  reference apps, one on PostgreSQL, is [#284](https://github.com/davidteren/mutineer/issues/284), before the 2.0 release.
- MySQL older than 8.0 stops `--daemon`. MariaDB and MySQL 9 or later warn and run.
- On Rails 7.1 or later, an app whose test databases are all SQLite files runs in parallel: each worker
  copies every SQLite file except those in `shared_databases`. CI tests that row.
- On Postgres and MySQL, `--daemon` isolates only the primary connection, so an extra database outside
  `shared_databases` means one worker. On Rails 7.0, any extra database outside `shared_databases` means one worker.
- On Rails 7.1 or later, list the databases your tests never use in `shared_databases`, and the workers
  run in parallel. CI tests that row on SQLite. See [More than one database](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#more-than-one-database).
  A connection that is not in `config/database.yml` (an inline `establish_connection`), or a second class on the
  primary database, also gives one worker when the app registers it at boot. When a test first opens it in a
  parallel run, the mutants whose tests open it score `error`. On a SQLite primary, an inline SQLite connection to a
  file, or a disk `file:` name, stops a written `--daemon` run when registered at boot (the default daemon runs one worker on the test database), and scores `error` when a test opens it and it is still registered when the tests end, also with
  one worker; a second class on the primary follows the worker copy on Rails 7.1 or later.
- Postgres worker databases are copied once at the start; MySQL 8 worker databases are created then and the rows copied.
- A test that commits rows outside a transaction leaves them in that worker's
  database, and the next mutant on that worker sees them. Rails parallel tests have the same limit.
- RSpec: the first failed example with an Active Record connection or lock
  error scores `errored`, on the same classes as Minitest
  ([#347](https://github.com/davidteren/mutineer/issues/347)).
  On Rails 8, `ConnectionNotDefined` is a code error and still scores `killed`.
  On Rails 7.2 that case raises `ConnectionNotEstablished` and scores `errored`.
  Other statement errors still score `killed`.

Mutineer sets `PARALLEL_WORKERS=1`, so a `parallelize` call in `test_helper.rb` starts no Rails workers during a mutant run.
See [Rails parallel tests, Spring, Bootsnap, and Redis](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#rails-parallel-tests-spring-bootsnap-and-redis).

<!-- /contract:support-matrix -->

Older Ruby apps use `--test-command`; Mutineer still requires Ruby 3.4 or later.
This path uses one Mutineer worker and no coverage-based test selection by default; a wrapper can re-enable Rails test workers by setting `PARALLEL_WORKERS`.

| Subprocess result | Score |
|---|---|
| Exit 1, normally | `killed` |
| SimpleCov gate exit with a failing test | `killed` |
| Other exit code | `error` |
| Crash before a test fails | Can score `error` |
| Only a SimpleCov gate fails, with its gate message, a passing summary, and at least as many summary lines as the clean run (at the start of a line, when the clean run's summary started one) | `survived` |
| A SimpleCov gate stops a chain of suites: gate message, all tests passing, and fewer summary lines than the clean run (at the start of a line, when the clean run's summary started one) | `error` |

See [Apps on Ruby < 3.4](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#apps-on-ruby--34)
and release guarantees in [STABILITY.md](https://github.com/davidteren/mutineer/blob/main/STABILITY.md).

## What is mutation testing?

Mutation testing changes code to check whether your tests notice.
Each changed copy is a **mutant**, such as replacing `>=` with `>` or `&&` with `||`.

| Result | Meaning |
|---|---|
| **Killed** | A test failed and caught the change. |
| **Survived** | All tests passed. Inspect the change for a test gap. |

### A small example

```ruby
# lib/discount.rb
class Discount
  def rate(qty)
    return 0.1 if qty >= 10
    0
  end
end
```

Tests check quantities 1 and 50: 100% line coverage. Mutineer changes `>=` to `>`; both tests pass:

```text
lib/discount.rb
  Discount#rate (discount.rb:3)
  Operator: comparison  (>= -> >)
  -     return 0.1 if qty >= 10
  +     return 0.1 if qty > 10
```

No test checks exactly 10. Testing 10 kills the mutant. Run the example, tests and report in [Mutation testing, explained](https://davidteren.github.io/mutineer/learn.html).

### Coverage and mutation testing

| Check | What it shows |
|---|---|
| Line coverage | Which lines ran |
| Mutation testing | Whether tests detect changes to those lines |

Tests without assertions add coverage but kill mutants only when changes cause errors.
This gap is common in rushed tests and tests written by AI agents.

## How it works

1. **Parse.** [Prism](https://github.com/ruby/prism), the Ruby parser, parses source files. Mutineer uses only the `prism` gem and the standard library.
2. **Mutate.** Operators make one change per mutant. Mutineer parses each result again and skips invalid Ruby.
3. **Map coverage and check unchanged tests.** Each test file runs with coverage to map lines to tests.
   `.mutineer/coverage.json` caches the map. A method-body edit with no added or removed line recaptures the tests that cover that source; an added or edited test file recaptures that test. A class-body edit, a load-time method, a `--require` file, a project file the tests load, or any other project file that git lists as changed since the saved map (except `.mutineer.yml` and the cache folder), such as a view or a fixture, recaptures every test. So does any changed source in a `--daemon` run where the app's bundle has no `prism` gem. A fresh capture runs every
   test alone; a failure stops the run. With a cached map, only the tests that cover the sources run again,
   alone and together, because a mutant runs only those tests. Under `--since` (without `--only`), a reused
   map checks only the tests of the sources that hold a mutant, so a red test outside that set does not stop
   the run. When no test covers those sources, the wider set runs. A test that is captured (every test on a
   fresh capture, or a test captured again) still runs alone, and its failure stops the run. In a standalone run, a line that runs only
   while the source loads does not count as coverage of every test. The conventionally paired test still
   covers that line. A test that a `tests:` map entry adds for that source covers the line too, when a
   conventionally paired test is in the run. With no conventionally paired test in the run,
   every test still covers it. When a saved map exists but is not reused, a line on stderr says why. In CI, a pull request
   can reuse the map that `main` saved: see [Reuse main's coverage map on pull requests](https://github.com/davidteren/mutineer/blob/main/docs/ci.md#reuse-mains-coverage-map-on-pull-requests).
4. **Run each mutant in a fork.** The parent loads code once, including the app with `--rails`.
   A source that needs other files loaded first can use `--boot` or `boot:`, or be listed after the file that loads them.
   Without a boot file, `require:` files load after the sources.
   Children run in parallel on Linux and macOS.
   Each loads the changed file (`reload`), replaces the changed method (`redefine`), or reloads the Rails app (`full_reload`, daemon and Minitest only).
   Only covering test files run: paired tests first, then fastest to slowest. In-process runs stop at the first failure unless `--matrix` requests every covering test. `--daemon` mutant runs always stop at the first failure: `--matrix` with `--daemon` exits 2.
   The clean check and each mutant run share one seed: Minitest uses `SEED` or `1`, and a random RSpec order uses seed `1` unless the suite sets one. See the [CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md#test-order).
5. **Score.** A failing test kills the mutant; all tests passing means it survived.
   Score: `killed / (killed + survived)`. In coverage-guided runs, timeouts, errors, and uncovered lines count as neither; `--test-command` has no coverage, so a mutant no test reaches survives.

| Alternative backend | Changes to step 4 |
|---|---|
| `--daemon` | Boots Rails once in a persistent process; isolates each worker's test database. The default for Minitest `--rails` |
| `--test-command` | Runs tests in another Ruby subprocess; writes mutants to the real file, then restores it. Run the tests in a fixed order (`SEED=1 mutineer run ...` for Minitest, `--order defined` for RSpec, with no `--order rand` in `SPEC_OPTS`) |

| At a glance | |
|---|---|
| Parser | Prism (1.2.0 or later, below 3). The `prism` gem is the one runtime dependency, installed with Mutineer |
| Ruby | 3.4 or later; older apps use `--test-command` |
| Operators | 24 (5 by default, 19 opt-in) |
| Isolation | One fork per mutant on Linux and macOS |
| Report formats | human, JSON (versioned schema), HTML |

## Usage

```sh
mutineer run <source...> [--test <test>...] [options]
mutineer run 'lib/**/*.rb'        # a source is a file, a directory or a quoted glob
mutineer init [--rails] [--force]
mutineer triage REPORT.json --reason TEXT (--id ID ... | --all)
mutineer migrate <source...> [--dry-run] [--operators LIST]
mutineer matrix merge REPORT.json...
mutineer config cache_dir|baseline [run options]
```

`mutineer triage REPORT.json --reason TEXT` prints `ignore:` entries and does not edit files.
A report whose `summary.id_format` is not `3` exits 2.
`--id ID` selects one survivor. Repeat `--id` for several. `--all` selects every survivor.
A copy id selects that survivor and every id in its `copies`.
Paste every entry. An entry ignores only its own id.

`mutineer matrix merge REPORT.json...` merges the `--format json` reports of `--matrix` runs over different sources, such as split CI jobs, into one kill matrix. It prints JSON with the kill counts, blind tests and redundant tests that one `--matrix` run over all those mutants would report, with no score or run totals: its `summary` holds only `id_format`. The reports must come from the same code and tests; Mutineer cannot check that yet ([#732](https://github.com/davidteren/mutineer/issues/732)). A report whose matrix has no rows, such as a `--since` run with nothing to test, adds nothing. It exits 2 when two reports share a mutant or one report lists a mutant twice, when a report has no matrix, or when a report is merged, malformed or from Mutineer 1.x. See [Merged kill matrix](https://davidteren.github.io/mutineer/json-schema.html#merged-matrix).

`migrate --dry-run` lists `ignore:` entries that match no mutant in the sources and operators you pass. It writes nothing and exits 1 when any entry matches nothing. Run it over every source. `run` lists the unmatched ids under `summary.unmatched_ignores` and still exits 0. Every format-2 id (Mutineer 1.3.0 through 1.x) in that run shares one stderr line. An id from before 1.3.0 is not format 2: migrate it on the last 1.x release first, or it gets a plain unmatched line. Any other unmatched entry has its own line. `--since` does not warn about an entry whose mutant sits outside the diff. A run of some files warns only about entries those files and operators do not match. A source you passed that has no paired test is skipped, but its mutants still count for ignore matching, so `run` and `run --dry-run` agree; they stay out of the score and cannot fail `--threshold` (see [unpaired counts](https://github.com/davidteren/mutineer/blob/main/docs/json-schema.md)). `--only` skips the check, except for a format-2 id that hits a mutant of the run. See [Mutant ids](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids).

### Options

Full flags, defaults, and `.mutineer.yml` keys: [CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md).

| Flag | Meaning |
|------|---------|
| `--test PATH` | Test file, directory, or quoted glob. Repeat the flag. Omit it to pair tests by convention and apply any `tests:` map. Unmatched sources are skipped and counted in the report. |
| `--threshold FLOAT` | Exit 1 when the score is below FLOAT. Exit 3 when the run is incomplete: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted (default: 0 = off) |
| `--since REF` | Mutate only lines changed since git `REF`, such as `origin/main` |
| `--[no-]since-paired-tests` | With `--since`, run only the tests paired with the sources that have a mutant on a changed line (in-process and `--daemon`). Default: on for a `--since` run with no `--threshold` above 0 and no `--baseline`; `--no-since-paired-tests` runs every test. Not with `--test`, `--test-command`, `--baseline`, or `--coverage-from` on an in-process `--rails` or `--boot` run |
| `--baseline FILE` | Exit 1 for new survivors or score drops on full runs, against a prior JSON report from a full run. Exit 3 for an incomplete run. Not with `--fail-fast` (exit 2). Under `--only` the score check is skipped. A run with other operators, or one that does not select a source file of the baseline run that still exists, skips the score check. |
| `--rails` | Boot `config/environment` once. Minitest: the daemon, `reload`, one worker per CPU. `--strategy full_reload` reloads the app for each mutant (daemon and Minitest only). `--no-daemon`, RSpec without a written `--daemon`, `--matrix` and `--coverage-from`: in-process, `redefine` unless `--strategy` is written, one worker |
| `--boot FILE` | Require this file once before the sources. An app entry point, or a gem's `lib/<name>.rb`. `require:` files load after this file |
| `--[no-]daemon` | Use or skip the daemon: isolated worker databases. On by default for Minitest `--rails`; RSpec needs `--daemon` written |
| `--jobs N` | Worker count; default: one per CPU. `--test-command`, `--fail-fast`, or an in-process `--rails` run forces 1 |
| `--format human\|json\|html` | Report format; default: human |
| `--dry-run` | List mutants without running tests. With `--format json`, print them with their ids |
| `--capture-only` | Build and save the coverage map for every source; run no mutant and write no report (1.13.0) |

### Exit codes

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | No gate failed and no run failure. Score ≥ threshold (or no gate) **and** no baseline regression, **and** no incomplete run under an active `--threshold` or `--baseline` gate. With no gate, an incomplete run exits 0 and warns on stderr. |
| `1` | The tests are too weak: score below `--threshold`, OR a `--baseline` regression (a new survivor, or a score drop on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists). Also: `mutineer migrate` left an `ignore:` entry it could not map. |
| `2` | Usage or config error, including a mistyped flag, a bad path that Mutineer finds before the run starts, a missing `--boot` or `require:` file that the run needs, an unreadable baseline, one whose `summary.id_format` is not 3, or one that a `--since`, `--only` or fail-fast run wrote, a `mutineer triage` report whose `summary.id_format` is not 3, `--baseline` with `--fail-fast` or `fail_fast: true`, an unknown operator or config key in `.mutineer.yml`, a bad `ignore:` value or entry, or a config file that is not a YAML mapping. |
| `3` | The run is not trustworthy: a red unmutated suite, a source it cannot read, a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them), a daemon or worker database failure, a `--capture-only` run that cannot build or save its map, another run that owns the files, a failure to filter stdout and stderr, a system or argument error in the middle of a run (such as a report folder that is gone or a `--test-command` program that cannot be started), an unexpected error, an empty run without `--allow-empty` (a `--since` run whose sources hold mutants but whose changes hold none passes), or an incomplete run under `--threshold` or `--baseline`: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Also: `mutineer migrate` could not read a source. |
<!-- /contract:exit-codes -->

### Operators

List with `mutineer --list-operators`. Enable specific operators with `--operators`.

| Group | Operators |
|---|---|
| Tier 1 (default) | `arithmetic`, `comparison`, `boolean_connector`, `boolean_literal`, `statement_removal` |
| Tier 2 (opt-in) | `return_nil`, `literal_mutation`, `condition_negation`, `string_literal`, `regex`, `collection_method`, `safe_navigation`, `range`, `negation_removal`, `chain_link`, `call_to_receiver`, `operand_removal`, `array_literal`, `condition_true`, `condition_false`, `operator_assignment`, `rescue_body` |
| Tier 3 (opt-in, `--test-command`, or `--daemon --strategy full_reload` on Minitest) | `macro_removal`, `macro_option_removal` (see "Class-body macros" below) |

The default operators give no mutant to some methods, such as a method whose body is one `if` with a `rescue`.
The report counts these methods on its `No mutants:` line. `--dry-run --verbose` and the JSON report list them.
A method listed there is not proven tested. For a method with an `if`, `unless`, ternary or modifier condition,
add `condition_true` and `condition_false` to force its branches. They do not help an empty method or a `case`.
The `--operators` list replaces the default set, so name the default operators too:

```sh
mutineer run lib --operators arithmetic,comparison,boolean_connector,boolean_literal,statement_removal,condition_true,condition_false
```

For a `rescue` clause, add `rescue_body`. It replaces each `rescue` body with `nil`, even a one-statement body,
and turns `x rescue y` into `x rescue nil`. `return_nil` also reaches a method with a def-level `rescue`:
it gives `nil` for the final expression of the body (or of the `else` clause when there is one) and of each `rescue` clause (#418). A final explicit `begin ... end` block gets the same treatment (#470).

### Class-body macros

1. **What they do.** `macro_removal` replaces a class-body macro call with `nil`. `macro_option_removal` removes one keyword option of such a call, such as `dependent: :destroy`. The macros are validations (`validates`, `validate`, `validates_with`, `validates_associated`, `validates_*_of`), associations (`has_many`, `has_one`, `belongs_to`, `has_and_belongs_to_many`), `scope`, and callbacks (`before_`, `after_` or `around_` with a model event or `action`, so controller `before_action` callbacks count too, and the `after_*_commit` names). A call counts when it is a direct statement of a class or module body, or of a concern's `included` or `prepended` block. The subject name is the class, the macro and its first argument: `Card.has_many(:entropies)`. Only the first argument is in the name, so `validates :name, :email, presence: true` is `Card.validates(:name)`. An option that a call cannot load without, such as `through:` beside `source:`, gives no mutant.
2. **How to run them.** `--operators` replaces the default list, so name the five default operators too. On a Rails app, use the daemon. `strategy` has no key in `.mutineer.yml`, so the command needs `--strategy full_reload`. A run from the file below without that flag exits 2.

   ```sh
   SEED=1 mutineer run app/models --test test/models \
     --rails --daemon --strategy full_reload \
     --operators arithmetic,comparison,boolean_connector,boolean_literal,statement_removal,macro_removal,macro_option_removal
   ```

   ```yaml
   # .mutineer.yml
   rails: true
   operators:
     - arithmetic
     - comparison
     - boolean_connector
     - boolean_literal
     - statement_removal
     - macro_removal
     - macro_option_removal
   ```

   `--test-command` is the other way. It exits 2 when `.mutineer.yml` sets `rails: true` or `boot:`, and no flag turns `rails` off for one run (#660). Take those lines out for this run. The sample file has no `daemon:` key. `--test-command` and `daemon: true` cannot be combined, and the daemon command passes `--daemon` itself.

   ```sh
   SEED=1 mutineer run app/models --test test/models \
     --test-command "bin/rails test %{files}" \
     --operators arithmetic,comparison,boolean_connector,boolean_literal,statement_removal,macro_removal,macro_option_removal
   ```
3. **Which backend.** `--daemon --strategy full_reload` (Minitest) and `--test-command` run macro mutants in 2.0. Each mutant needs a class body that Ruby runs from the start. The daemon reloads the app for each mutant. The external command must boot Rails itself (for example `bin/rails test %{files}`). An in-process run, `--strategy reload`, `--strategy redefine`, and RSpec on the daemon exit 2 and say what to use. `strategy` is not a `.mutineer.yml` key. `--strategy redefine` with `--test-command` exits 2, because that command supports only `--strategy reload`. More backends can accept them in a minor release.
4. **Which tests judge a macro mutant.** Only the test files of the run. On the daemon, a macro mutant runs those files except a file whose capture failed and a file that reached the source through a class from before the reload, because no line coverage can choose tests for a class body. Without `--test`, the files are the tests paired with the sources, so a test in another file that checks the macro does not run. On one real app that gave 2 false survivors in 38 macro mutants. Pass a wide `--test` that covers every test directory and root-level test file your app uses, such as `--test test/models --test test/controllers`. Mutineer prints one line that says so when a run has macro mutants. A test that holds the class from before the reload, and that calls no method the source defines, is not in that dropped set and can miss the mutant ([#683](https://github.com/davidteren/mutineer/issues/683), the macro form of [#668](https://github.com/davidteren/mutineer/issues/668)). A cheaper selection that still matches a fresh process is [#684](https://github.com/davidteren/mutineer/issues/684).
5. **The cost.** The models of one real Rails app gave 589 macro mutants, next to 731 mutants of the default operators. A survivor takes about as long as the whole test set. On that app, a survivor with 108 test files took 55 s on the daemon. `--test-command` runs one mutant at a time. With the 7 paired test files, each mutant took about 5 s. With the wide set `--test test/models` (108 files, 685 tests), the same app took about 30 s for each mutant on average and 59 s at most, measured with a fresh load of the app for each mutant. A run with only the two macro operators lists each method under "No mutants". That is true and expected. Those operators do not change a method.
6. **Not mutated.** The body of a scope's lambda or a callback's block (#656). A macro that is not on the list, such as `delegate`, `enum` or `normalizes` (#657). A listed macro inside `with_options`, a condition or `class << self` (#658). So an empty result can mean "not found", not "tested".
7. **`--only` needs quotes.** A macro name has parentheses, so quote it for the shell: `--only 'Card.has_many(:entropies)'`. To hide an equivalent macro mutant, see [Suppressing equivalent mutants](https://github.com/davidteren/mutineer/blob/main/docs/equivalent-skips.md).

## For AI agents & pipelines

Use versioned JSON, structured exit codes, and runs scoped to changed lines.
[Mutant ids](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids) survive unrelated edits.

<a id="mutant-ids"></a><a id="suppressing-equivalent-mutants"></a><a id="apps-on-ruby--34"></a>
Mutant ids and equivalent-mutant suppression moved to [Reading results](https://github.com/davidteren/mutineer/blob/main/docs/results.md). Apps on Ruby < 3.4 moved to [Rails setup](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#apps-on-ruby--34).

| Resource | Links and use |
|---|---|
| AI agents & CI recipes | [rendered](https://davidteren.github.io/mutineer/agentic-coding.html) · [source](https://davidteren.github.io/mutineer/agentic-coding.md): agent loops, CI gates, avoiding equivalent-mutant loops |
| JSON schema reference | [rendered](https://davidteren.github.io/mutineer/json-schema.html) · [source](https://davidteren.github.io/mutineer/json-schema.md): `--format json` schema and versioning |
| Ruby API (YARD) | [https://davidteren.github.io/mutineer/api/](https://davidteren.github.io/mutineer/api/): shipped classes |
| Agent skill | [`skills/mutineer/SKILL.md`](https://github.com/davidteren/mutineer/blob/main/skills/mutineer/SKILL.md): installation, agent loop, exit codes |

Install the skill with either command:

- `gh skill install davidteren/mutineer mutineer`
- `npx skills add davidteren/mutineer --skill mutineer`

**Mutineer 1.8.0 and later** bundle the skill and offer
[ Rails Hyperdrive](https://github.com/rails-hyperdrive/rails-hyperdrive) companion installation.
For Rails apps bundling Mutineer, `bin/rails hyperdrive:init` installs it to `.claude/skills/mutineer/SKILL.md`.

## License

MIT. See [LICENSE](https://github.com/davidteren/mutineer/blob/main/LICENSE).
