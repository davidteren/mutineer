# Stability contract

This file says what a Mutineer release promises not to break.
Mutineer uses Semantic Versioning.
A breaking change waits for the next major version.
The contract table is the unreleased 2.0 contract.
Published 1.8.0 reports `summary.id_format` `2`.
The latest published version is on [RubyGems](https://rubygems.org/gems/mutineer).

## What SemVer covers

| Contract | Version field today | A minor release keeps |
| --- | --- | --- |
| Commands | `run`, `init`, `triage`, `migrate`, `matrix merge`, `config` | the command and its meaning |
| CLI flags | the flags in `mutineer --help` | the flag and its meaning |
| Exit codes | `0`, `1`, `2`, and `3` | which result uses which code |
| JSON schema | `schema_version` `2.0` (1.8.2 reports `1.9`; 1.9.0 reports `1.10`; 1.10.0 reports `1.11`; 1.11.0 reports `1.12`; 1.12.0 reports `1.13`; 1.13.0 reports `1.14`) | existing keys and their meaning |
| Mutant ids | `summary.id_format` `3` (published 1.8.0 reports `2`) | the same id for the same mutant |
| Config keys | the `.mutineer.yml` keys below | the key and what a value means |
| Action inputs | the `action.yml` inputs below | the input and its meaning |
| Environment variable for tests | `MUTINEER_WORKER` | the name, and a value, read when a test runs, that is a number from 0 and is different for each worker of one run that is active at the same time |

A minor release may add a command, a flag, a key, an input, or a JSON key.
It does not remove one or change what an existing one means.
A fix to how Mutineer names a method can change the ids of mutants in that
method, and of a method with the same name in the same file.
The CHANGELOG names each such fix.
From 2.0, a declined swap keeps its number.
When an operator starts or stops declining a swap, no other id changes (#508).
When an operator starts to mutate a new kind of code, or changes the order of its visit,
the ids of later mutants of the same operator and code in that method can change.
That remaining limit is #676.
The CHANGELOG of the release that moves those ids names them.
The JSON rules are in [docs/json-schema.md](docs/json-schema.md).
The JSON `schema_version` is not the gem version.
Each number moves on its own.

The unreleased report uses JSON schema `2.0` because `baseline.fixed_survivors`
now excludes undecided survivors. Consumers must support the new schema major.
A saved 1.x report is not a valid baseline.
From 1.3.0 its ids are format 2.
A report from before 1.3.0 uses the pre-path id and has no `summary.id_format`.
Run `mutineer migrate` on the last 1.x release for that older id before 2.0.
Reports written with
`--since` remain invalid as baselines and exit 2. The `integration/v2.0`
branch already holds some of the planned gem `2.0` changes below; no 1.x
release has them. Published gem `1.7.0` reports schema `1.8`.

### Exit codes

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | No gate failed and no run failure. Score ≥ threshold (or no gate) **and** no baseline regression, **and** no incomplete run under an active `--threshold` or `--baseline` gate. With no gate, an incomplete run exits 0 and warns on stderr. |
| `1` | The tests are too weak: score below `--threshold`, OR a `--baseline` regression (a new survivor, or a score drop on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists). Also: `mutineer migrate` left an `ignore:` entry it could not map. |
| `2` | Usage or config error, including a mistyped flag, a bad path that Mutineer finds before the run starts, a missing `--boot` or `require:` file that the run needs, an unreadable baseline, one whose `summary.id_format` is not 3, or one that a `--since`, `--only` or fail-fast run wrote, a `mutineer triage` report whose `summary.id_format` is not 3, `--baseline` with `--fail-fast` or `fail_fast: true`, an unknown operator or config key in `.mutineer.yml`, a bad `ignore:` value or entry, or a config file that is not a YAML mapping. |
| `3` | The run is not trustworthy: a red unmutated suite, a source it cannot read, a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them), a daemon or worker database failure, a `--capture-only` run that cannot build or save its map, another run that owns the files, a failure to filter stdout and stderr, a system or argument error in the middle of a run (such as a report folder that is gone or a `--test-command` program that cannot be started), an unexpected error, an empty run without `--allow-empty` (a `--since` run whose sources hold mutants but whose changes hold none passes), or an incomplete run under `--threshold` or `--baseline`: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Also: `mutineer migrate` could not read a source. |
<!-- /contract:exit-codes -->

Exit 1 has two meanings. For `mutineer run` it means that the tests are too weak for the gate. For `mutineer migrate` it means that an `ignore:` entry stays in the file: it matched no mutant, or it has a reason and now matches several mutants.

Exit code 3 is new in 2.0. 1.x has no exit 3.

### Config keys

These keys are accepted in `.mutineer.yml` in 1.10.0:

`operators`, `jobs`, `threshold`, `only`, `require`, `boot`, `rails`, `since`,
`framework`, `verbose`, `ignore`, `baseline`, `fail_fast`, `matrix`,
`test_command`, `daemon`, `timeout`, `capture_timeout`, `cache_dir`,
`allow_empty`, `since_paired_tests`, `shared_databases`, `tests`, `load_path`.

`since_paired_tests` is new in 1.10.0. In 1.x it is off by default. From 2.0, a `--since` run with no `--threshold` and no `--baseline` narrows unless the key is `false`. An older version warns that the key is unknown and ignores it.

`load_path` is new in 1.10.0.
Its flag is `--load-path DIR`, with the short form `-I DIR`.
From 1.11.0, a `--test-command` run gets the directories in `RUBYLIB`. 1.10.0 ignored the key in that run, with a warning.
An older version warns that the key is unknown and ignores it.
An abbreviated flag is not part of this contract: a new flag can make a prefix ambiguous.
`--load-path` made `--l` and `-l` ambiguous in 1.10.0; before, they meant `--list-operators`.
`--capture-only` made `--cap` to `--capture-` ambiguous in 1.13.0; before, they meant `--capture-timeout`.

`shared_databases` is new in 1.8.0.
It is a file key with no flag.
Parallel workers with it need Rails 7.1 or later.
On Rails 7.0, every parallel mutant scores `error`.
Listing the primary database exits 2.
From 2.0, a parallel `--rails --daemon` worker also scores a mutant `error` when its tests used any other database through Active Record than the worker's copy (#337). A pool counts as used when it ran SQL during the tests, or is still connected after them. A SQLite database in memory is private to each process and does not count.

`tests` is new in 1.9.0. An older version warns that the key is unknown and ignores it.

`allow_empty` is new in 1.7.0.
An `ignore:` entry can be a mapping with an `id` and an optional `reason` from 1.7.0.
An older version does not ignore the mutant a mapping names, and it does not warn.

`format`, `strategy`, `output`, `baseline_epsilon`, `dry_run`,
`coverage_from`, and `capture_only` are flags only.
They are not config keys.

`--capture-only` is new in 1.13.0.
It has no `.mutineer.yml` key.
It saves the coverage map, runs no mutant, and writes no report.
It ignores `--since` and captures every source.
On success it prints `[mutineer] coverage map saved to <cache_dir>/coverage.json. No mutant ran.` on stderr and exits 0.
It exits 3 when the capture of a test file fails (a load error, a timeout or a crash), because the map would lack the lines that file covers. It then deletes the map it saved.
A failed clean check or a map that cannot be built or saved exits 3, and a usage error exits 2.
1.13.0 to 1.15.0 exit 1 for these failures, and 2 for a usage error.
An older version exits 2 with `invalid option`.

`--coverage-from FILE` is new in 1.7.0.
It has no `.mutineer.yml` key.
When the capture in FILE cannot be reused, the run exits 2.
That covers a capture that does not fit this run, a malformed file, and a file
that cannot be read.

### Action inputs

These inputs exist on the GitHub Action in 1.8.0:

`sources`, `test`, `since`, `threshold`, `baseline`, `baseline-epsilon`,
`operators`, `framework`, `strategy`, `jobs`, `rails`, `format`, `output`,
`extra-args`, `working-directory`, `use-bundler`, `version`.

The `@v2` Action runs only mutineer 2.x: 2.0.0 or later, and below 3.0. A
prerelease counts as its release, so 2.0.0.rc1 runs and 3.0.0.rc1 stops.
Without `use-bundler`, a blank `version` input installs the newest 2.x gem.
With `use-bundler: true`, the Gemfile picks the gem and `version` is not used.
A 1.x gem, from the `version` input or from the Gemfile with `use-bundler`,
stops the step with exit 2, and the error names the `@v1` Action to use.
A gem from 3.0 also stops the step with exit 2 (issue #568).
On a self-hosted runner, the Action pins the newest installed 2.x gem that
fits `version` (issue #693). When it cannot pin, the plain command runs the
newest installed gem, and the same check applies to that gem. If that gem is
outside 2.x, the step stops: uninstall it from the runner, or set
`use-bundler: true` with a Gemfile that pins a 2.x gem.
When the Action cannot read the gem version, the step stops with exit 2.
With an `output`, the Action asks `mutineer config` for the paths that it
checks. When that command fails, the step stops with exit 2.

From 1.9.0, the --test flag accepts a directory or a quoted glob.
The Action test input accepts a directory or a glob. In 2.0 the CLI expands a glob at every level.
In 2.0 the Action passes each word of `sources`, `test` and `extra-args` to the CLI as typed (#406, #644), and the CLI expands a source glob too.

### Macro subject names

A class-body macro is named with its class, a dot, the macro and its first argument only when that argument is a symbol literal: `validates :name, :email, presence: true` is `Card.validates(:name)` (#397). A non-symbol first argument is omitted, so `scope "active", -> { ... }` is named `Card.scope()`.
Two calls with one name in one file share one count of occurrences, in source order. A new call above another changes the id of a later mutant only when the two calls share mutated text: the same whole call for `macro_removal`, one same option for `macro_option_removal` (#833).
The id of a `macro_removal` mutant holds the text of the whole call, with its block. An edit inside a scope lambda or a callback block changes that id.
Which backends run the macro operators is not frozen in 2.0: in 2.0 `--test-command` and `--daemon --strategy full_reload` (Minitest) run them, and a minor release can let more backends run them.
Known limit (#683): under `full_reload`, a test that holds the class from before the reload runs the original macros. When that test calls no method the source defines, the stale-reach map does not drop it, and the macro mutant can survive with no warning. The limit is accepted for 2.0.

## 2.0 changes

Each item below is a planned break.
It is not the behaviour of 1.8.0.
Each item says whether a 1.x release warns about it, and names that release.
Where it prints no warning, the item says documented only.
The upgrade steps are in the [CHANGELOG](CHANGELOG.md), "Upgrade from 1.x".
Issue #284 is the gate for the 2.0 release.

- **Strict operator names and config keys.** 1.8.0 warns.
  Today an unknown operator name warns and is skipped.
  An unknown config key warns and is ignored.
  The warning names the closest valid name.
  A `.mutineer.yml` warning says that 2.0 makes it an error.
  In 2.0 both become errors (exit 2). Built on `integration/v2.0`.
  So do a bad `ignore:` value or entry (not a list, not an id or a mapping, a mapping with no id, another key, or a reason that is not text) and a config file that is not a YAML mapping. 1.x warned about that last one. 1.15.0 adds the 2.0 phrase to its warning.
  When `--operators` replaces the file's list, an unknown name in the file list still only warns.
  An unknown operator in a `# mutineer:disable-line` comment still warns: the mutant then runs, so the mistake shows as a survivor.
- **Empty full scans fail.** 1.8.0 warns.
  Today a full scan with zero mutants exits 0 and warns on stderr.
  In 2.0 that run fails.
  Pass `--allow-empty` (or `allow_empty: true`) when an empty run is expected.
  It stops the warning in 1.8.0 and keeps the run a success in 2.0.
  In 2.0 an empty run exits 3. Built on `integration/v2.0`.
  A `--since` run whose sources hold mutants and whose changes hold none stays a success.
  A `--since` run whose sources hold no mutant fails.
  A run whose mutants are all in sources with no paired test exits 3, also under `--since`, where only the changed lines count.
  1.15.0 warns when each mutant is in a source with no paired test and `--allow-empty` is not set.
- **Exit code 3.** Documented only, except for the 1.15.0 warning in the item above.
  1.x has no exit 3.
  In 2.0 an untrustworthy run exits 3. Built on `integration/v2.0`.
  Exit 1 stays the code for tests that are too weak.
  The exit-code table above is the 2.0 rule.
  An ungated run (no `--threshold`, no `--baseline`) with many no-verdict mutants exits 0 and warns on stderr.
  `mutineer migrate`: a source it cannot read exits 3. An entry it cannot map still exits 1.
- **Old ids stop matching.** 1.8.0 warns.
  An old `ignore:` entry that matches a mutant warns that it uses the old id format, which did not include the file path.
  An old baseline whose ids match this run warns that the baseline uses the old id format.
  In 2.0 those old ids stop matching. Every 1.x id is an old id in 2.0 (see the next item). Built on `integration/v2.0`.
  No old id matches, bare or in an `ignore:` mapping. The run prints one stderr line for every such entry that equals the old id of a mutant in the run.
  A baseline with no `summary.id_format`, or whose `summary.id_format` is not 3, exits 2.
  `summary.legacy_id_matches` leaves the JSON report.
  Run `mutineer migrate` to rewrite format-2 `ignore:` entries.
  For an id written before 1.3.0, run `mutineer migrate` on the last 1.x release first.
  Regenerate a baseline with `--format json`.
- **Every mutant id changes (id format 3).** Documented only.
  The CHANGELOG entries of #460, #506 and #550 name the id shift that this ends.
  In 2.0 the id hash holds the format number, and a declined swap keeps its number (#508).
  A 1.x `ignore:` entry matches nothing.
  `mutineer run` prints one stderr line for every format-2 entry in the run.
  `mutineer migrate` rewrites those entries.
  For an id written before 1.3.0, run `mutineer migrate` on the last 1.x release first.
  A 1.x report used as `--baseline` exits 2, including a report with no `summary.id_format`.
  Generate a new baseline.
  Built on `integration/v2.0`.
- **`mutineer triage` refuses a 1.x report.** Documented only.
  The `ignore:` entries that it printed from such a report match nothing in 2.0.
  In 2.0 a report whose `summary.id_format` is not `3` exits 2, and the error names the command for a new report.
- **JSON `schema_version` 2.0.** Documented only.
  No run warns about this bump.
  The schema page already says a breaking change bumps the major version.
  1.8.2 reports `schema_version` `1.9`; 1.9.0 adds `killed[]` and dry-run JSON as `1.10`; 1.10.0 adds report keys as `1.11`; 1.11.0 adds `summary.tests_narrowed` as `1.12`; 1.12.0 adds the merged kill matrix of `mutineer matrix merge` as `1.13`; 1.13.0 adds `summary.narrowed_clean_failed` as `1.14`.
  In 2.0 `matrix merge` reads 2.x reports only: a 1.x report exits 2.
- **`--baseline` fails an incomplete run.** Documented only.
  In 1.x a `--baseline` run with no `--threshold` exits 0 when most mutants errored.
  In 2.0 it exits 3.
- **The `--baseline` score-drop check uses the exact counts.** Documented only.
  In 1.x it compares the scores rounded to one decimal.
  In 2.0 it compares `killed / (killed + survived)` from both reports, so an exit code can change either way.
  A stored report with no integer counts is still compared on its rounded score.
- **`--baseline` treats a dropped repeat as the same mutant.** Documented only.
  Two operators can make the same edit. One copy runs, and the report lists the other id in `copies`.
  In 1.x, a change of the operator list can change which copy runs. The stored id then reads as fixed, and the copy that runs reads as a new survivor (exit 1).
  In 2.0 both ids name one mutant, so that survivor is not fixed and not new. The run can still exit 1 for another reason, for example a new survivor from an operator that the list now has.
- **`--baseline` refuses `--fail-fast`.** 1.15.0 warns.
  In 1.x a `--baseline` run under `--fail-fast` stops at the first survivor. It can exit 0 with a new survivor that it did not reach.
  In 2.0 that run exits 2 before it starts, also with `--dry-run`.
  Pass `--no-fail-fast` in the job that uses the baseline.
- **`--baseline` refuses a report from a partial run.** Documented only.
  In 1.x a report that a `--fail-fast` or `--only` run wrote is accepted as a baseline. Each survivor that it left out reads as new.
  In 2.0 the run exits 2 before it starts. The report marks such a run with `summary.partial`.
  Make the baseline with `--no-since` and `--no-fail-fast`, and with no `--only` flag and no `only:` key.
- **`--baseline` skips the score check under `--only`.** Documented only.
  In 1.x a `--baseline` run under `--only` compares the score of the selected method with the score of the full baseline.
  In 2.0 that check is skipped, and `baseline.score_comparable` is false. A new survivor still exits 1.
- **`--baseline` skips the score check when the run has other operators than the baseline, or does not select all of its sources.** Documented only.
  In 1.x such a run compares two scores over different mutants, so it can exit 1 with no weaker test.
  In 2.0 that check is skipped, `baseline.score_comparable` is false, and `baseline.selection_gap` gives the cause. A new survivor still exits 1.
  A deleted source file of the project, a source file whose paired test file is gone, and a source file that only the new run has do not skip the check.
- **The Action checks that a baseline run reports its completeness.** Documented only.
  In 2.0 a JSON report with a baseline and no boolean `baseline.incomplete` exits 2.
- **The Action major follows the gem major.** 1.12.0 stops.
  From 1.12.0, the `@v1` Action runs only mutineer 1.x. A 2.x gem stops the step with exit 2 (#633).
  In 2.0 the `@v2` Action installs the newest 2.x gem when `version` is blank, and a gem below 2.0.0 or from 3.0 stops the step with exit 2 (#633, #568). A 2.0.0 prerelease passes, and a 3.0.0 prerelease stops. A gem version that the Action cannot read stops the step with exit 2. With an `output`, a failed `mutineer config` also stops it with exit 2. Built on `integration/v2.0`.
- **`--strategy` accepts `full_reload`.** The default daemon strategy stays `reload`. `full_reload` is opt-in, daemon and Minitest only, and reloads the Rails app for each mutant. No config-file key changes.
- **`--strategy` no longer accepts `7a` and `7b`.** Documented only.
  They were other names for `reload` and `redefine`.
  2.0 stops with exit 2 and lists the valid names.
- **Parallel `--rails` by default, with the `reload` strategy.** 1.8.0 warns. Built on `integration/v2.0`.
  In 1.x `--rails` without `--daemon` is serial and uses `redefine`, and a Minitest `--rails` run with no `daemon` value prints a notice.
  In 2.0 a Minitest `--rails` run with no `daemon` value uses the daemon, `reload`, and one worker per processor.
  It stays in-process (`redefine` unless a strategy is written, one worker) for `--no-daemon` or `daemon: false`, RSpec tests with no written daemon, `--matrix`, `--coverage-from`, a written `--strategy redefine` with no written daemon, and `--dry-run` (a Rails dry-run with `--strategy full_reload` still uses the daemon path).
  A written `--daemon` or `daemon: true` is applied first, for Minitest and for RSpec: it keeps the daemon, forces `reload` when the strategy was `redefine`, and keeps the requested `jobs` value (effective workers may still be one under database constraints or `--fail-fast`). `--matrix --daemon` exits 2. A written `--daemon` or `daemon: true` with `--coverage-from` does not stop: the run uses the daemon and warns that `--coverage-from` has no effect.
  One daemon worker: an app with a database no worker copies runs one worker and stays on the daemon.
  So does an app with no ActiveRecord under the default daemon, and the run says so. A written `--daemon` keeps its worker count there and warns.
  The one-worker fallback: when Mutineer refuses to set up worker databases (SQLite in memory, a SQLite pool or config class the workers cannot copy, an adapter or MySQL version it cannot copy, a missing client library, a bad database URL, a missing permission, a lost connection, or a template database that another session uses), the default daemon prints one warning and runs one daemon worker on the test database itself; a written `--daemon` exits 3. Known limit: the fallback worker takes no run lock. When the session that uses the template is another Mutineer run, both runs use the test database at the same time, as two in-process runs do (#641). Do not start two Mutineer runs on one test database at the same time. To make a run stop with exit 3 when the template is in use, pass `--daemon`.
  Stop: another run that holds the lock stops the run with exit 3, and the run never falls back.
  A written `--timeout` or `timeout:` also sets the daemon limit for each mutant (#639). The daemon uses at least 60 seconds, so a lower value warns and gets 60. A macro mutant gets the larger of that limit and three times the capture time of its test files. In 1.x the daemon ignored `timeout`.
  The value of the floor and the factor for macro mutants are not frozen: a minor release can lower them (#832). `--test-command` ignores `--timeout` in 2.0 (#831), and that is not frozen either.
  1.15.0 warns when a run that 2.0 moves to the daemon has a written `timeout`.
  The JSON report names the path in `summary.backend` and `summary.strategy`.
  Some verdicts differ between `redefine` and `reload`, so a score can change (#284).
- **Provisioning failure moves from exit 1 to exit 3.** Documented only.
  1.8.0 does not warn about that move.
  In 1.x a daemon that fails to boot exits 1.
  A worker database that cannot be provisioned scores those mutants as `error`.
  With `--threshold`, that run can also exit 1.
  In 2.0 a provisioning failure exits 3. Built on `integration/v2.0`.
  A written `--daemon` exits 3. The default daemon takes the one-worker fallback for a refusal of `RailsWorkerDb`, and exits 3 for a held lock, for an unexpected error, and for a failure in a mutant fork.
  A worker database that cannot be set up in a mutant fork ends the run (exit 3). It no longer scores `error` mutants.
- **A failed `--capture-only` run and a failed clean check before the daemon fallback move from exit 1 to exit 3.** Documented only.
  1.13.0 to 1.15.0 do not warn about that move.
- **A system or argument error in the middle of a run moves from exit 2 to exit 3.** Documented only.
  1.x exits 2 for a system or argument error that reaches the command after the run started. 2.0 exits 3 (#631).
  A run with no mutant to run (such as an empty `--since` run) moves from exit 0 to exit 2 when Ruby cannot expand its `--cache-dir` or the `--coverage-from` path that it uses, or when `--test-command` has an unclosed quote.
  A source or `--test` path that Ruby cannot expand moves from exit 1 to exit 2.
  No 1.x release warns about these moves. Built on `integration/v2.0`.
- **A `load_path` entry that `--test-command` cannot use fails the run.** 1.11.0 warns.
  From 1.11.0, the run skips an entry that is not a directory, or that has the path separator in its path, and continues.
  In 2.0 it exits 2 (#581). Built on `integration/v2.0`.
  The run exits before the test command starts, also under `--dry-run`.
- **The Action passes a glob in `sources`, `test` and `extra-args` to the CLI.** Documented only.
  In 1.x bash expands it, and `**` matches one directory level.
  In 2.0 the CLI expands a `--test` pattern at every level and keeps files only, so a run can select more or fewer test files.
  It expands a source pattern at every level too and keeps `.rb` files only, so a run can have more mutants (#644). `**` does not enter a symlinked directory, so a run can also have fewer.
  A source pattern that matches no `.rb` file exits 2. In the 1.x CLI, `run` skips such a pattern beside a good source and goes on.
  A `--test` pattern that matches a directory prints a warning that names up to three such directories (#648).
  Each word of `extra-args` reaches the CLI as typed. Built on `integration/v2.0`.
- **`since_paired_tests` is on by default.** 1.15.0 warns.
  In 1.x a `--since` run uses every paired test.
  In 2.0 a `--since` run with no `--threshold` above 0 and no `--baseline` uses only the tests paired with the sources that have a mutant on a changed line.
  A mutant that only another test kills then shows as `survived` or `no_coverage`: 4 of 44 kills on the Fizzy sample (#553).
  A run keeps the full test list with `--test`, with `--test-command`, or with a `--coverage-from` capture that it reuses.
  Pass `--no-since-paired-tests` (or `since_paired_tests: false`) to keep the 1.x run.
  A narrowed run keeps its coverage map in `<cache_dir>/since/`. Built on `integration/v2.0`.
- **Parallel workers check every database their tests used.** Documented only.
  In 1.x a parallel `--rails --daemon` worker checks only the databases in `shared_databases`.
  A connection that is not in `config/database.yml`, or a second class on the primary database, can then give a false verdict.
  In 2.0 such a connection, registered when the app has booted, gives one worker with a warning.
  The same connection first used in a test scores that mutant `error` (#337).
  With `--threshold`, that run can exit 3 where 1.x exited 0.
  A `--daemon --boot` run without `--rails` routes no database and runs no check, in 1.x and 2.0 (#625).
- **On a SQLite primary, each worker copies every SQLite database, and the run refuses a SQLite connection it cannot copy.** Documented only.
  In 1.x each worker copies only the primary, so an app with a second SQLite database runs one worker unless `shared_databases` lists it.
  In 2.0, on Rails 7.1 or later, each worker copies every SQLite file database in `config/database.yml` that `shared_databases` does not list, and the run lock covers each declared SQLite file (#332).
  On a SQLite primary, on any Rails version, an inline SQLite connection to a file, or a `file:` name for a file, registered at boot then stops a written `--daemon` run before any mutant; the default daemon takes the one-worker fallback.
  The same connection first opened in a test, and still registered when its tests end, scores that mutant `error`, also with one worker. A connection in memory is not refused, except a memory URI (`file::memory:`) on Rails 7.0.
  On a PostgreSQL or MySQL primary nothing changes here. Limits: #626.

## Release rhythm

There is no weekly release pull request.
A maintainer opens one by hand when they want a release.
Pushing a tag leaves the gem unpublished until a maintainer approves the publish.

## Release rhythm after 2.0

Patch releases ship when a fix needs them.
At most one minor release ships per month.
The owner still has to confirm that number.
