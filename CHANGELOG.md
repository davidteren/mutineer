# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/), and this project adheres to
[Semantic Versioning](https://semver.org/).

## [Unreleased]
### Upgrade from 1.x

1. On the last 1.x release, make each run free of the warnings that say
   "becomes an error in Mutineer 2.0": unknown config keys, unknown
   operators, bad `ignore:` entries, empty runs, `--baseline` with fail-fast
   (step 12), and a `.mutineer.yml` that is not a YAML mapping (1.14.0 and
   earlier print that last one without the phrase).
2. Do this before the new baseline. On 2.0, run `mutineer migrate --dry-run`
   and then `mutineer migrate`, with the sources and `--operators` of a full
   run. It rewrites each 1.x id in `ignore:` to its 2.0 id. Until then each
   such entry ignores nothing, and `mutineer run` warns. `migrate` exits 1
   and leaves an id that it cannot map: check the sources and `--operators`,
   and for an id written by a version older than 1.3.0, run `mutineer migrate`
   on the last 1.x release first (#678). `migrate` keeps the match that the
   last 1.x release made. An entry saved before a 1.x release that changed a
   decline rule (the CHANGELOG entries of #460, #506 and #550) can name a
   later swap of the same name in that method (#680): find the mutant of each
   rewritten id with `mutineer run <sources> --dry-run` and compare it with
   the entry's reason. For new `ignore:` entries, run `mutineer triage` on a
   report that 2.0 wrote: it refuses a 1.x report with exit 2.
3. Only after that migrate: make a new baseline with 2.0, and commit it in
   the pull request that moves to 2.0. Run it with no baseline: leave out
   `--baseline`, take the `baseline:` key out of `.mutineer.yml`, or leave
   the Action's `baseline` input empty for that run. Write it with
   `--no-since` and `--no-fail-fast`, with no `--only` flag and no `only:`
   key in `.mutineer.yml`: 2.0 refuses a report from a `--since`, `--only` or
   fail-fast run. A run that names the 1.x baseline exits 2. A baseline made before `migrate` records the mutants
   that the ignore list must hide.
4. Where an empty run is expected, pass `--allow-empty`. Action users pass
   `extra-args: --allow-empty`. A `@v1` workflow stays on mutineer 1.x
   (#633, fixed in 1.12.0). A workflow pinned to an older tag (v1.11.0 or
   earlier) or to such a commit SHA, with a blank `version` and no
   `use-bundler`, still installs the newest gem: set `version`, or move to
   `@v2`. 2.0 needs `@v2`. With `use-bundler: true`, your Gemfile picks the
   version. A run whose mutants are all in sources with no paired test also
   exits 3; under `--since`, only the mutants on changed lines count. 1.15.0
   is the first version whose warning says that this case fails in 2.0.
5. In CI scripts, handle exit 3. It means the run is not trustworthy. For
   `mutineer run`, exit 1 now means only that the tests are too weak. An
   error in the middle of a run (a full disk, a removed folder) also exits 3 now, not 2 (#631).
6. A worker database that cannot be set up stops the run with exit 3. It no
   longer scores `error` mutants.
7. Gone: `summary.legacy_id_matches` in the JSON report, and the old-id
   annotation of the Action.
8. A Minitest `--rails` run now uses the daemon. Pass `--no-daemon` (or
   `daemon: false`) to keep the 1.x path. A `--timeout` or `timeout:` value
   now also sets the daemon limit for each mutant. The daemon uses at least
   60 seconds, so a lower value warns on each run: set 60 or more, or remove
   it. A value above 60 makes a hung mutant cost at least that many seconds.
   The daemon uses
   `reload`, so some verdicts and the score can change. `summary.backend` in
   the JSON report says which path ran. If a job uses `--baseline`, record a
   new baseline with the 2.0 default, or pass `--no-daemon` to keep the old
   one: a baseline from the in-process path can show new survivors on the
   daemon with no code change. A test database role that may not create
   databases still gets a working run: one daemon worker on the test database
   itself, with a warning that names the grant (for PostgreSQL,
   `ALTER ROLE <role> CREATEDB`) that gives each worker its own copy.
   Parallel workers share Redis, a search server and files. Mutineer does not
   check them (#616): use `MUTINEER_WORKER` to separate the workers.
9. With `--test-command`, each `load_path` entry must be a directory with no
   `:` in its path, or the run exits 2. Fix a mistyped path, or pass `-I`
   inside the test command for a path `RUBYLIB` cannot hold.
10. Action users: the CLI now expands a glob in `sources` and in `test`. `**`
    matches every directory level. A relative pattern is read from
    `working-directory`.
    For `sources`, `lib/*.rb` selects the same files as before, except that
    the run leaves out a file of the `test` list. `lib/**/*.rb` now matches every level, but does
    not enter a symlinked directory: pass that directory as its own source.
    The run can then have more or fewer mutants,
    and a `threshold` or `baseline` check can change. A pattern that matches
    no `.rb` file stops the run with exit 2. Test files below the pattern can
    be left out: the run counts them on a `folder sources: left out` line.
    For `test`, a pattern that matches a directory no longer runs the tests
    in it (the run warns and names up to three such directories).
    Check both counts on stderr (`[mutineer] source pattern <pattern>: N .rb
    files` and `[mutineer] --test <glob>: N test files`; a count of 1 says `file`), and
    pass a directory or a narrower pattern when one is wrong.
11. A `--since` run with no `--threshold` above 0 and no `--baseline` now runs only
    the tests paired with the changed sources. A mutant that only another
    test kills can show as `survived` or `no_coverage`. Pass
    `--no-since-paired-tests` (or `since_paired_tests: false`) to run every
    test, as 1.x did.
12. A job that uses `--baseline` must not use fail-fast. Search
    `.mutineer.yml` for `fail_fast: true`, and search the CI scripts and the
    Action's `extra-args` for `--fail-fast`. Add `--no-fail-fast` to the job,
    or remove `--fail-fast` from it. The run exits 2 otherwise. A project
    with `baseline:` in `.mutineer.yml` cannot run `--fail-fast` at all: move
    the baseline to the `--baseline` flag of the gate job.
13. A job that uses `--baseline` with `--only` no longer fails on a score
    drop. Remove `--only` from the job if it must check the score. The same
    holds for a job with other operators than the baseline run, or one that
    does not select a source file of it that still exists: give it the sources and operators of
    the baseline run, or make a baseline for the job's own selection.
14. A job that runs `mutineer matrix merge` must make each report with
    Mutineer 2.x. `matrix merge` refuses a report from 1.x with exit 2.
15. A workflow on `@v2` stops with exit 2 when its gem is from 3.0. Keep the
    `version` input empty or on 2.x. With `use-bundler: true`, pin a 2.x gem in
    the Gemfile. The step also stops with exit 2 when the Action cannot read
    the gem version, and when an `output` is set and `mutineer config` fails:
    fix the error that the log shows.
16. If a script, a CI job or the Action input `strategy` uses `7a` or `7b`,
    write `reload` for `7a` and `redefine` for `7b`. The old names stop the
    run with exit 2.

### Added

- A source of `mutineer run` and `mutineer migrate` can be a quoted glob, such
  as `'lib/**/*.rb'`. `**` matches every directory level. A pattern keeps only
  `.rb` files, and in `run` it follows the folder source rules for test files.
  Stderr prints how many files each pattern matched. A pattern that matches no
  `.rb` file exits 2. Before, `run` exited 2 for a pattern alone, and skipped a
  pattern beside a good source with a `skipping` line. `migrate` exited 3. (#644)
- **`MUTINEER_WORKER` (#616).** Each process that runs tests has its worker
  number in this environment variable, from 0. Use it to give each parallel
  worker its own Redis namespace or folder. See `docs/rails-setup.md`.
- **`--strategy full_reload` for a Rails daemon run (#389, #479).** Opt-in.
  The default stays `reload`. It needs `--daemon` and Minitest, and an app
  on MRI Ruby 3.2 or later that can reload. Each daemon boots with class
  reloading on, and each fork reloads the app and loads every class before
  the tests, so a class body runs once. Five of the six callback cases in
  #479 then get the verdict of a fresh process. The sixth, a value a
  validator reads while the class loads, stays `ran_at_load`. A source the
  reloading autoloader does not manage is `unplaceable`. A test that calls
  a named class kept from boot gets no credit for that file. A class with no
  name from before the reload is treated the same. The run says so. A test
  that runs old code only through a stored block gets no such line, and its
  mutants can be `no_coverage`: set that reference in `config.to_prepare`, or
  run without `--strategy full_reload` to compare (#668). A test that calls a
  source's method on a module with no name that the reload does not build again
  (a gem or boot code made it) loses real credit for the whole file, and it does
  not run for the file's macro mutants, so one can be a false `survived`: compare
  the same way.
  On Fizzy the reload adds about 0.5 seconds to each fork, and each
  coverage capture reloads once. A line the reload runs again still has no
  verdict. A method or a class-body macro behind a guard the reload does not
  re-run stays `unplaceable`. A def in a builder block that `reload` keeps, such as
  `TooLoud = Class.new(StandardError) do` with an `alias_method` in it, runs.
  A mutant in a constant `||=` inside a stored lambda is an `error` when the
  constant is already set after the reload (#655). There is no in-process mode, no RSpec, and no lazy-load
  mode. A second database role, such as `reading:`, keeps the shared
  database. See `docs/rails-setup.md`.

- **Macro mutants on `--test-command` (#397).** Two Tier-3 operators,
  `macro_removal` and `macro_option_removal`, remove a class-body macro
  (`has_many`, `validates`, `scope`, a callback and others) or one of its
  keyword options. They are off by default. In 2.0 they run with
  `--test-command`, and with `--daemon --strategy full_reload` on Minitest (below).
  Every other backend exits 2 and names both, and a
  minor release can let more backends run them. `macro_option_removal`
  declines an option that Rails needs while the file loads, including a
  dependent key beside a remaining keyword splat, and `multiline:` beside an
  anchored regexp (`^` or `$` outside a character class). `macro_removal`
  declines an association that `accepts_nested_attributes_for` names
  (implicit or `self.`), and a callback that a matching `skip_` /
  `skip_callback` names on the same event and kind; a skip with
  `raise: false` does not count. A macro subject is named with its call,
  such as `Card.has_many(:entropies)` or `Card.before_save()`, in the JSON
  `subject` field and in `--only`; it is not a method name, so do not split
  it as `Class.method`. A new macro call does not change the ids of the later
  calls with the same name, unless it is the same call or holds the same
  option (#833). Only the test files of the run judge a macro mutant,
  so pass a wide `--test`. On the daemon, that run drops a failed capture and
  a test that reached the source through a class from before the reload.
  `--test-command` keeps `BUNDLE_WITH` so optional
  Gemfile groups still activate. If the clean run fails with
  `Gem::LoadError` for `uri`, your Mutineer has issue #611: no setting of
  Mutineer avoids it, so update to a release with its fix. Limits: #656
  (scope and callback bodies), #657 (macros not on the list), #658
  (`with_options`, conditions, `class << self`), #659 (share of load-error
  mutants), #660 (no flag turns `rails` off), #833 (calls with one name
  that hold the same call or the same option share one count).

- **Macro mutants on the full-reload daemon (#397).** `--daemon --strategy full_reload`
  (Minitest) accepts `macro_removal` and `macro_option_removal`. Each macro mutant runs
  the test files of the run except a failed capture and a test that reached the
  source through a class from before the reload, because a class-body line runs at load and the
  reload clears that coverage. The combined clean check then covers each test
  file of a run that has a macro job. `strategy` has no `.mutineer.yml` key, so the command needs
  `--strategy full_reload`. A run that names the operators and omits the flag
  exits 2. On one Rails app, a survivor with 108 test files took 55 s.
  A test that holds the class from before the reload, and that calls no method
  the source defines, is not in that dropped set and can miss the mutant
  (#683, the macro form of #668). A cheaper selection that still matches a
  fresh process is #684. See `docs/rails-setup.md`.

- **`summary.backend` and `summary.strategy` in the JSON report (#245).**
  They name the path that made the verdicts: `daemon`, `in_process` or
  `test_command`, and `reload`, `redefine` or `full_reload`. The human and HTML reports
  print one `Backend:` row. A `--baseline` run whose baseline was recorded
  with the other strategy says so on stderr; its exit code does not change.
  Schema `2.0`.
- **The HTML report shows the baseline comparison (#343).** With
  `--baseline`, `--format html` adds a "Baseline comparison" section with
  the same lines as the human report, including the verdict. A run could exit
  1 on a regression before with no word about it in the HTML file. Without
  `--baseline` the HTML report does not change.
- **`baseline.incomplete` and `baseline.unverified_survivors[]` in the JSON
  report (#283).** `incomplete` says the run fails the completeness rule;
  each `unverified_survivors[]` entry is a baseline survivor this run did not
  decide, with its current `status`. Schema `2.0`.
- **`summary.ran_at_load_tested` and `ran_at_load[].tested` (#286).** They
  count and mark the `ran_at_load` mutants that survived their tests first: a
  survivor on a line that ran at load, and a survivor in a block whose call
  ran at load (#493). Such a mutant can hide a test gap. The human and HTML
  reports show the count, and the Action step summary adds a line when it is
  above 0. The score and the exit code do not change.
  Schema `2.0`.
- **`--test-command` gets the `load_path` directories in `RUBYLIB` (#535).**
  `load_path:` in `.mutineer.yml` and `--load-path DIR` (`-I DIR`) now apply to a `--test-command` run.
  Mutineer sets `RUBYLIB` for the command to those directories, for the clean run and every mutant run.
  It still clears the tool's and your own `RUBYOPT` and `RUBYLIB`, as before (#100).
  1.10.0 ignored the setting there and printed `... has no effect with --test-command`; that warning is gone.
  If you use `load_path` for `--daemon` runs and also run `--test-command`, the command now gets those directories too.
  An entry that `--test-command` cannot use (not a directory, or a path with the path separator in it) is skipped with a warning, and the run goes on. Mutineer 2.0 exits 2 there (#581).
  When the clean run cannot load a file, the smoke error now names the file first, then the generic hint. With a `load_path`, or a `RUBYLIB` or `RUBYOPT -I` of yours, it also names the likely cause: a wrapper that unsets `RUBYLIB`, or a `RUBYLIB` or `RUBYOPT -I` of yours that the command does not get. A Ruby started in a container, or a wrapper that unsets `RUBYLIB`, does not get the directories (#580).

- **The JSON report marks a run that `since_paired_tests` narrowed (#552).**
  `summary.tests_narrowed` is `true` when `since_paired_tests` gave the run fewer test files than pairing found.
  A saved report can now tell a narrowed `--since` run from a full one, so a tool does not compare its score with a full run's.
  It is `false` in every other run, also when the setting is on and has no effect, and for `--test-command`. The dry-run document does not have it.
  `schema_version` is now `1.12`.
  That is the number 1.11.0 reports. 2.0 reports `2.0` and has this key.

### Changed

- **Breaking (Action): the v2 GitHub Action runs only mutineer 2.x (#633, #568, #811).**
  Without `use-bundler`, a blank `version` installs the newest 2.x gem
  (`~> 2.0`). A gem below 2.0.0, from the `version` input or from the Gemfile
  (with `use-bundler: true`), stops the step with exit 2 and an error that
  names `davidteren/mutineer@v1`. A gem from 3.0 stops with exit 2 too. A 2.0
  prerelease runs, and a 3.0 prerelease stops. On a self-hosted
  runner, the Action pins the newest installed 2.x gem that fits `version`
  (#693). When it cannot pin, the plain command runs the newest installed gem,
  and the same check applies to that gem. If that gem is outside 2.x, the
  step stops: uninstall it from the runner, or set `use-bundler: true` with a
  Gemfile that pins a 2.x gem. The step also stops with exit 2 when the Action
  cannot read the gem version, or when `mutineer config` fails for a run with
  an `output`. It shows the error that mutineer printed.
- **Breaking: `mutineer matrix merge` reads 2.x reports only (#690).**
  A 1.x report exits 2, because its mutant ids have another format. The message says to run that job again
  with Mutineer 2.x. `mutineer matrix merge --version` now prints the version and exits 0. It exited 1.
- **Breaking: `--timeout` and `timeout:` set the daemon limit for each mutant (#639).**
  In 1.x the daemon ignored them and used 60 seconds. Now the daemon uses the
  written value, and at least 60 seconds. A written value below 60 prints one
  warning. A macro mutant gets the larger of that limit and three times the
  capture time of its test files.
- **Breaking: the strategy names `7a` and `7b` are removed.** `--strategy 7a`,
  `--strategy 7b` and the same values of the Action input `strategy` now stop
  with exit 2. Write `reload` for `7a` and `redefine` for `7b`.
- **Docs name `--strategy full_reload` for a mutant in a block that a class macro of another file stored (#507).**
  A daemon run with that strategy builds the calling class again, so the mutant gets a verdict.
  A mutant on a line that runs only at load stays `ran_at_load` (#669).
- **Score change: a `tests:` map entry keeps a source's load-only lines in a standalone run (#467).**
  A mapped test now runs the mutants on those lines when a conventionally paired test is in the run, so a `ran_at_load` mutant can become `killed`.
  No score can fall. A cache of a run that holds a mapped test beside a convention test is captured again once.
  These mutants now run the mapped tests too, so such a run can take longer. A mutant that times out or
  errors in a mapped test is `timeout` or `error` and counts in `no_verdict`. A red mapped test now stops
  a run on a cache hit too, because the clean check runs it. When a conventionally paired test is in the
  run, a test that is neither paired nor mapped still does not judge the line; with no conventionally
  paired test, every selected test does. A run with `--test` still ignores the map.
- **Breaking: every mutant id changes (id format 3), and a declined swap keeps its number (#508).**
  The id hash starts with the format number, so no 2.0 id equals a 1.x id.
  A declined candidate keeps its occurrence, so a later mutant keeps its id
  when an operator starts or stops declining a swap. A 1.x `ignore:` entry
  matches nothing. `mutineer run` prints one line that names every such entry
  in the run. `mutineer migrate` rewrites each one. A 1.x report used as
  `--baseline` exits 2. Make a new baseline only after `migrate`. The steps
  are the Upgrade from 1.x list above.
- **Breaking: `--baseline` refuses `--fail-fast`, and skips the score check
  under `--only` (#570).** A fail-fast run stops at the first survivor. When
  the baseline already had that survivor, the run never reached a later new
  one, and `--baseline` exited 0. `--baseline` with `--fail-fast` or
  `fail_fast: true` now exits 2 before the run: pass `--no-fail-fast`. Under
  `--only` the run scores one method, so its score is no longer compared
  with the full baseline: `baseline.score_comparable` is false, the reports
  say that the score check was skipped, and a new survivor still exits 1.
- **Breaking: `--baseline` refuses a report from an `--only` or fail-fast run
  (#652).** Such a run can leave out survivors, and each one then read as new
  in the next run. The JSON report now has `summary.partial`, true for these
  runs, and a run with such a baseline exits 2 before it starts. Make the
  baseline with `--no-since` and `--no-fail-fast`, and with no `--only` flag and no
  `only:` key.
- **Breaking: `--baseline` skips the score check when the run covers less than
  the baseline (#651).** A run with other operators than the baseline run, or
  one that does not select a source file of it that still exists, has other
  mutants in its score. A lower score could then exit 1 with no weaker test. The score check is
  now skipped, and each report says why (`baseline.selection_gap`). A new
  survivor still exits 1. The JSON report now has `summary.sources` and
  `summary.operators`. A baseline without them is compared as before. A
  source whose paired test file is gone keeps the check, as in 1.x.
- **Breaking: a `load_path` entry that `--test-command` cannot use exits 2 (#581).**
  Such an entry is not a directory, cannot be resolved (such as
  `~nosuchuser/lib`), or has the path separator (`:` on Linux and macOS) in
  its path. 1.11 skipped it with a warning. The run now exits 2 before the
  test command starts, also under `--dry-run`: fix a mistyped path, or pass
  `-I` inside the test command for a path `RUBYLIB` cannot hold. A library
  call to `Mutineer::Runner.execute` with `test_command` raises
  `ArgumentError` that names those entries (#645).
- **Breaking (Action): a glob in `test` and `extra-args` reaches the CLI as typed (#406).**
  The `Run mutineer` step no longer lets bash expand a pattern. The CLI
  expands a `--test` glob, so `**` matches every directory level, and keeps
  files only: a pattern that matches a directory (`test/*`) no longer runs
  the tests in it. The run warns, names up to three such directories and counts the rest (#648). Another pattern in `extra-args` reaches the CLI
  as written.
- **Breaking (Action): a glob in `sources` reaches the CLI as typed (#644).**
  Bash no longer expands it at one level. The CLI expands it, so `**` matches
  every directory level, and keeps only `.rb` files. A source pattern in
  `extra-args` follows the same rules. `lib/*.rb` selects the same files as
  before, except that the run leaves out a file of the `test` list. `lib/**/*.rb` can select more files. It can also select
  fewer, because `**` does not enter a symlinked directory. So a run can have
  more or fewer mutants and another score. A pattern that matches no `.rb` file exits 2.
- **Breaking: `since_paired_tests` is on by default for a `--since` run with no `--threshold` above 0 and no `--baseline` (#553).**
  Not set, such a run uses only the tests paired with the sources that
  have a mutant on a changed line, and prints the narrowing line. A run
  with a `--threshold` above 0 or `--baseline` keeps every test, and the default
  prints no "has no effect" line. `true` also narrows a `--threshold` run;
  `false` (`--no-since-paired-tests`) keeps the 1.x run. On the Fizzy
  sample a narrowed run missed 4 of 44 kills. A narrowed run keeps its
  coverage map in `<cache_dir>/since/`, so the full-run map stays, and the
  human report adds a `Tests: narrowed` line. The Action sets no
  `threshold` by default, so a default pull-request run now narrows; a
  `threshold` above 0 or a `baseline` input keeps every test. Its summary adds a
  `Tests:` line when a run was narrowed.
- **Breaking: a Minitest `--rails` run uses the daemon by default (#245).**
  With no `daemon` value, it boots the app once, gives each worker its own
  test database, uses the `reload` strategy, and runs one worker per
  processor (`--jobs N` sets the count; `--jobs 1` is a serial daemon run).
  `--no-daemon` or `daemon: false`, RSpec tests with no written daemon,
  `--matrix`, `--coverage-from`, a written `--strategy redefine` with no written daemon,
  and `--dry-run` stay in-process: `redefine` unless a strategy is written,
  and one worker. A Rails dry-run with `--strategy full_reload` keeps the
  default daemon path so the preview matches a real run. A written
  `--daemon` or `daemon: true` wins, for Minitest and for RSpec: it keeps the daemon,
  forces `reload` when the strategy was `redefine`, and preserves the
  requested `jobs` value (effective workers may still be one under database
  constraints or `--fail-fast`). `--matrix --daemon` exits 2. A
  written `--jobs N` on an in-process run prints one warning. When the default
  daemon cannot set up worker databases because Mutineer refuses them (SQLite
  in memory, a SQLite pool or config class the workers cannot copy, an
  adapter or MySQL
  version it cannot copy, a PostgreSQL role
  without CREATEDB, a lost connection, a busy template database), the run
  prints one warning and runs one daemon worker on the test database itself; a written
  `--daemon` exits 3. Known limit: that worker takes no run lock, so a busy
  PostgreSQL template can put two runs on one test database (#641). A held
  run lock never falls back. An app with no
  ActiveRecord runs one worker on the default daemon (#640). A written
  `timeout:` also sets the daemon limit, at least 60 seconds (#639). Some verdicts differ between
  `redefine` and `reload`, so a score can change (#284). The 1.x notice
  "in Mutineer 2.0, --rails uses --daemon by default" is gone. A SQLite
  primary with no file now stops the daemon before coverage, `reload` needs
  a writable source directory (a read-only checkout needs `--no-daemon`), and the lock
  stop line names `Mutineer::RailsWorkerDb::RunLocked` instead of
  `RuntimeError`.
- **Breaking: an untrustworthy run exits 3 (#244).** For `mutineer run`,
  exit 1 now means only that the tests are too weak: a score
  below `--threshold`, or a `--baseline` regression. A red unmutated suite, a source it cannot read,
  a boot, source or `require:` file that fails to load, a daemon failure,
  another run that owns the files, a failure to filter stdout and stderr,
  an unexpected error, and an incomplete run under
  `--threshold` or `--baseline` exit 3. A run that is both incomplete and
  regressed exits 3. `mutineer migrate` exits 3 for a source it cannot read;
  an entry it cannot map still exits 1. The stderr line for an incomplete
  run names exit 3.
- **Breaking: a system or argument error in the middle of a run exits 3 (#631).**
  In 1.x, a system or argument error that reaches the command after the run
  started exits 2 (for example, the report folder is gone when the report is
  written). 2.0 checks these before the run starts and exits 2: an unknown
  operator, a source, `--test`,
  `--boot`, `-I`, `--cache-dir`, `--coverage-from`, `--output` or `--baseline`
  path that Ruby cannot expand, an unclosed quote in `--test-command`, and an
  `--output` path that is a folder, a file it cannot write, or a link into a
  folder that does not exist (the cache folder is allowed, because the run
  creates it). A missing `--boot` or `require:` file still exits
  2, when the run needs it. A run does not
  check a value that it does not use: a `--test-command` run skips the
  `require:` files, `--cache-dir` and `--coverage-from`, and a
  `--capture-only` run, which uses no report, checks its `--output` and
  `--baseline` only for a path that Ruby cannot expand. A dry run does not
  check the boot file, the `require:` files, the quotes, or the `--cache-dir`
  and `--coverage-from` paths (#821). It checks `--output` only with `--format
  json`, because only then it writes the file. A source or `--test` path that
  Ruby cannot expand exited 1 in 1.x, with a backtrace. `mutineer migrate`
  also exits 2 for such a source. A system error that stops the run after
  these checks prints "the run stopped on a system error" and exits 3.
  `--verbose` adds the backtrace. An `ArgumentError` exits 3 as an unexpected
  error, with its backtrace. These are examples that exit 3 now and exited 2
  in 1.x. In an in-process run: a cache folder that cannot be made, a cache
  folder or a `coverage.json` that cannot be read or written (1.x: 1 for these
  with `--capture-only`), and a test file that cannot be read. In a
  `--test-command` run: a program that cannot be started, and a source file
  that the run cannot write. A cache folder that cannot be made still exits 2
  when the run writes its `--output` report in that folder. A daemon run that
  cannot use the cache folder continues as before: it warns and runs every
  `--test` file for each mutant. A run with no mutant to run (such as an empty
  `--since` run) exits 2 when its `--cache-dir`, or a `--coverage-from` path
  that the run uses, is a path that Ruby cannot expand, or when
  `--test-command` has an unclosed quote (1.x: 0). The results of a run that
  stops on a system error are not kept (#819).
- **Breaking: a failed `--capture-only` run and a failed fallback clean check
  exit 3.** `run --capture-only` (new in 1.13.0) exits 3 when the clean check
  fails, the capture of a test file fails, or the map cannot be built or
  saved. 1.13.0 to 1.15.0 exit 1. The clean check before the daemon fallback (#733)
  also stops with exit 3.
  On a `--rails` run, `--matrix` keeps the capture in-process, as it does for
  the full run, so that run reuses the map.
- **Breaking: `.mutineer.yml` is strict (#244).** An unknown config key, an
  unknown operator name, and a config file that is not a YAML mapping exit
  2. So does each bad `ignore:` form: a value that is not a list, an entry
  that is not an id or a mapping, a mapping with no `id`, a mapping with a
  key other than `id` and `reason`, and a `reason` that is not text. The
  message names the nearest known name where one is close. Any YAML error
  (an unquoted date such as `since: 2024-01-01`, an alias) and a config
  file that cannot be read also exit 2; 1.x printed a backtrace and
  exited 1 there. When
  `--operators` replaces the file's list, an unknown name in that list still
  only warns. An unknown operator in a `# mutineer:disable-line` comment
  still warns.
- **Breaking: an empty run exits 3 (#244).** A run with no mutants exits 3
  unless `--allow-empty` is set. A `--since` run whose sources hold mutants
  and whose changes hold none still passes. A `--since` run whose sources
  hold no mutant fails, and so does a run whose mutants are all in sources
  with no paired test. A dry run of such a selection says so on stderr; its
  own exit code does not change.
- **Breaking: old-format mutant ids stop matching (#244).** An `ignore:`
  entry in the format from before ids carried the file path (#126) ignores
  nothing, bare or in a mapping. The run warns once for each such entry
  that equals the old id of a mutant in the run, and names `mutineer
  migrate`, also under `--only`; the entry is listed in
  `summary.unmatched_ignores`. A baseline with no `summary.id_format` exits
  2. `summary.legacy_id_matches` is removed from the JSON report.
- **Breaking (Action): the old-format id annotation is removed (#244).** A
  2.0 report never has the counts it read.
- **Breaking: a worker database failure in a mutant fork ends the run
  (#244).** When the worker database of a `--daemon` mutant fork cannot be
  set up, the run stops with exit 3 and names the cause. It no longer scores
  those mutants `error`. An error inside a test body is still one `error`
  mutant, and so is code under test that calls `exit!(3)`.
- **Breaking: a parallel `--rails --daemon` worker gives no verdict when its tests
  used a database outside its own copy (#337).** Each worker copies the
  primary database (on a SQLite primary with Rails 7.1 or later, every declared SQLite file, #332). A connection that is not in `config/database.yml` (an
  inline `establish_connection` hash or URL), or a second class connected to
  the primary, stayed on the one base database that every worker shares. On
  the fixture app such a pool turned 4 survivors at `--jobs 1` into 2 killed
  and 2 survived at `--jobs 2`, with no warning. Now such a pool, registered
  when the app has booted, gives one worker and one warning that names the
  class and the database. The same pool, or a replica of the primary read
  outside a transaction, first used in a test of a parallel run scores that
  mutant `error`, with a cause that names the pool and `--jobs 1`. Each
  parallel fork now skips Rails' pending-migration check, as forks with
  `shared_databases` did since #385; the clean check still runs it. One app
  can meet either rule: a class loaded at boot (for example with eager load,
  which Rails turns on when `CI` is set) gives one worker, and the same
  class loaded lazily gives `error` (since #621, a class that uses the
  primary's own config entry with `connects_to` reads the worker copy
  instead). The way out is
  `--jobs 1`. With `--threshold`, an affected run can exit 3 where 1.x
  exited 0. Limits: a database reached without Active Record is not seen
  (#616); one worker runs no check (#617); a second PostgreSQL or MySQL
  database still forces one worker (#618); PostgreSQL with MySQL in one app
  and Rails 8 are not run in CI (#619); a `--daemon --boot` run without
  `--rails` routes no database and runs no check (#625).
- **Breaking: on a SQLite primary, each `--daemon` worker copies every SQLite
  database, and the run refuses a SQLite connection it cannot copy (#332).**
  On Rails 7.1 or later, when the primary is SQLite, each worker copies every
  SQLite file database in `config/database.yml`, except one that
  `shared_databases` lists (`storage/cable.sqlite3` becomes
  `storage/cable-0.sqlite3` for worker 0). An app whose test databases are all
  SQLite files, such as a Rails 8 app with a Solid Cable or Solid Queue
  database in test, now runs `--jobs N` in parallel with no `shared_databases`
  entry. Before, it ran one worker. A secondary copy loads its configured
  schema dump when it is out of date. Physical aliases of one file share one
  copy, and aliases with conflicting schema dumps stop before any secondary
  schema loads. The run lock now covers each of those files too: each one gets
  a `<file>-mutineer.lock` beside it, and a second run that uses one of them
  stops with `another Mutineer run is using <file>`. The breaking part: on a
  SQLite primary, a SQLite connection that is not a plain file in
  `config/database.yml` (an inline `establish_connection` hash on a file, or a
  `file:` name for a file, the primary included) is refused before any
  mutant if the app registers it at boot, on any Rails version: a written
  `--daemon` stops the run, and the 2.0 default daemon runs one worker on the
  test database (#245). If a test
  opens it later and it is still registered when the tests end, each mutant
  whose tests open it scores `error`, also with one worker. A connection in
  memory (`:memory:`) is private to each process and is not refused; on Rails
  7.0 a memory URI (`file::memory:`) is refused, because Rails 7.0 may open it
  as a plain file. A SQLite file config with a custom config class (no
  `_database=`) is refused the same way, naming the config. Before, such a pool
  stayed on a base file every worker shares. The way out: declare the file in
  `config/database.yml` and connect with `establish_connection(:name)`; for a
  `file:` primary, use a plain path. On a PostgreSQL or MySQL primary nothing
  in this entry applies: each worker copies the primary only, and the rules of
  #337 cover such a connection. Fizzy, the reference Rails 8 app, has no
  inline or `file:` SQLite connection, so the refusal is expected to be rare.
  Limits (#626): the run also refuses an inline SQLite connection that one
  worker could run safely; the lock also covers a file in `shared_databases`,
  so two runs that share only that file cannot run together; on Rails 7.0 a
  second SQLite file still means one worker.
- **`ran_at_load` mutants count in the unrun share (#286).** When
  `unplaceable`, skipped, `ran_at_load` and unpaired mutants together are
  more than 1 and more than 10% of the mutants the run tried to score, stderr
  warns, and names how many `ran_at_load` mutants survived their tests.
  `--fail-fast` leaves unpaired mutants out of that sum, as before. The exit
  code does not change.
- **Breaking: `--baseline` fails an incomplete run, and a survivor without a
  verdict is not fixed (#283).** A run where nothing could be scored and
  something broke, or where more than one mutant has no verdict and they
  exceed 10% of those attempted, now sets the new `baseline.incomplete`, and
  `--baseline` exits 3 without `--threshold` (#244 made it 3, not 1). A baseline survivor counts as
  fixed only when this run killed it, ignored it, or no longer has it. Other
  baseline survivors go into the new `baseline.unverified_survivors[]` with
  their status. The human report names them and the Action summary counts
  them. A run that produces no results reports no stored survivors as fixed.
  Under `--only`, known kills and ignores still count as
  fixes; absent, untested survivors are listed as unverified with status
  `not_run`. An empty unscoped run uses the same label. This label belongs
  only to baseline entries; it does not add a mutant status or change counts
  or gates.
  Selecting fewer source files or operators also lists omitted survivors as
  `not_run`. A source that pairing drops (no paired test) is one of those. A
  removed mutant within the selected scope, or a source file actually removed
  from the project, still counts as fixed. A foreign stored path whose
  removal cannot be checked stays unverified (`foreign_path`, see below).
  Under a diff-scoped (`--since`) side, `fixed_survivors` stays empty, as
  before. If CI turns red after the upgrade and `baseline.incomplete` is
  true, read `no_verdict[]` in the JSON report: the run is incomplete, and
  the tests did not get weaker. If `baseline.regressed` is true, a new
  survivor or a score drop failed the job. If the
  same mutants time out on every run, a retry does not help: raise
  `--timeout` or ignore those mutants.
- **Breaking: the JSON report uses schema `2.0` (#283).**
  `baseline.fixed_survivors` no longer includes a survivor whose current
  result is undecided. Consumers that require schema `1.x` must support the
  new major and read `baseline.unverified_survivors` for those entries.
  A 1.x baseline is not valid in 2.0: `--baseline` exits 2 unless
  `summary.id_format` is `3` (see the id-format entry above). `--since`
  reports remain invalid baselines (exit 2).
- **Breaking (Action): the Action rejects a JSON baseline report without a
  boolean `baseline.incomplete` (#283).** A gem selected through `version` or
  `use-bundler` that omits this field now gives exit 2 with an upgrade
  message, instead of treating an unknown completeness result as success.
  The report remains available. Older reports without a baseline block still
  work.
- **An absent baseline survivor with a path from another machine is
  `foreign_path`, not `not_run` (#343).** A stored `file` outside the project
  root that does not exist here cannot be checked by this run, and `not_run`
  said the run skipped it. The human report adds one line: write a new
  baseline from this checkout. The status never gates and adds to no mutant
  count; the entry is counted with the other unverified survivors.
- **Breaking (Action): a baseline with a format other than `json` needs gem
  2.0.0 or later (#343).** The Action checks `baseline.incomplete` only in a
  JSON report. With `format: html` or `human`, an older gem passed an
  incomplete baseline run with no warning. The Action now exits 2 before the
  run for a gem older than 2.0.0 (a 2.0.0 prerelease passes). Upgrade the
  Gemfile pin or the `version` input, or set `format: json`.
- The Ruby API score-gate constants `BROKEN_SHARE_LIMIT` and `BROKEN_FLOOR`
  now also live on `AggregateResult`. The `Reporter` names remain
  compatibility aliases, and the CLI and report use the same limits.
- **A failed coverage capture names its error without `--verbose` (#537).**
  In-process `--rails` or `--boot`, and `--daemon`, print `coverage skipped for <file>: fork capture failed: <Class>: <first message line>`.
  Before, the line said only `fork capture produced no result (re-run with --verbose for the error)`.
  Under `--daemon`, the load note for a dropped `RUBYOPT` or `RUBYLIB` now shows in the first run.
  The note now says `does not pass your RUBYLIB` (or `RUBYOPT`) and `pass -I DIR to mutineer`, so it is not read as the `-I` of a test command.
  A capture child that exits with no result says `child wrote no result (exit status N)`.
  `--verbose` adds the full message and the first backtrace frame. Verdicts and the coverage cache do not change.
- **The docs name a `min` / `max` comparator limit (#501).**
  `docs/equivalent-skips.md` now says that a `min` or `max` statement with no block is skipped even when its `<=>` has a side effect, which a test could see. No behaviour change.
- **The docs now say what the coverage cache key holds (#548).**
  `docs/cli.md` lists the key inputs and the files the cache does not see. Since #595, a changed data file that git lists below the project root captures every test again (see Fixed), and every file under a `load_path` directory is now part of the key (see Fixed). A data file that git ignores, or one outside the project root, and not under a `load_path` directory, is still not seen: after an edit to such a file that changes which source lines a test reaches, delete `coverage.json` in the cache directory once (#602).
- **The coverage cache check of #595 changes these cases.**
  A cache saved by an earlier version holds no git record, so the first run after the upgrade captures every test once, with no line.
  A run in a project where git gives no answer (no repository, git not installed, a folder git ignores) prints one line on each run that reuses a map, with what it cannot see and the remedy (#602).
  A file that a test or a tool changes on every run, and that git does not ignore, stops every reuse until it is added to `.gitignore` (#603). The same holds for an untracked nested repository, a changed submodule and a repository with no commit. A clone that lacks the commit of the saved map captures every test once at each new commit: a shallow clone in CI, or a `pull_request` run, which checks out a new merge commit on each push, so a restored `.mutineer/` cache is not reused there.
  `--coverage-from` refuses a capture from an earlier version (exit 2, `it records no git state`), and refuses every capture while the project holds a path that cannot be fingerprinted.

### Fixed

- **A brace that holds a slash in a `--test` glob names its test folder (#750).**
  With `mutineer run . --test '{tests,spec/unit}/**/*_test.rb'`, the folder
  source leaves out `tests/`, and the run prints the left-out line. Before,
  mutineer read `tests/test_helper.rb` as a source and printed nothing.
- **Under `--strategy full_reload`, a test that ran a class with no name from before the reload gets no credit (#668).**
  An app can keep such a class from boot, for example in an array. The test then ran the old code, so a mutant on
  a `def` line, as in a one-line method, was `survived`. That mutant is now `no_coverage`, unless another test
  covers its line, and the run names the source file. A class that boot code gave a constant is still not seen.
  The first run after the upgrade captures every test again.
- **The GitHub Action loads again.**
  A comment in the Action's run script named the workspace with a template expression. GitHub read the whole script as an expression and rejected `action.yml` with "Exceeded max expression length 21000", so every workflow that used the Action failed before Mutineer ran. The comment now names `GITHUB_WORKSPACE` without the expression.

- **A string of only whitespace and an empty string no longer share a mutant id (#688).**
  `string_literal` empties `" "` and fills `""`. Both edits had the same id, so a `--baseline` run could
  pass with a new survivor, and an `ignore:` entry for one edit could hide the other. The ids now differ.
  The `token` of a string of only whitespace is now one space in the report. It was empty.
  Compared with an earlier build of the `integration/v2.0` branch, two kinds of `string_literal` id change:
  the id of a string of only whitespace, and the id of each empty string that comes after one in the same
  method. No released version wrote ids of format 3. `mutineer migrate` still finds the 1.x ids.
- **`mutineer triage` refuses a report with ids of another format (#677).**
  It printed `ignore:` entries from a 1.x report, and those ids match nothing in 2.0.
  A report whose `summary.id_format` is not `3` now exits 2, and the error names the command for a new report.
- **With `--boot`, a file that the source requires while it loads no longer loads the original over the mutant (#782).**
  When `row.rb` requires `holder.rb`, and `holder.rb` requires `row` back, Ruby loaded the original `row.rb` over the mutant. The mutant then survived a test that catches it.
  This holds for the reload strategy, with a source that the boot file does not load.
- **With `--boot` and redefine, a `module_function` name that the source computes credits the copy that is mutated.**
  For `module_function(name)`, redefine mutates the instance copy, but the coverage map counted only the calls to the module's own copy. A mutant that a test reached only through an `include` read as `no_coverage`.
  The saved map format has a new revision. A map saved by 1.15.0 or earlier is not reused.
- **A `--capture-only` run says that a typed `--jobs` has no effect.**
  The run uses one worker for the capture. Before, it ignored the flag and printed nothing, except on an in-process `--rails` run.
- **The advice in the #585 and #655 errors works with a daemon (#655).** It
  named `--strategy redefine`, which the daemon of a Minitest run turns back
  into reload. It now says `--no-daemon --strategy redefine`, or a
  `--test-command` that boots the app itself (the run names a flag it refuses;
  a `.mutineer.yml` key of the same name can also set it).

- **One coverage entry for each def, on every strategy (#389). Score change.**
  A def in a hook block that two classes include used to list two methods
  on one line, so that line was skipped and its mutants were `no_coverage`
  on an eager-loaded run. The line now counts once, with the calls of every
  owner added. The first run after the upgrade captures every test again.
  A score, a `--threshold` result and a `--baseline` new-survivor list can
  change. The Fizzy sample did not move.

- **Reload keeps a class builder when a `redo` restarts only an inner block (#643).**
  Since 1.11.0, any `redo` in a class-builder block made `--strategy reload` and `--daemon` treat that constant as code that runs again, so each load built a new class. A `redo` in a method, a nested block, a lambda or a loop body restarts that one, not the builder. A subclass or an instance in another file then kept the old class, and a mutant in the builder scored `survived` with no message. Reload now keeps the class unless the `redo` restarts the builder block itself: one in the block's own statements, in a class or module body inside it, in a block's or lambda's parameter default, in a def's receiver, or in a `for` collection or index (a `redo` in a rescue inside the index restarts the block around the `for`). `--strategy redefine` and `--test-command` already ran that mutant. After the upgrade, `survived` can fall and `killed` can rise for such a file, so a score, a `--threshold` result and a `--baseline` new-survivor list can change. The 1.11.0 note for this rule says "the body of a `for` loop"; the index is rerun code too, and has been since that release.


- **`--baseline` matches a dropped repeat of an edit (#566).** Two operators
  can make the same edit, and only one copy runs. When the baseline and the
  run kept different copies, the stored survivor read as fixed and the same
  edit read as a new survivor, so `--baseline` could exit 1 with no real
  regression. A stored survivor now also matches through the ids in `copies`,
  in the baseline report and in this run. Such a link counts only when the
  stored `diff` equals the current one, its `@@` line included: ids hash the
  whitespace-normalised source, so an old id can name a different edit now,
  and that edit stays a new survivor. A line shift above the edit also reads
  as a new survivor. The exit code of such a run can change from 1 to 0.
- **A `connects_to` in `ApplicationRecord` no longer moves a `--rails --daemon`
  fork off its worker database on PostgreSQL and MySQL (#621).** On a SQLite
  primary, #332 (also unreleased) already did this. A fork connected
  `ActiveRecord::Base` to its worker copy from a new config. A `connects_to`
  in the primary class that ran later, because a test loaded the class
  first or the mutant was in that file, then connected the base test
  database again. In 1.x the tests of such an app ran on the base database,
  and parallel workers shared it. Since #337 (also unreleased) each parallel
  mutant scored `error`. A fork now points the primary's own database config
  at the worker copy, as Rails does for its parallel tests, so a later
  `connects_to` keeps the copy.
  In a PostgreSQL or MySQL worker, `ActiveRecord::Base.configurations` now
  names the copy for the primary, as it already did on SQLite. Read the name
  of the base database from where `config/database.yml` reads it.
  Limits: a `connects_to` in `ApplicationRecord` that names another database
  than the one `ActiveRecord::Base` uses when the app has booted still scores
  `error` in a parallel run until eager load is on (#627); a replica of the
  primary read outside a transaction still scores `error` on PostgreSQL and
  MySQL (#628); a second class on the primary's config, loaded at boot,
  still gives one worker on PostgreSQL and MySQL (#629).

- **Breaking: the `--baseline` score-drop check uses the exact counts
  (#343).** It compared the scores rounded to one decimal. Now it compares
  `killed / (killed + survived)` from the counts of both reports, as
  `--threshold` does. An exit code can change in both directions: 9990 of
  10000 killed then 9980 of 9990 is a drop (both round to 99.9%, and it
  exited 0 before), and 90.07% to 90.05% with `--baseline-epsilon 0.05` is
  not (the rounded 90.1% to 90.0% exited 1 before). The human report and the
  Action summary say when the rounded scores hide the drop. A stored report
  with no integer counts is still compared on its rounded score (#567).
- **A baseline survivor that is now `ran_at_load` is not listed as fixed
  (#286).** 1.7.0 listed it as fixed. It is now in
  `baseline.unverified_survivors[]`.
- **A worker database setup closes its session when the first run-lock request raises (#587).**
  If a lost connection or a server restart made that request raise, the session stayed open and the client's raw error ended the setup. For PostgreSQL and MySQL, setup now closes the session and reports `could not provision <db> from <db>: <cause>`. A worker daemon whose first shared lock request raises at boot also closes its session, and the client's error still ends it unchanged. If closing the session raises too, the lock error is the one reported. No verdict was wrong before: the run stopped with an error.
- **`--test-command` with `%{files}` inside a longer word exits 2 (#600).**
  Mutineer replaces only a word that is exactly `%{files}`. A command such as `ruby args.rb --files=%{files}` used to start and receive the text `--files=%{files}` with no test list. It now exits 2 with `--test-command has %{files} inside a longer word`; put `%{files}` as a word of its own.
- **The Action sets `exit-code` to `2` when a preflight check fails (#584).**
  Before, a failure before mutineer ran (a bad `output` path, the `baseline` and `output` as the same file, `--format` or `--output` in `extra-args`, a gem older than 1.0.0 for the since scoping) left the `exit-code` output empty. The step still fails, and the output now says `2`, as documented.
- **`--strategy redefine` no longer errors a mutant in a method whose comment has an invalid UTF-8 byte (#591).**
  Ruby loads such a file, and #538 let the run go on. Under `--strategy redefine` the check for path anchors (`__dir__`, `__FILE__`, `require_relative`) raised on the byte, so each covered mutant in that method went to `no_verdict` (errored) and not to `killed` or `survived`. The check now reads bytes, and the rewrite and the load still get the original text.
- **`require "mutineer/reporter"` alone no longer raises `NameError` for `MutantId` (#593).**
  `reporter.rb` used `MutantId`, `AggregateResult` and `Parser` without requiring them. `require "mutineer"` hid this, because it loads `job_plan` first. `statement_lines.rb` had the same gap for `Prism` and now requires `prism`.
- **The coverage cache no longer reuses a map after an edit to a view, a fixture, a lock file or another file that is not Ruby (#595).**
  The cache checked the sources, the tests and the Ruby files the tests load. An edit to any other project file kept the old map, in full or in a partial recapture. A test could then reach other source lines than the map says, so a mutant could run without a test that covers it and score `survived` or `no_coverage`, with no message.
  Each run now records the git commit and a fingerprint of every file that differs from it, before the app loads, and the saved map keeps that record. When a file changed that no other cache check covers, the run captures every test and prints `[mutineer] coverage cache: <path> changed since the saved map, and Mutineer cannot tell which tests it affects; capturing every test.` `--verbose` lists every path. Under `--coverage-from` the run exits 2 with that reason.
  Git lists the files: a tracked file that differs, an untracked file that git does not ignore, and a file with git's assume-unchanged or skip-worktree flag. Mutineer's own files do not count, such as the root `.mutineer.yml`, the `.mutineer/` folder, the report and the baseline (`docs/cli.md` lists them all). A file of that list outside the root `.mutineer/` folder whose path is not UTF-8 is the exception: it cannot be fingerprinted. Not seen: a file git ignores, a file outside the project root that is not Ruby, and any such file in a project with no git (#602), unless it is under a `load_path` directory (#548), and a file edited during a run and changed back before the save (#606). `docs/cli.md` lists each line and what to do.
- **An edit to a data file in a `load_path` directory now captures every test again (#548).**
  The coverage cache key held only the `.rb` files under each `load_path` directory. A test that reads a YAML or JSON file there could reach other source lines after an edit, and the run reused the old map, so a mutant could run without a test that covers it, with no message. Since #595 git saw such an edit below the project root, but not in a directory outside it, not in a file that git ignores, and not in a project with no git.
  The key now holds every file under each `load_path` directory, dot files too. It leaves out the run's sources and tests (their own checks apply), a `.git` folder or file, Mutineer's own files (the cache file, the report and the baseline, of this run and of the run that saved the map), and the files in a folder reached through a symlink, which the cache does not enter (#602).
  Mutineer reads and hashes all those files on every run, so a large data folder there adds read time. A file that a test run or a tool writes into a `load_path` directory, such as a report, a log, `.DS_Store` or an editor swap file, now makes the next run capture every test. When git ignores that file, or the directory is outside the project root, no line on stderr says why. Keep such output out of `load_path` directories (#603).
- **A coverage map saved by an `--only` run now equals the map of a run without `--only` (#596).**
  Under `--strategy redefine` with `--rails` or `--boot`, Mutineer loads the class of each subject in the parent before the capture, and `--only` narrowed that list. The other classes then loaded during a test, their class-body lines went on the map, and a later run without `--only` reused that map (on the fixture Rails app: 95 keys in place of 47).
  The run now loads the class of every subject in the sources, with or without `--only`, so an `--only` run boots a little slower. The cache key now also records that preload, so a `reload` run no longer reuses the map of a `redefine` run in the same cache folder, or the reverse: the `reload` map lists the lines that a class body runs inside a test, and the `redefine` map does not. Before, a `reload` run after a `redefine` run could score such a line `no_coverage`. `--coverage-from` refuses a capture made with the other strategy (exit 2). The first in-process `--rails` or `--boot` run with `redefine` after the upgrade captures every test. Both runs save the same map, and an `--only` run gives its subject the verdicts a full run gives. Before, a mutant that a class body of another source ran while it loaded could be `killed` or `survived` under `--only` and `ran_at_load` in the full run. Now it is `ran_at_load` in both; real kills for such mutants are #507.
- **A source or a test edited while the coverage capture runs is captured again by the next run (#604).**
  The cache takes the fingerprints of the sources and the tests when it saves the map, after the tests ran, and of each loaded Ruby file when the test that loads it is captured. An edit to one of them after that point, during the capture or the clean check, was saved as current, so the next run reused a map built from the old text, with no message.
  The saved map now lists each source and test that changed between the start of the run (before the app boots) and the save, and the work-tree record of #595, taken before the run, catches a loaded Ruby file that the cache saved as it is now. In both cases the next run captures every test and prints `[mutineer] coverage cache: <path> changed while the last run was in progress; capturing every test.` A body edit between two runs still recaptures only the tests of that source.
- **A folder source no longer reads a test folder below it as sources (#554).**
  With `--test`, `mutineer run packs --test packs/catalog/test --format json` loaded the pack test file as a source and scored it.
  Its mutants were `no_coverage`, and Minitest output followed the JSON report on stdout, so the report did not parse.
  The same happened for any folder with a test folder below it, such as `gems` or the project root `.`, and for a test beside its source in the `--test` list.
  Now, in `mutineer run`, a folder source leaves out a `test` or `spec` folder that sits beside an `app` or `lib` folder, and each file of an explicit `--test` list that was not typed as a source.
  Stderr prints one line: `[mutineer] folder sources: left out N files, such as <path> (...)`. To keep the files of such a test folder, type that folder too. A file of the `--test` list that a folder source yields is always left out.
  Without `--test`, `summary.unpaired_sources` and `summary.unpaired_mutants` fall, because those test files are no longer listed as unpaired sources.
  A run whose folder sources held only such files now exits 2 with `run requires at least one source file`; before, it exited 0 with a wrong report.
  An `ignore:` entry for a mutant of such a test file now shows as unmatched; delete it.
  With `--test`, the test-file guard now also refuses a typed `test_*.rb` file inside such a test folder, such as `packs/catalog/test/models/test_item.rb`.
  A test in another place, such as `tests/` or a test folder inside `lib/`, is still read as a source, and so is a file of a `--test` folder under `--test-command`. A folder outside the project root, such as `../other/lib`, follows the same rules since 1.14.0 (#707).

- **Reload no longer scores a method `survived` when a second load skips its definition (#529).**
  A constant set with `||=` (`Cell ||= Struct.new(:x) do ... end`), or defined under `unless defined?(Cell)` or `if !defined?(Cell)`, does not run again when `--strategy reload` or `--daemon` loads the mutant file.
  A mutant in a method there was never loaded and scored `survived`.
  Such a method is now `unplaceable` under reload, counted in `summary.unplaceable`. `--strategy redefine` and `--test-command` run it.
  The guard rule applies only when the guarded code writes the tested constant or opens that class or module. Names match by their last part.
  After the upgrade, `survived` can fall and `unplaceable` can rise for such a file, so a score and a `--threshold` result can change.
  The shapes are in 0 of 47,030 Ruby files of 744 gems and in 0 of 482 files of the Fizzy sample app and Mutineer's `lib/`.
  Still open: other guards, such as `return if defined?(Cell)` at the top of a file (#573).
- **Reload no longer adds the condition of a conditional `skip_callback` a second time (#543).**
  A class body that skips a callback from a concern or a parent with `if:` or `unless:`, such as `skip_callback :save, :before, :stamp, if: :quiet?` or `skip_before_action :check, only: :index`, ran that skip again on each mutant load.
  The callback then carried the condition twice, so the condition ran twice, and a test that counts its calls failed for every mutant of the file.
  The reload now drops a conditional skip when the class and its subclasses still have the callback they had before the load. Checked with ActiveSupport 7.2, 8.0 and 8.1.
  When a file runs such a skip through its own method while it loads, each method of that file that makes a skip, or that gives the skip its filter or condition, is now `unplaceable` under reload, because the dropped call would not carry its mutant. `--strategy redefine` runs it.
  After the upgrade, `killed` can fall and `survived` can rise for such a file, so a score, a `--threshold` result and a `--baseline` new-survivor list can change.
  The gem corpus has 26 skip calls in 47,030 files, 2 with a literal condition. Fizzy has 8, 1 with `only:`. No method of Fizzy or Mutineer gets the new mark.
  Still open: a subclass in the same file that adds the callback again before the skip, and a skip made through `send` (#578).
- **Reload keeps the class of every constant that a literal class builder sets, such as `Point = Struct.new(:x) do ... end` (#528).**
  `--strategy reload` and `--daemon` built a new class on each mutant load. A subclass or an instance in another file kept the old class, so a mutant in the block survived falsely, and a test that compared classes failed for every mutant.
  Now the reload keeps the class that the constant already has, for `Struct.new`, `Data.define` and `Class.new` with literal arguments.
  A block with no parameter, made of method definitions on the class or `self` (not `def Other.m`, and not a hook such as `method_added` or `inherited`), constant assignments that read nothing of the class and build no new object, `attr_reader`, `attr_writer`, `attr_accessor`, visibility calls and nested `class` or `module` statements, runs again on that class, so its methods get real verdicts. This includes the methods that 1.10.0 marked `unplaceable` for a superclass constant (#503).
  A block with any other statement, such as `alias_method`, `include` or `delegate`, does not run again, and its methods are `unplaceable` under reload (#576). `--strategy redefine` runs them.
  A constant is not kept when the file assigns it twice, or may change it in a way that is not safe to repeat. That holds when the file names it anywhere other than in `Point.new`, `Point[...]`, `Point::NAME`, `Class.new(Point)`, a superclass, or a `class Point` statement whose body the block rule above accepts. So `Point.freeze`, `Alias = Point`, or a `class Point` or `class Point::Inner` statement with `alias_method` stop the reload from keeping it, and so does, anywhere in the file, a call such as `x.class_eval`, `x.alias_method`, `x.define_method`, `x.include`, `x.prepend` or `x.extend`, a `send` with a computed method name, an `eval`, `instance_eval`, `class_eval` or `module_eval` with a string, or a `class << expr` statement with an unsafe body whose expression is not a constant or `self`, because a kept class would get that change a second time and an `alias_method` chain would make the method call itself. Reload then builds that class again on each load, as before #528.
  A constant is not kept either when the file assigns it in code that can run again, at any depth: a lambda, a block other than the block of a class builder (or such a block with a `redo`), the condition or body of a `while` or `until` loop, the body of a `for` loop, or the body and rescue of a `begin` or a `rescue` modifier whose own rescue has a `retry`, such as `FACTORY = -> { Point = Struct.new(:x) }`. That code builds a new class on each run, and a kept class made each run after the first return the first one, so a test that compared two calls failed for every mutant (#614). Such a constant keeps its text, as before #528. None of the 858 kept constants in the gem corpus is assigned in such code. A block that runs once while the file loads, such as `tap`, counts too (#622).
  When a class statement of the same file inherits from such a constant, which 1.10.0 kept (#503), each mutant of the file that loads now scores `error` with "superclass mismatch" (#527, #575). In the gem corpus, 16 files have this shape, in two gems (RuboCop's `variable_force/branch.rb` calls `Base.classes`).
  After the upgrade, `survived`, `killed` and `unplaceable` can each rise or fall for such a file, so a score, a `--threshold` result and a `--baseline` new-survivor list can change.
  858 such constants are kept in 47,030 Ruby files of 744 gems, and 303 of their 330 blocks run again. Reload does not keep 399 other such constants, which the same files may change.
  When another file changed a kept class (a method it defined or aliased, such as `class Point` with `alias_method` and a new `def y`, a visibility it set, or a method it removed), a second run of the block would undo that change, so that mutant scores `error` instead of a false kill (#585). A `method(:alias_method)` call with a receiver, or a `method` call with a computed name, stops the reload from keeping the file's constants, as `send` does.
  Still open: a builder with an argument that is not a literal, such as `Class.new(Base)`, and `Module.new` (#575).
- **Reload leaves a superclass as written when it can name a stale class (#533).**
  A superclass call that reads a variable, a constant that the same file builds again, or a method that the same file defines (also through `send(:name)` or `method(:name)`, or a `send` or `method` call with a computed name in a file that defines a method), such as `class Row < Class.new(base)` or `class Point < point_base`, kept the old parent while the file built a new class. A mutant in that class survived falsely.
  Such a superclass now keeps its text. When the call builds a new class, every mutant of the file that loads scores `error` with "superclass mismatch" (#527). An errored mutant is in `no_verdict`, so a `--threshold` gate that passed on false survivors can now fail.
  What to do: run that file with `--strategy redefine`, or assign the class to a constant with a literal builder (`Fields = Struct.new(:v)`), which reload keeps (#528).
  A constant that holds only literals, such as `FIELDS = %i[a b].freeze`, does not count. A local variable does count, also when it holds only literals. A method call counts by name, with any receiver, except the `Struct.new`, `Data.define` or `Class.new` call itself.
  The rule matches 0 of 2,064 call superclasses in 47,030 Ruby files of 744 gems.
  Still open: a superclass that reaches a rebuilt class through another file or a registry (#574).
- **A UTF-8 source with an invalid byte in a comment no longer stops the run (#538).**
  `JobPlan.suppress_map` matched the `mutineer:disable-line` marker against the raw comment text and raised `invalid byte sequence in UTF-8`, so `mutineer run` exited 2 for a file that Ruby loads.
  It now matches the marker on the comment's bytes, and the line counts of the run and the report read bytes.
  A marker with an invalid byte after it, before a `--` reason or the end of the comment, is ignored, with a warning, so it cannot silence an operator the user did not name.
- **A hand-edited run cache with a bad timing is a cache miss, not a backtrace (#546).**
  A `coverage.json` in the cache directory with a string, infinite or negative timing raised in test ordering.
  The run now captures again instead. `--coverage-from` also rejects a negative timing.
  A failed test file with a timing far below the fastest one no longer raises `Math::DomainError` in test ordering either.
- **A JSON entry for a source path that is not valid UTF-8 carries a `diff_base64` that applies (#532, partly).**
  `diff` prints such a path as `\xNN`, so no patch named the real file. `diff_base64` now names it by its own bytes, and `git apply --unidiff-zero` finds it. With a credential configured, such an entry has no `diff_base64`, because the path bytes cannot be checked for it (#540).
  A file with a `working-tree-encoding` Git attribute and an invalid byte on a changed line still has no patch that applies. The same holds for such a file whose path is not valid UTF-8. Those limits stay open in #532.
- **The PostgreSQL run lock is never free while a run moves it from exclusive to shared (#556).**
  A `--rails --daemon` run on PostgreSQL takes the exclusive run lock, copies its worker databases, and then shares the lock.
  Before this fix it released the exclusive lock first and asked for the shared lock second.
  For that moment no session held the lock.
  A second run on the same test database could take it there and copy its own worker databases over the first run's. Both runs could then score mutants against the same databases, with no message.
  The run now takes the shared lock on the same session before it releases the exclusive one.
  A second run that asks in that moment now stops with `another Mutineer run is using <base>`.
  A run on its own does not change.
  MySQL keeps a guard lock across that step, so it did not have this window.
  On SQLite a probe found no free moment on macOS and Linux, but the kernel does not promise one. Other systems are not checked (#416).
  The other run lock limits are unchanged (#416).
- **MySQL worker database setup now reports the first error and closes the session when the session is lost during the copy (#571).**
  The cleanup released the lock names with no guard, so a release that raised skipped the close and replaced the first error.

## [1.15.0] - 2026-12-30

### Changed

- **RSpec with `--daemon` is now tested on SQLite files, MySQL 8 and more than one database (#744).**
  The support matrix lists these cases as supported. Mutineer itself does not change.
- **`--baseline` with `--fail-fast` now warns: 2.0 refuses the pair.**
  A fail-fast run stops at the first survivor, so it can miss a new one. The warning also prints for `fail_fast: true` in `.mutineer.yml` and with `--dry-run`. The run and its exit code do not change. In 2.0 the run exits 2 before it starts.
- **A run whose mutants are all in sources with no paired test now names 2.0.**
  The warning "no mutant ran" adds that the run becomes an error in 2.0 (exit 3) without `--allow-empty` or `allow_empty: true`. In 1.x the run still exits 0.
- **The `--rails` notice about the 2.0 daemon default now covers a written `timeout`.**
  When `--timeout` or `timeout:` is set on a Minitest `--rails` run with no `daemon` value written, the notice says that the daemon times each mutant itself. It links to "2.0 changes" in `STABILITY.md`.
- **The `--rails` notice about the 2.0 daemon default prints for the runs that 2.0 changes.**
  It now prints with `--fail-fast`, which 2.0 runs in the daemon with one worker. It no longer prints with `--coverage-from` or a written `redefine` strategy, which 2.0 keeps in-process.
- **A `--since` run says that 2.0 turns `since_paired_tests` on by default.**
  The notice prints when the run has no `--threshold` above 0, no `--baseline`, no `--test`, and no written `since_paired_tests`. It does not print with `--test-command`, with `--dry-run`, or when the run reuses a `--coverage-from` capture. Pass `--no-since-paired-tests` to keep the run as it is, or `--since-paired-tests` to get the 2.0 run now.
- **A `.mutineer.yml` that is not a YAML mapping now names 2.0 in its warning.**
  1.x ignores such a file. In 2.0 it is a config error (exit 2). A file that holds only `false` now gets the warning too; before, it was read as an empty file.

### Fixed

- **With `--daemon`, a test file whose coverage capture failed no longer kills every mutant (#758).**
  When no test recorded coverage and a capture failed, every mutant ran every `--test` file, but the clean check had left out the files whose capture failed. A test that ended its process with status 1 then killed every mutant: the run printed 100% and exited 0. Now the first worker daemon runs every `--test` file the run kept together, unmutated, before any mutant. A red test, a timeout or a check that cannot run stops the run with exit 1. In that case, a test file that cannot load a file also stops the run; before, each mutant was an error. The line before the check names the files whose capture failed. A run that `since_paired_tests` narrowed stops without this check, as before.
- **The v1 Action runs the 1.x gem that satisfies its `version` input, also beside a 2.x gem (#693).**
  On a self-hosted runner with a Mutineer 2.x gem installed, the step ran the newest gem and stopped with an error. Without `use-bundler`, the Action now runs the newest installed 1.x gem that satisfies `version`. When it cannot select that gem, a 2.x gem stops the step as before, and the error says what to do. With `use-bundler: "true"`, the version still comes from the Gemfile.
- **Five docs pages say what 1.x does.**
  `docs/cli.md` keeps `.mutineer/baseline.json` out of the `.gitignore` example, `docs/ci.md` says what the Action runs when it cannot resolve the PR base, `docs/json-schema.md` describes `token` as the report writes it, `docs/comparison.md` names the RSpec daemon, and `SECURITY.md` gives an email route.
- **A test can set `DATABASE_URL` inside a Ractor, and a URL set in a signal handler keeps its password hidden (#727).**
  Under Mutineer, setting `DATABASE_URL` in a Ractor other than the main one raised `Ractor::IsolationError`, so the clean check failed. A URL set there is not recorded for the redaction. A URL that a signal handler set while the main thread set another one could get lost, and its password was then not hidden.
- **A bare `exit!` under the output filter now exits with status 1, and `Kernel.exit!` and `Process.exit!` flush buffered output before exiting.**
  The output filter's `exit!` hook defaulted the status argument to `true` (status 0) instead of Ruby's `false` (status 1), and wrapped only `Kernel#exit!`. The hook now forwards arguments unchanged and wraps `Kernel#exit!`, `Kernel.exit!`, and `Process.exit!`. A mutant that ends its test process with a bare `exit!` no longer counts as survived, so a score can rise.
- **`mutineer triage --version` and `mutineer init --version` print the version and exit 0 (#796).**
  Both commands stopped with exit 1 and no version. They now match `mutineer run --version`.
- **The reach probe now uses the coverage cache folder (#781).**
  With both in-process strategies and `--daemon`, a test that checks for leftover temp files could kill a mutant just because Mutineer put its probe in the temp folder. A mutant that needs the probe scores `error` if Mutineer cannot create it in the cache folder or check it for a survivor.

## [1.14.0] - 2026-12-23

### Added

- **`--daemon` runs RSpec, so an RSpec suite on PostgreSQL runs in parallel.**
  `--daemon` used to stop with `--daemon supports only --framework minitest`. Each mutant fork now runs its specs with the in-process RSpec runner, under `--rails` on its own worker database.
  The daemon installs the RSpec seed hooks before the boot file, as the in-process run does, so a seed the suite sets is kept.
  CI tests it on PostgreSQL only. RSpec with `--daemon` on a SQLite file, MySQL 8, or more than one database is not tested ([#744](https://github.com/davidteren/mutineer/issues/744)).

### Fixed

- **An in-process run no longer waits for a process that a test left running, and an interrupt leaves no test process behind (#774).**
  A test that forks a process and does not wait for it left that process holding the worker's result pipe, so the run waited until the process ended. Now the run goes on as soon as the worker ends, the mutant keeps its verdict, and one line on stderr says that a test left a process running. Mutineer does not stop that process. When SIGINT or SIGTERM stops an in-process run while mutants run, Mutineer now stops its workers and the test process of each one. Before, a test process could run on alone, with no time limit. A worker that hangs outside the test run, where `--timeout` does not apply, is now stopped 60 seconds after `--timeout`: its mutant scores `timeout`, a line on stderr names the method, and the other results stay. With `--matrix`, that mutant gets an empty, incomplete `kills` row. `--daemon` and `--test-command` do not use this pool and do not change.
- **A test process of an in-process run ends when Mutineer is killed (#784).**
  A SIGKILL to Mutineer and its workers left a mutant that never ends running alone, with its test database open. The test process now checks that the worker that started it is still there, and ends itself and what the test started when it is not. Test processes under `--daemon`, coverage capture and the clean check already did this.
- **A signal that arrives while Mutineer reads from a child process no longer ends the run.**
  Rarely, such a read failed with `Errno::EINTR`. In an in-process run that error stopped Mutineer. In the other reads it dropped the cause of an errored mutant, or the rest of the output. Mutineer now reads again.
- **Folder sources outside the project root now follow the test folder rules (#707).**
  `mutineer run` counts the files it leaves out there on the same stderr line as those inside the project. When the path from the project root to the folder goes through a folder named `app` or `lib`, only the `--test` rules apply.

## [1.13.0] - 2026-12-23

### Added

- **`mutineer run --capture-only` saves the coverage map and runs no mutant (#739).**
  It captures every source, runs the clean check, saves `<cache-dir>/coverage.json`, and writes no report. The result line is on stderr. It exits 0 when the map is saved, 1 when the clean check fails, the capture of a test file fails (a load error, a timeout or a crash), or the map cannot be built or saved (under `--daemon` that includes an empty map, which an in-process capture saves with exit 0), and 2 when combined with `--dry-run`, `--test-command`, or a `--coverage-from` that an in-process `--rails` or `--boot` run would reuse. A failed capture deletes the map it saved. A typed `--since`, `--since-paired-tests`, `--baseline`, `--baseline-epsilon`, `--threshold`, `--only`, `--fail-fast`, `--matrix`, `--output`, `--timeout`, `--operators` or `--allow-empty` prints one "has no effect" line and is ignored. Under `--daemon`, only the first daemon boots. The recipe "Reuse main's coverage map on pull requests" in `docs/ci.md` now uses it on `main`. The new flag makes the abbreviations `--cap`, `--capt`, `--captu`, `--captur` and `--capture-` ambiguous. Before, they meant `--capture-timeout`; type that flag in full.
- **The JSON report names a narrowed clean check that failed when the wider one passed (#728).**
  Under `--since`, when the tests of the sources that hold a mutant fail together but the tests of every source pass together, the run goes on with a warning (#722). The JSON report now records that case in `summary.narrowed_clean_failed`: the sorted test files of the narrowed set. It is `null` in every other run. A CI step can now fail or flag such a run without reading stderr. Both the in-process path and `--daemon` fill it.
  `schema_version` is now `1.14`.

### Changed

- **The `--test` folder rule docs name `?`, bracket classes and the brace-with-slash exception (#710).** `docs/ci.md` and `docs/getting-started.md` say that a glob must spell the folder name.
- **The first run after the upgrade rebuilds the coverage map once.**
  The saved map format has a new revision, because the fix for #743 changes which lines a capture credits. A map saved by an earlier version is not reused. The first run captures every test and prints one line that says why. Later runs reuse the new map as before. A `--coverage-from` capture saved by an earlier version is refused (exit 2, `cannot be reused: ... or an older version made it; capture it again`) and must be captured again.
- **A pull request can reuse main's coverage map, and each fallback to a full capture says why (#558).**
  When the coverage cache cannot recapture only part of the map, the run now prints one line that names the cause and ends with `capturing every test.` Before, most causes printed nothing: a file that a test loads and that is not a source (the line names it), a class-body edit, a method added or removed, a method body that gained or lost lines, a method that ran while its file loaded, another source list (the line names the sources it adds or drops), another `--require` file, boot file, strategy, load path, framework or test seed, an added or removed test that pairs with a source by name, another `PARALLEL_WORKERS` value, a map from an older Mutineer or a cache file that is not a saved map, and a recapture that touched every test. A missing cache stays silent, and so does a full cache hit in a git project (without git, the existing note about git still prints). The run, its map and its verdicts do not change. A new recipe in `docs/ci.md`, "Reuse main's coverage map on pull requests", saves the map on `main` and restores it on pull requests that pass the same source folders; a pull request that changes only method bodies, with no added or removed line, then recaptures only the tests of the changed sources. A changed file that git lists and that is not a source or a test file, such as the CHANGELOG, still captures every test. A changed helper still captures every test; #738 tracks per-test load records. The job on `main` runs `mutineer run --capture-only` (#739), which saves the map and runs no mutant.

### Fixed

- **Mutineer declares the `prism` gem, so it starts under Bundler on Ruby 4.1 (#777).**
  Ruby 4.1 gives a bundle Prism only when the bundle asks for it. Mutineer did not, so `bundle exec mutineer` would stop with a load error. The gemspec now has one runtime dependency, `prism >= 1.2.0, < 3`. Ruby 3.4.0 ships Prism 1.2.0, so `gem install mutineer` on Ruby 3.4 and 4.0 needs no other gem. With Bundler, a new or updated `Gemfile.lock` can pick a newer Prism from RubyGems; to stay on Prism 1, add `gem "prism", "~> 1.2"` to your Gemfile. CI now also runs on Ruby 4.1.
- **`--daemon` runs when the app's bundle has no `prism` gem (#777).**
  The daemon runs in the app's bundle, which can lack both `mutineer` and `prism`. Building the coverage map loaded Prism there, so on Ruby 4.1 each such run would stop with exit 1. The daemon now builds the map without Prism. It then cannot compare a changed source with the saved map, so it captures every test and prints one line that says why. Add `gem "prism"` to the app's Gemfile to recapture only the affected tests.
- **Reload no longer scores `error` for a class a stored lambda builds into a `nil` or `false` constant (#714).**
  The guard from #655 raised when the constant of `X ||= Struct.new ...` in a stored lambda was defined. Ruby's `||=` still builds the class when the value is `nil` or `false`, so such a mutant lost its verdict and the error blamed boot code that did not run. The guard now raises only for a truthy value, as `||=` does. A constant with an autoload that has not run still raises: the guard does not read it, so the autoload does not run before the tests.
- **Reload scores `error`, not a false survivor, when boot code set only the inner constant of a nested `||=` (#715).**
  In `F = ->(early) { Outer ||= (Inner ||= Struct.new ...; return Inner if early; Inner) }`, a boot call with `early` set sets `Inner` only. The guard from #655 checked only `Outer`, so the mutant loaded, the inner `||=` kept the original class, and the mutant could survive by mistake. Each `||=` that holds the mutant now gets its own check. A `||=` in a lambda or block inside a stored lambda stays `unplaceable`: boot code can keep that inner lambda from an earlier call, and the check at the outer store cannot see a test that calls it. A lambda stored inside a stored lambda also gets no check of its own, as each call of the outer lambda runs that store again. In 49,837 Ruby files of installed gems, this marks no method: every file gives the same result as before. The Fizzy sample was not run, so no count from a Rails app was measured.
- **Reload marks two more return-guard forms `unplaceable` instead of a false survivor (#712).**
  A method after `if defined?(X) then return else X = true end` (the guard's own `else` defines `X`), or after a `return` anywhere in the branch of `if defined?(X)` that runs once `X` is defined (also in a nested `if`, a `begin ... rescue` group or a block, as it may run), runs only on the first load: a second load returns first. Reload did not mark it, so its mutants could survive by mistake. Now such a method is `unplaceable` under reload (counted, and out of the score). Run the file with `--strategy redefine` or `--test-command` for a verdict. The next #712 entry covers the other forms, such as a method guard or a compound predicate. In 49,837 Ruby files of installed gems, this marks no method: every file gives the same result as before. The Fizzy sample was not run, so no count from a Rails app was measured.
- **Reload gives no verdict for a mutant whose method the second load skipped (#712).**
  A guard that the file text does not show can skip a method on a second load: a method guard such as `unless method_defined?(:m)`, `unless defined?(X)` when only a required file defines `X`, `H[:k] ||=`, `x.y ||=`, a `const_defined?` call with a computed name, a compound predicate, and `defined?(@x)`. The tests then ran the original method, and the mutant survived by mistake. With `--strategy reload` and `--daemon`, the mutant file now records at run time that it loaded and that the mutated `def` ran. A mutant that would be `killed` or `survived`, but whose `def` never ran, is now `unplaceable` (`no_coverage` when its tests were only a guess, as for a later line of a statement). The report counts it, and the score leaves it out. When Mutineer cannot write or read that record, or a test deletes it, the verdict stays and one warning on stderr gives the count. A score can change, so write a `--baseline` file again if you use one. `--strategy redefine` (for a method it can name) and `--test-command` run these methods. The Fizzy sample was not run, so no count from a Rails app was measured. A method that the second load defines on a new class, while a test uses the old one, can still survive by mistake (#699, #779).
- **A reload run no longer stops when no temp folder takes the callback-growth log (#479).**
  Ruby raises another error when no usable temp folder exists than when a folder refuses the file, and Mutineer handled only the second. Both now give the same warning on stderr, and the run goes on without the callback-count check.
- **The warning about unplaceable, invalid and unpaired mutants now covers mutants that ran and were not placed (#712).**
  The stderr warning that counts these mutants prints when they are more than one and more than 10% of the mutants the run tried to score. It said that they "were not run". Reload can now run a mutant and then find that it was not placed, so the warning says "were not run or not placed".
- **Reload counts a `send` with a computed method name as a possible `const_set` (#699).**
  `send(m, :Base, make)` can call `const_set`, but reload did not count it, so a later `class Q < Class.new(Base)` was kept with the first load's parent and a mutant in `Q` could survive by mistake. A `send`, `public_send` or `__send__` with a computed method name, exactly three arguments and a literal constant name second (`send(m, :Base, v)`) now counts as a `const_set` of that name: such a superclass keeps its text (a new class gives a visible "superclass mismatch" `error`), and a builder that reads that constant is built again. A `send` with a splat or a computed second argument, such as the common delegation `public_send(name, *args)`, does not count. The other forms in #699 are still open.
- **The JSON schema doc describes the kept-builder rules exactly (#735).**
  A receiverless `const_set` in a builder block keeps `::Row` and `Object::Row`, so the doc now says "any namespace other than `Object`", not "any named namespace". A top-level `class Class`, `class Module` or `class Data` reopens the core class as `class Struct` does, so the doc now names all four. The 1.12.0 entry for #575 below uses the old wording; this entry corrects it.
- **With `--boot`, a test that requires its own source no longer makes every mutant of that source survive (#742).**
  When the boot file did not load a source, or loaded it with `load`, a test that loaded the source with `require` or `require_relative` loaded the original over each mutant. Every mutant of that source scored `survived` with no message, in-process and with `--daemon`. Under `--strategy redefine`, a source whose class the boot file did not define scored `error` for each mutant instead. Reload now records the source as loaded when the mutant loads. Under `--strategy redefine`, the parent loads such a source after the boot file, so a mutant of a method that only file-level code calls reads `ran_at_load`, as it does without `--boot`. A source that raises while it loads scores `error` with that exception, not with the old `NameError`. After the upgrade, the score of such a source goes up or stays the same when its mutants all survived. When they were `error` under redefine (outside the score), the score can go up or down. So a `--threshold` result and the new-survivor list of `--baseline` can change. Still open: a test that loads its source with `load` still gets the original (#752). A source that calls `exit` while it loads is a load error: its mutants score `error`, and the run goes on.
- **With `--boot`, a one-line method under `module_function` no longer reads as `no_coverage` (#743).**
  Ruby records a `module_function` method once for each owner, on the same line. Mutineer counted that line as shared by two methods and gave the test no credit for it, so the mutants of a one-line method scored `no_coverage` although a test called it. After the upgrade such mutants move from `no_coverage` (outside the score) to killed or survived, so a score can go down, and a `--threshold` result and the new-survivor list of `--baseline` can change. Two different methods that start on one line still get no credit (#755).
- **With `--daemon`, a failed boot or a crash during the map build no longer runs mutants against an unchecked suite (#733).**
  When the first daemon fails to boot with an error, or dies while it builds the coverage map, every mutant runs every `--test` file the run kept. Before, no clean check ran in that case, so a test that was already red counted as a kill. Now the first worker daemon runs all of those files together, unmutated, before any mutant. A red test, a timeout or a check that cannot run stops the run with exit 1, as the other clean checks do.
- **The daemon's fallback clean check no longer stops a slow green suite after one `--capture-timeout` (#736).**
  When the map build fails before it measures any test, the check before the fallback (#729) had only one `--capture-timeout` for the whole suite. It now waits at least five times `--capture-timeout`, or longer when the build measured the tests. The check before an unchecked fallback (#733) uses the same floor.

## [1.12.0] - 2026-12-17

### Added

- **`mutineer matrix merge` merges the kill matrices of split runs (#690).**
  `mutineer matrix merge REPORT.json...` reads the `--format json` reports of `--matrix` runs over different sources, such as split CI jobs, and prints one kill matrix on stdout.
  Its kill counts, killers, blind tests, redundant tests and `complete` are those one `--matrix` run over all those mutants would report: a test blind in one report that kills in another is not blind, and a test redundant in one report that is the only killer of a mutant in another is not redundant.
  The document holds `schema_version`, `merged_matrix: true`, `summary.id_format` and `matrix`, with no score or run totals, and is the same bytes in any argument order.
  The reports must come from the same code and tests; Mutineer cannot check that yet (#732).
  A report whose matrix has no rows, as a `--since` run with nothing to test writes, adds nothing.
  It exits 2 for a mutant id in two reports (naming the id and both files), a report without a `matrix` block, a merged report, a schema before `1.5`, old-format ids, and a malformed matrix.
  `--baseline` and `triage` refuse a merged report with exit 2.
  `schema_version` is now `1.13`.

### Changed

- **The first run after the upgrade rebuilds the coverage map once.**
  The saved map format has a new revision. A map saved by an earlier version, or by an unreleased build of `main` that could keep stale entries after lines moved (#726, reverted), is not reused. The first run captures every test, and later runs reuse the new map as before.
- **Under `--since`, the clean check runs only the tests of the sources that hold a mutant (#594).**
  Before the mutants run, a reused coverage map (a cache hit, a partial recapture, or `--coverage-from`) runs the tests that cover the run's sources clean. Under `--since`, that check now runs only the tests that cover a source that holds a mutant of the run. On a fresh capture, every test still runs alone; only the together check narrows. A mutant runs only tests from that set, so when that set passes together, no result changes. On a reused map, a red test that covers only sources with no mutant no longer stops the run. A test that is captured still runs alone, and a failure still stops the run: every test on a fresh capture, a test whose last capture failed, and each test a partial recapture runs again (a new or edited test file, or a test of a changed source). When no test covers those sources, the check runs the wider set as before (#718). A run with `--only`, or without `--since`, keeps the wider set (#719). When the narrowed set fails together (not by a timeout), the wider set runs together too; if it passes, the run goes on with a warning that a mutant can count as killed by mistake. If it fails or times out, the run stops, and the message names the failure (and the timeout). With `--daemon`, a map build that fails falls back to every `--test` file, which are all checked first (see #729 under Fixed). On one Fizzy run, the clean check fell from 221 s to 11 s.
- **The v1 GitHub Action names the 1.9.0 floor for a `test` glob (#646).**
  Bash expands a glob in the Action's `test` input. When it matches no file, mutineer gets the glob as typed, and a gem older than 1.9.0 failed with `no such file` and no hint. With such a gem, the step now stops with exit 2 before mutineer runs, and the error says that a glob needs mutineer 1.9.0 or later. A glob mark is `*`, `?`, `[` or `{`; a path that exists is never read as a glob. With 1.9.0 or later, nothing changes.
- **A written `--jobs` above 1 with `--fail-fast` now prints one line (#638).**
  `--fail-fast` stops at the first survivor and runs one worker, so `--jobs 4 --fail-fast` ran one worker with no message. Mutineer now prints one line that says the `--jobs` value has no effect and names where each value came from (`--jobs` or `jobs in .mutineer.yml`). The run, its verdicts and its exit code do not change. A `--dry-run`, and a run that `--test-command` or `--rails` without `--daemon` already forced to one worker, print no extra line.

- **The docs show how to run `--test-command` in a Docker container.**
  `docs/rails-setup.md` has a wrapper script for a Compose service, and names the time limit of a `--test-command` mutant. No behaviour change.

### Fixed

- **With `--daemon`, a failed map build no longer lets a red test kill every mutant (#729, #730).**
  When the daemon could not build or save the coverage map, every mutant ran every `--test` file, but the clean check had run only the tests that cover a source, or none at all when the build failed before it (for example, an unreadable cache file). A red test that covers no source then killed every mutant: the score read 100 and the run exited 0, with no warning. When the map build raises in a daemon that is still up, the daemon now runs every `--test` file the run kept together, unmutated, before it falls back. A red test stops the run with exit 1 and the usual clean-check error (`combined suite (every --test file)`). A check that times out stops the run with a message that names `--capture-timeout`. When the build failed before it captured any test (for example, an unreadable cache file), that deadline is one `--capture-timeout` (120 s by default), so a green suite that takes longer stops where 1.11.0 finished; raise `--capture-timeout` for it (#736). When that check cannot run, the run stops with exit 1 too. A daemon that fails to boot with an error, or dies during the build, still falls back with no check (#733); a boot timeout stops the run. A green suite keeps the fallback as before, so a `--daemon --since` run with a read-only `.mutineer` folder finishes again, as on 1.11.0 (#730). The fallback now costs one more run of the whole suite.

- **The v1 GitHub Action installs only a 1.x gem (#633).**
  With a blank `version` input, the `@v1` Action installed the newest gem. After mutineer 2.0 ships, that would give `@v1` users a 2.0 gem with its other exit codes, config keys and ids, with no opt-in. Without `use-bundler`, a blank `version` now installs the newest 1.x gem (`~> 1.0`). With `use-bundler: true`, the Gemfile picks the gem and the `version` input is not used. When the `version` input or the Gemfile (with `use-bundler: true`) gives 2.0 or later, a prerelease included, the step stops with exit 2 and an error that names `davidteren/mutineer@v2`. A 2.x gem already installed on a self-hosted runner stops the step too (#693). When `mutineer --version` gives no version, the step warns that it cannot check, skips the version floors, and runs, so the CLI reports its own error. Today the newest gem is 1.x, so the installed gem does not change. The fix reaches `uses: davidteren/mutineer@v1` when the `v1` tag moves to this release.

- **A daemon worker keeps its own database after a `connects_to` (#673).**
  With `--daemon`, at any `--jobs`, an app whose `ApplicationRecord` calls `connects_to database: { writing: :primary }` could run tests on the app's own test database, not on the worker's copy. This happened when a test loaded a model, and when a mutant reloaded `ApplicationRecord`. With more than one worker, the workers then shared one database, with no message, so a verdict could be wrong. In a worker, the primary's entry in `ActiveRecord::Base.configurations` now names the worker database, so `connects_to` stays on it. An app whose primary has no declared Rails `HashConfig`, or whose declared config has other settings than the connection (such as a `schema_search_path`), keeps the old route (#695). Such a run with more than one worker now prints one warning that names #695 and the fix, `--jobs 1`. It keeps the worker count. A reading role on a replica config is not routed yet (#694, #628). A coverage cache (`coverage.json`) written before this change may come from the base database, so the first run after the upgrade rebuilds it once. A `--coverage-from` capture saved before the upgrade is refused (exit 2) and must be captured again: a daemon run also writes a reusable capture.

- **A parallel daemon run warns when its workers get no database of their own (#640, #625).**
  With `--daemon` and more than one worker, a `--boot` run without `--rails`, or a `--rails` run in an app with no ActiveRecord, gave the workers no database of their own, with no message. Tests that write to a shared database or store could then change each other's data, and a verdict could differ from a `--jobs 1` run. Mutineer now prints one warning for such a run that names the fix: `--jobs 1`, or `--rails` for a Rails app. It keeps the worker count. A `--boot` run in an app with no ActiveRecord at boot prints no warning (also when only the test helper loads ActiveRecord, #702), and nor does a `--boot` run whose first daemon fails to boot (#696).

- **Reload keeps a class builder when a `redo` restarts only an inner block (#643).**
  Since 1.11.0, any `redo` in a class-builder block made `--strategy reload` and `--daemon` treat that constant as code that runs again, so each load built a new class. A `redo` in a method, a nested block, a lambda or a loop body restarts that one, not the builder. A subclass or an instance in another file then kept the old class, and a mutant in the builder scored `survived` with no message. Reload now keeps the class unless the `redo` restarts the builder block itself: one in the block's own statements, in a class or module body inside it, in a block's or lambda's parameter default, in a def's receiver, or in a `for` collection or index (a `redo` in a rescue inside the index restarts the block around the `for`). `--strategy redefine` and `--test-command` already ran that mutant. After the upgrade, `survived` can fall and `killed` can rise for such a file, so a score, a `--threshold` result and a `--baseline` new-survivor list can change. The 1.11.0 note for this rule says "the body of a `for` loop"; the index is rerun code too, and has been since that release.
- **A folder source no longer reads the test folder you name with `--test` (#599).**
  With a test list, a folder source such as `mutineer run .` now leaves out each folder named `test`, `spec` or `tests` that a `--test` path goes through, wherever it is. A glob such as `packs/*/tests/**/*_test.rb` names each folder it matches that holds a file of that glob. The glob must spell the folder name (`tests` or `{test,tests}`, not `*`), so `**/*_test.rb` names none (#705). A `--test` path that exists as typed, such as `component[1]/tests`, is read as that path, not as a glob. A run with such a list can report fewer sources than 1.11.0 did, and its score can change. If you commit a baseline and its per-source rows change, record it again. Before, only a `test` or `spec` folder beside `app` or `lib` was left out, so `mutineer run . --test tests` read `tests/test_helper.rb` as a source. Under `--test-command`, the files of a `--test` folder are now left out as they are in process. The stderr line counts each left-out file. Type the folder to keep its other files as sources. A file of the test list stays out.
- **A project file that requires `minitest/autorun` no longer breaks the JSON report in a `bundle exec` run (#599).**
  A source, a `require:` file or a `--boot` file that requires `minitest/autorun` made Minitest print a summary on stdout after the report, so `--format json` did not give one JSON document. Mutineer now turns that at-exit run off in its own process. A run with no `bundle exec`, and a `--framework rspec` run, can still print the summary (#708).
- **A mutant run no longer reports a false kill from a late line on standard error (#579).**
  A test wrote to the real standard error, and a later test captured `$stderr`. The copier that hides passwords (since 1.9.0, #341) could write the late line into that capture. The later test then failed, and a mutant that survived was reported as killed. A process that Mutineer forks now drops such bytes when a test in it replaced `$stderr` or `$stdout`, so they reach neither the capture nor the parent. When the test did not replace the stream, the bytes go to the descriptor the process inherited at fork: normally the parent's pipe, or the tempfile of a `capture_subprocess_io` that was open when Mutineer forked. This covers each run that forks a process for a mutant, and it was most frequent with `--jobs` above 1. `--daemon` runs fork with the same copier, so the fix covers them. The process that starts the copier, such as a Ruby process that `--test-command` starts or a parent that runs tests itself, can still do this (#717). Mutineer's own error lines from a forked process still reach standard error. The copier now also hides the password of each DATABASE_URL the process had when it started the copier or set through `ENV` after that, even after code removed that URL. A password with a newline in it from such a URL can still show (#725). After the upgrade, `killed` can fall and `survived` can rise, so a score, a `--threshold` result and a `--baseline` new-survivor list can change.

- **Reload builds a constant again when a method writes it (#664).**
  A class builder constant written in a def body, such as `Cell = Struct.new(:a)` inside `class << self` in `def self.build`, runs on each call and builds a new class each time. `--strategy reload` and `--daemon` kept the first class, so each later call returned it. A test that compares two calls (`refute_same`) then killed every mutant of the file, also one that no test can see (a false kill). Reload now treats a def's parameters and body as code that can run again and does not keep such a constant. A def's receiver (`def (X = ...).m`) runs once with the file and is still kept. `--strategy redefine` and `--test-command` already gave the true verdict. After the upgrade, `killed` can fall and `survived` can rise for such a file, so a score can go down, a `--threshold` result can fail, and a `--baseline` new-survivor list can grow. Nothing to change in your setup.

- **Reload keeps a class builder whose arguments are constants, and `Module.new` (#575).**
  `--strategy reload` and `--daemon` kept a builder constant only when each argument was a literal. `AppError = Class.new(StandardError)`, `Row = Struct.new(*FIELDS) do ... end` and `Helpers = Module.new do ... end` were built again on each mutant load. A subclass, an includer or an instance in another file kept the old class or module, so a mutant in the block scored `survived` with no message (a false survivor), and a test that checks the class of a held object failed for every mutant (a false kill). Reload now keeps such a constant when each argument is a literal, a constant or a splat of a constant, and no argument names a constant that the file builds again or writes with `const_set`, on any part of its path (`Base = make_base; Row = Class.new(Base)` and `Class.new(NS::Error)` after `NS = build_ns` still build `Row` again). A superclass call that reads a constant the file writes with `const_set`, such as `class Q < Class.new(Base)` after `const_set(:Base, make)`, now keeps its text, as for a rebuilt constant: if it builds a new class, the mutant scores `error` with "superclass mismatch" instead of a false survivor. A `const_set` with a computed name may write any constant, so in that file every constant read counts, except a core constant such as `StandardError` or `Struct`, read as `::StandardError`, `Object::StandardError`, `::Object::StandardError` or a bare name outside a `class` or `module` body (inside one, the body's own `const_set` may write that name). A read through another parent, such as `IO::EOFError`, counts. No core constant is exempt when the computed `const_set` may write into `Object`: one with no receiver or `self` outside a `class` or `module` body (a top-level `class Object` body, a `class ::Object` body, a `class_eval`, `module_eval`, `class_exec`, `module_exec`, `instance_eval` or `instance_exec` block on `Object` or on a value that is not a constant, and the body of a `def` on such a receiver count as outside), or one on `Object` or on a value that is not a constant, such as `klass.const_set`. Then a builder that reads another constant is built again, and a superclass call that reads one keeps its text. A computed `const_set` that may write into `Object`, into a builder's namespace, or into a namespace Mutineer cannot name also builds again a builder that reload did not keep before (a `Module.new`, or a builder with an argument that is not a literal). A receiverless `const_set` in a builder block writes into the new class, not into the file's namespace; that class may have any name, so a builder written into a named namespace (`X::Row = Module.new`) is built again. Reload also builds again a builder whose receiver the file opens or rebuilds (`module Struct` inside another body; a top-level `class Struct`, or a `class ::Struct` anywhere, reopens the core class and does not count), a `Class.new(Parent)` in a file that defines an `inherited` method or opens `Parent` with a body that runs more than method definitions (a kept child would skip the hook), and a builder whose argument names a constant the file changes or uses in another way (`FIELDS << :c`). In 332 Ruby files of installed gems that call `const_set`, 155 use a computed name, and 42 of those may write into `Object`; in all 155, this changes no kept builder and no superclass, because those files keep none for other reasons. A `Struct.new`, `Data.define` or `Class.new` with literal arguments only, such as `Row = Struct.new(:v) do ... end`, is still kept, as before. In such a file, a mutant in a builder that reads a constant can score `survived` when another file holds the old class, and a mutant in the file can score `error` with "superclass mismatch". Run that file with `--strategy redefine` or `--test-command` for the true verdict. A kept block runs again only when each statement is safe to run twice. A block with another statement, such as `include`, `alias_method` or an inner builder with a constant argument, does not run again, and its methods are `unplaceable` under reload (counted, and out of the score). After the upgrade, `survived` and `killed` can each rise or fall for such a file, the `unplaceable` count can rise, so a score can go down, a `--threshold` result can fail, and a `--baseline` new-survivor list can change. In 48,153 Ruby files of installed gems, at most 507 such writes are now kept, with 15 methods in their blocks (counted before the `const_set` and path rules, which keep fewer). Mutineer's `lib/` has none. Fizzy was not measured. Still open: a builder with a variable or call argument, and a builder method of the file (#699). Run such a file with `--strategy redefine` or `--test-command`.

- **Reload marks more definitions that a second load skips (#573).**
  `--strategy reload` and `--daemon` already marked a method `unplaceable` when it sat in code under `unless defined?(X)` or `if !defined?(X)` that defines `X`. Other guards skip the code on the second load too, so the mutated method was never defined, and a mutant there scored `survived` with no message (a false survivor). Reload now also marks a method in the `else` branch of `if defined?(X)` or of a ternary, in the right side of `defined?(X) || ...` or `!defined?(X) && ...`, in the same forms with `const_defined?(:X)` or `const_defined?("A::X")`, from a top-level `return if defined?(X)` or `defined?(X) and return` on (the other branch of that statement too) when the file defines `X` later, and in the value of an instance, class or global variable `||=`. A `const_set(:X, ...)` in the skipped code counts as a definition of `X`. A guard whose code does not define the tested name, such as `if defined?(JRUBY_VERSION)`, gives the same answer on each load, so its methods reload as before. These methods are now `unplaceable` (counted in `summary.unplaceable`, and out of the score). `--test-command` runs them. `--strategy redefine` runs them too, except a method in a variable `||=` whose value is a builder with no name, such as `@row ||= Struct.new(:v) do ... end`: redefine cannot place it either, so it is `unplaceable` there too. After the upgrade, `survived` can fall and `unplaceable` can rise for such a file, so a score and a `--threshold` result can change. Still open: a guard through `require`, `H[:k] ||=` and `x.y ||=`, a `const_defined?` with a computed name, a method guard such as `method_defined?`, a compound predicate, `defined?(@x)` and a local variable `||=` (#712). In 48,153 Ruby files of installed gems, outside a method body, 392 method guards hold at most 717 methods and 140 compound predicates hold at most 333 methods (both branches counted). A computed `const_defined?`, `defined?(@x)` and a local variable `||=` guard no method there. The `require`, `H[:k] ||=` and `x.y ||=` forms were not counted. Mutineer's `lib/` has none of the counted forms.

- **Reload scores `error` when boot code called a stored lambda first (#655).**
  Since 1.11.0, `--strategy reload` and `--daemon` place a method in a constant `||=` inside a lambda that the file only stores (#615). When another file or boot code called that lambda before the mutant loads, the constant was already set, the mutated class was never built, and a mutant there scored `survived` with no message (a false survivor). The mutant text now checks the constant where it stores the lambda, and such a mutant scores `error` with a message that says to run the file with `--strategy redefine` or `--test-command`. An `error` is listed in `no_verdict` and is out of the score. With a positive `--threshold`, the run exits 1 when more than one mutant has no verdict and they are more than 10% of the mutants attempted. When no mutant was killed or survived, one such `error` is enough to exit 1. A `||=` under a `class`, `module` or `class << x` statement in the lambda, or one whose target has a parent that is not a constant (`m::Cell ||=`), cannot be checked that way, so its methods are `unplaceable` under reload again, as before 1.11.0 (counted in `summary.unplaceable`, and out of the score). A store under a `rescue` or an `ensure` (the body of a `begin`, class, module or block with a `rescue` or `ensure` clause, or an expression with a `rescue` modifier) is `unplaceable` under reload too, because that clause could swallow the check.

- **A surviving mutant that removes a whole conditional statement that ran at load is `ran_at_load` (#589, partial).**
  When a class body called a method while it loaded (`ALL = [price(3)]`), a mutant that removed a whole statement of that method such as `base *= 2 if double` scored `survived` under `--strategy redefine`, which does not run that load again for the mutant (a false survivor). Such a mutant is now `ran_at_load` under both strategies, out of the score, like other code that ran at load. `--strategy reload` does run the load again, so there a survivor of such a mutant was true (a test that did not check the value): it now leaves the score too, counted in `ran_at_load`. A whole one-line conditional such as `log "x" if debug` counts as run at load when its condition ran, even if `log` did not. After the upgrade, `survived` can fall and `ran_at_load` can rise, so a score and a `--threshold` result can change. Still open (#589): a mutant inside a conditional branch of such a method, such as `x` in `x if c`, is not marked, because Mutineer cannot tell whether that branch ran at load.

## [1.11.0] - 2026-12-02

### Added

- **`--test-command` gets the `load_path` directories in `RUBYLIB` (#535).**
  `load_path:` in `.mutineer.yml` and `--load-path DIR` (`-I DIR`) now apply to a `--test-command` run.
  Mutineer sets `RUBYLIB` for the command to those directories, for the clean run and every mutant run.
  It still clears the tool's and your own `RUBYOPT` and `RUBYLIB`, as before (#100).
  1.10.0 ignored the setting there and printed `... has no effect with --test-command`; that warning is gone.
  If you use `load_path` for `--daemon` runs and also run `--test-command`, the command now gets those directories too.
  An entry that `--test-command` cannot use (not a directory, or a path with the path separator in it) is skipped with a warning, and the run goes on. Mutineer 2.0 exits 2 there (#581).
  When the clean run cannot load a file, the smoke error now names the file first, then the generic hint. With a `load_path`, or a `RUBYLIB` or `RUBYOPT -I` of yours, it also names the likely cause: a wrapper that unsets `RUBYLIB`, or a `RUBYLIB` or `RUBYOPT -I` of yours that the command does not get. A Ruby started in a container, or a wrapper that unsets `RUBYLIB`, does not get the directories (#580).

- **The JSON report marks a run that `since_paired_tests` narrowed (#552).**
  `summary.tests_narrowed` is `true` when `since_paired_tests` gave the run fewer test files than pairing found.
  A saved report can now tell a narrowed `--since` run from a full one, so a tool does not compare its score with a full run's.
  It is `false` in every other run, also when the setting is on and has no effect, and for `--test-command`. The dry-run document does not have it.
  `schema_version` is now `1.12`.

### Changed

- **A failed coverage capture names its error without `--verbose` (#537).**
  In-process `--rails` or `--boot`, and `--daemon`, print `coverage skipped for <file>: fork capture failed: <Class>: <first message line>`.
  Before, the line said only `fork capture produced no result (re-run with --verbose for the error)`.
  Under `--daemon`, the load note for a dropped `RUBYOPT` or `RUBYLIB` now shows in the first run.
  The note now says `does not pass your RUBYLIB` (or `RUBYOPT`) and `pass -I DIR to mutineer`, so it is not read as the `-I` of a test command.
  A capture child that exits with no result says `child wrote no result (exit status N)`.
  `--verbose` adds the full message and the first backtrace frame. Verdicts and the coverage cache do not change.
- **The docs name a `min` / `max` comparator limit (#501).**
  `docs/equivalent-skips.md` now says that a `min` or `max` statement with no block is skipped even when its `<=>` has a side effect, which a test could see. No behaviour change.
- **The docs now say what the coverage cache key holds (#548).**
  `docs/cli.md` lists the key inputs and the files the cache does not see. Since #595, a changed data file that git lists below the project root captures every test again (see Fixed), and every file under a `load_path` directory is now part of the key (see Fixed). A data file that git ignores, or one outside the project root, and not under a `load_path` directory, is still not seen: after an edit to such a file that changes which source lines a test reaches, delete `coverage.json` in the cache directory once (#602).
- **The coverage cache check of #595 changes these cases.**
  A cache saved by an earlier version holds no git record, so the first run after the upgrade captures every test once, with no line.
  A run in a project where git gives no answer (no repository, git not installed, a folder git ignores) prints one line on each run that reuses a map, with what it cannot see and the remedy (#602).
  A file that a test or a tool changes on every run, and that git does not ignore, stops every reuse until it is added to `.gitignore` (#603). The same holds for an untracked nested repository, a changed submodule and a repository with no commit. A clone that lacks the commit of the saved map captures every test once at each new commit: a shallow clone in CI, or a `pull_request` run, which checks out a new merge commit on each push, so a restored `.mutineer/` cache is not reused there.
  `--coverage-from` refuses a capture from an earlier version (exit 2, `it records no git state`), and refuses every capture while the project holds a path that cannot be fingerprinted.

### Fixed

- **`--test-command` starts on an app that locks another `uri` version (#611).**
  Mutineer loads its output redaction into each test command Ruby before the app sets up Bundler. That code loaded the `uri` gem, so Ruby took the newest installed `uri`, and an app whose lockfile pins an older one stopped with `You have already activated uri ...` before any mutant ran. Fizzy, a Rails 8 app, showed it. The redaction code now loads no gem. This was broken since 1.9.0.
- **A worker database setup closes its session when the first run-lock request raises (#587).**
  If a lost connection or a server restart made that request raise, the session stayed open and the client's raw error ended the setup. For PostgreSQL and MySQL, setup now closes the session and reports `could not provision <db> from <db>: <cause>`. A worker daemon whose first shared lock request raises at boot also closes its session, and the client's error still ends it unchanged. If closing the session raises too, the lock error is the one reported. No verdict was wrong before: the run stopped with an error.
- **`--test-command` with `%{files}` inside a longer word exits 2 (#600).**
  Mutineer replaces only a word that is exactly `%{files}`. A command such as `ruby args.rb --files=%{files}` used to start and receive the text `--files=%{files}` with no test list. It now exits 2 with `--test-command has %{files} inside a longer word`; put `%{files}` as a word of its own.
- **The Action sets `exit-code` to `2` when a preflight check fails (#584).**
  Before, a failure before mutineer ran (a bad `output` path, the `baseline` and `output` as the same file, `--format` or `--output` in `extra-args`, a gem older than 1.0.0 for the since scoping) left the `exit-code` output empty. The step still fails, and the output now says `2`, as documented.
- **`--strategy redefine` no longer errors a mutant in a method whose comment has an invalid UTF-8 byte (#591).**
  Ruby loads such a file, and #538 let the run go on. Under `--strategy redefine` the check for path anchors (`__dir__`, `__FILE__`, `require_relative`) raised on the byte, so each covered mutant in that method went to `no_verdict` (errored) and not to `killed` or `survived`. The check now reads bytes, and the rewrite and the load still get the original text.
- **`require "mutineer/reporter"` alone no longer raises `NameError` for `MutantId` (#593).**
  `reporter.rb` used `MutantId`, `AggregateResult` and `Parser` without requiring them. `require "mutineer"` hid this, because it loads `job_plan` first. `statement_lines.rb` had the same gap for `Prism` and now requires `prism`.
- **The coverage cache no longer reuses a map after an edit to a view, a fixture, a lock file or another file that is not Ruby (#595).**
  The cache checked the sources, the tests and the Ruby files the tests load. An edit to any other project file kept the old map, in full or in a partial recapture. A test could then reach other source lines than the map says, so a mutant could run without a test that covers it and score `survived` or `no_coverage`, with no message.
  Each run now records the git commit and a fingerprint of every file that differs from it, before the app loads, and the saved map keeps that record. When a file changed that no other cache check covers, the run captures every test and prints `[mutineer] coverage cache: <path> changed since the saved map, and Mutineer cannot tell which tests it affects; capturing every test.` `--verbose` lists every path. Under `--coverage-from` the run exits 2 with that reason.
  Git lists the files: a tracked file that differs, an untracked file that git does not ignore, and a file with git's assume-unchanged or skip-worktree flag. Mutineer's own files do not count, such as the root `.mutineer.yml`, the `.mutineer/` folder, the report and the baseline (`docs/cli.md` lists them all). A file of that list outside the root `.mutineer/` folder whose path is not UTF-8 is the exception: it cannot be fingerprinted. Not seen: a file git ignores, a file outside the project root that is not Ruby, and any such file in a project with no git (#602), unless it is under a `load_path` directory (#548), and a file edited during a run and changed back before the save (#606). `docs/cli.md` lists each line and what to do.
- **An edit to a data file in a `load_path` directory now captures every test again (#548).**
  The coverage cache key held only the `.rb` files under each `load_path` directory. A test that reads a YAML or JSON file there could reach other source lines after an edit, and the run reused the old map, so a mutant could run without a test that covers it, with no message. Since #595 git saw such an edit below the project root, but not in a directory outside it, not in a file that git ignores, and not in a project with no git.
  The key now holds every file under each `load_path` directory, dot files too. It leaves out the run's sources and tests (their own checks apply), a `.git` folder or file, Mutineer's own files (the cache file, the report and the baseline, of this run and of the run that saved the map), and the files in a folder reached through a symlink, which the cache does not enter (#602).
  Mutineer reads and hashes all those files on every run, so a large data folder there adds read time. A file that a test run or a tool writes into a `load_path` directory, such as a report, a log, `.DS_Store` or an editor swap file, now makes the next run capture every test. When git ignores that file, or the directory is outside the project root, no line on stderr says why. Keep such output out of `load_path` directories (#603).
- **A coverage map saved by an `--only` run now equals the map of a run without `--only` (#596).**
  Under `--strategy redefine` with `--rails` or `--boot`, Mutineer loads the class of each subject in the parent before the capture, and `--only` narrowed that list. The other classes then loaded during a test, their class-body lines went on the map, and a later run without `--only` reused that map (on the fixture Rails app: 95 keys in place of 47).
  The run now loads the class of every subject in the sources, with or without `--only`, so an `--only` run boots a little slower. The cache key now also records that preload, so a `reload` run no longer reuses the map of a `redefine` run in the same cache folder, or the reverse: the `reload` map lists the lines that a class body runs inside a test, and the `redefine` map does not. Before, a `reload` run after a `redefine` run could score such a line `no_coverage`. `--coverage-from` refuses a capture made with the other strategy (exit 2). The first in-process `--rails` or `--boot` run with `redefine` after the upgrade captures every test. Both runs save the same map, and an `--only` run gives its subject the verdicts a full run gives. Before, a mutant that a class body of another source ran while it loaded could be `killed` or `survived` under `--only` and `ran_at_load` in the full run. Now it is `ran_at_load` in both; real kills for such mutants are #507.
- **A source or a test edited while the coverage capture runs is captured again by the next run (#604).**
  The cache takes the fingerprints of the sources and the tests when it saves the map, after the tests ran, and of each loaded Ruby file when the test that loads it is captured. An edit to one of them after that point, during the capture or the clean check, was saved as current, so the next run reused a map built from the old text, with no message.
  The saved map now lists each source and test that changed between the start of the run (before the app boots) and the save, and the work-tree record of #595, taken before the run, catches a loaded Ruby file that the cache saved as it is now. In both cases the next run captures every test and prints `[mutineer] coverage cache: <path> changed while the last run was in progress; capturing every test.` A body edit between two runs still recaptures only the tests of that source.
- **A folder source no longer reads a test folder below it as sources (#554).**
  With `--test`, `mutineer run packs --test packs/catalog/test --format json` loaded the pack test file as a source and scored it.
  Its mutants were `no_coverage`, and Minitest output followed the JSON report on stdout, so the report did not parse.
  The same happened for any folder with a test folder below it, such as `gems` or the project root `.`, and for a test beside its source in the `--test` list.
  Now, in `mutineer run`, a folder source leaves out a `test` or `spec` folder that sits beside an `app` or `lib` folder, and each file of an explicit `--test` list that was not typed as a source.
  Stderr prints one line: `[mutineer] folder sources: left out N files, such as <path> (...)`. To keep the files of such a test folder, type that folder too. A file of the `--test` list that a folder source yields is always left out.
  Without `--test`, `summary.unpaired_sources` and `summary.unpaired_mutants` fall, because those test files are no longer listed as unpaired sources.
  A run whose folder sources held only such files now exits 2 with `run requires at least one source file`; before, it exited 0 with a wrong report.
  An `ignore:` entry for a mutant of such a test file now shows as unmatched; delete it.
  With `--test`, the test-file guard now also refuses a typed `test_*.rb` file inside such a test folder, such as `packs/catalog/test/models/test_item.rb`.
  A test in another place, such as `tests/` or a test folder inside `lib/`, is still read as a source, and so is a file of a `--test` folder under `--test-command`. A folder outside the project root, such as `../other/lib`, is not filtered (#599).

- **Reload no longer scores a method `survived` when a second load skips its definition (#529).**
  A constant set with `||=` (`Cell ||= Struct.new(:x) do ... end`), or defined under `unless defined?(Cell)` or `if !defined?(Cell)`, does not run again when `--strategy reload` or `--daemon` loads the mutant file.
  A mutant in a method there was never loaded and scored `survived`.
  Such a method is now `unplaceable` under reload, counted in `summary.unplaceable`. `--strategy redefine` and `--test-command` run it.
  The guard rule applies only when the guarded code writes the tested constant or opens that class or module. Names match by their last part.
  A `||=` inside a `->` lambda that the file stores in a constant, in a file that names none of its stored lambdas anywhere else, such as `FACTORY = -> { Cell ||= Struct.new(:x) do ... end }`, does not run while the file loads, so its methods reload as usual (#615). This holds only when the write is a statement whose value nothing reads (not the last statement of a body, block or `begin`, and not inside an expression such as `when (FACTORY = -> { ... })`), and the file's code outside its stored lambdas makes no method call other than `require`, `require_relative`, `attr_*`, a visibility call, `private_constant`, `freeze` or a class builder (`Struct.new`, `Data.define`, `Class.new`). Any other call, an `alias`, or a name of any stored lambda anywhere else in the file could reach a lambda while the file loads, so such a method stays `unplaceable`, as does one in a `lambda` or `proc` block or in a lambda held in a variable. Another file or boot code that calls the lambda before the mutant load is not seen, as for other state that other files set: that call sets the constant first, so the mutated class is never built, and a mutant there can score a false `survived`. Use `--strategy redefine` or `--test-command` for an app that calls such a lambda at boot.
  After the upgrade, `survived` can fall and `unplaceable` can rise for such a file, so a score and a `--threshold` result can change.
  The shapes are in 0 of 47,030 Ruby files of 744 gems and in 0 of 482 files of the Fizzy sample app and Mutineer's `lib/`.
  Still open: other guards, such as `return if defined?(Cell)` at the top of a file (#573).
- **Reload no longer adds the condition of a conditional `skip_callback` a second time (#543).**
  A class body that skips a callback from a concern or a parent with `if:` or `unless:`, such as `skip_callback :save, :before, :stamp, if: :quiet?` or `skip_before_action :check, only: :index`, ran that skip again on each mutant load.
  The callback then carried the condition twice, so the condition ran twice, and a test that counts its calls failed for every mutant of the file.
  The reload now drops a conditional skip when the class and its subclasses still have the callback they had before the load. Checked with ActiveSupport 7.2, 8.0 and 8.1.
  When a file runs such a skip through its own method while it loads, each method of that file that makes a skip, or that gives the skip its filter or condition, is now `unplaceable` under reload, because the dropped call would not carry its mutant. `--strategy redefine` runs it.
  After the upgrade, `killed` can fall and `survived` can rise for such a file, so a score, a `--threshold` result and a `--baseline` new-survivor list can change.
  The gem corpus has 26 skip calls in 47,030 files, 2 with a literal condition. Fizzy has 8, 1 with `only:`. No method of Fizzy or Mutineer gets the new mark.
  Still open: a subclass in the same file that adds the callback again before the skip, and a skip made through `send` (#578).
- **Reload keeps the class of every constant that a literal class builder sets, such as `Point = Struct.new(:x) do ... end` (#528).**
  `--strategy reload` and `--daemon` built a new class on each mutant load. A subclass or an instance in another file kept the old class, so a mutant in the block survived falsely, and a test that compared classes failed for every mutant.
  Now the reload keeps the class that the constant already has, for `Struct.new`, `Data.define` and `Class.new` with literal arguments.
  A block with no parameter, made of method definitions on the class or `self` (not `def Other.m`, and not a hook such as `method_added` or `inherited`), constant assignments that read nothing of the class and build no new object, `attr_reader`, `attr_writer`, `attr_accessor`, visibility calls and nested `class` or `module` statements, runs again on that class, so its methods get real verdicts. This includes the methods that 1.10.0 marked `unplaceable` for a superclass constant (#503).
  A block with any other statement, such as `alias_method`, `include` or `delegate`, does not run again, and its methods are `unplaceable` under reload (#576). `--strategy redefine` runs them.
  A constant is not kept when the file assigns it twice, or may change it in a way that is not safe to repeat. That holds when the file names it anywhere other than in `Point.new`, `Point[...]`, `Point::NAME`, `Class.new(Point)`, a superclass, or a `class Point` statement whose body the block rule above accepts. So `Point.freeze`, `Alias = Point`, or a `class Point` or `class Point::Inner` statement with `alias_method` stop the reload from keeping it, and so does, anywhere in the file, a call such as `x.class_eval`, `x.alias_method`, `x.define_method`, `x.include`, `x.prepend` or `x.extend`, a `send` with a computed method name, an `eval`, `instance_eval`, `class_eval` or `module_eval` with a string, or a `class << expr` statement with an unsafe body whose expression is not a constant or `self`, because a kept class would get that change a second time and an `alias_method` chain would make the method call itself. Reload then builds that class again on each load, as before #528.
  A constant is not kept either when the file assigns it in code that can run again, at any depth: a lambda, a block other than the block of a class builder (or such a block with a `redo`), the condition or body of a `while` or `until` loop, the body of a `for` loop, or the body and rescue of a `begin` or a `rescue` modifier whose own rescue has a `retry`, such as `FACTORY = -> { Point = Struct.new(:x) }`. That code builds a new class on each run, and a kept class made each run after the first return the first one, so a test that compared two calls failed for every mutant (#614). Such a constant keeps its text, as before #528. None of the 858 kept constants in the gem corpus is assigned in such code. A block that runs once while the file loads, such as `tap`, counts too (#622).
  When a class statement of the same file inherits from such a constant, which 1.10.0 kept (#503), each mutant of the file that loads now scores `error` with "superclass mismatch" (#527, #575). In the gem corpus, 16 files have this shape, in two gems (RuboCop's `variable_force/branch.rb` calls `Base.classes`).
  After the upgrade, `survived`, `killed` and `unplaceable` can each rise or fall for such a file, so a score, a `--threshold` result and a `--baseline` new-survivor list can change.
  858 such constants are kept in 47,030 Ruby files of 744 gems, and 303 of their 330 blocks run again. Reload does not keep 399 other such constants, which the same files may change.
  When another file changed a kept class (a method it defined or aliased, such as `class Point` with `alias_method` and a new `def y`, a visibility it set, or a method it removed), a second run of the block would undo that change, so that mutant scores `error` instead of a false kill (#585). A `method(:alias_method)` call with a receiver, or a `method` call with a computed name, stops the reload from keeping the file's constants, as `send` does.
  Still open: a builder with an argument that is not a literal, such as `Class.new(Base)`, and `Module.new` (#575).
- **Reload leaves a superclass as written when it can name a stale class (#533).**
  A superclass call that reads a variable, a constant that the same file builds again, or a method that the same file defines (also through `send(:name)` or `method(:name)`, or a `send` or `method` call with a computed name in a file that defines a method), such as `class Row < Class.new(base)` or `class Point < point_base`, kept the old parent while the file built a new class. A mutant in that class survived falsely.
  Such a superclass now keeps its text. When the call builds a new class, every mutant of the file that loads scores `error` with "superclass mismatch" (#527). An errored mutant is in `no_verdict`, so a `--threshold` gate that passed on false survivors can now fail.
  What to do: run that file with `--strategy redefine`, or assign the class to a constant with a literal builder (`Fields = Struct.new(:v)`), which reload keeps (#528).
  A constant that holds only literals, such as `FIELDS = %i[a b].freeze`, does not count. A local variable does count, also when it holds only literals. A method call counts by name, with any receiver, except the `Struct.new`, `Data.define` or `Class.new` call itself.
  The rule matches 0 of 2,064 call superclasses in 47,030 Ruby files of 744 gems.
  Still open: a superclass that reaches a rebuilt class through another file or a registry (#574).
- **A UTF-8 source with an invalid byte in a comment no longer stops the run (#538).**
  `JobPlan.suppress_map` matched the `mutineer:disable-line` marker against the raw comment text and raised `invalid byte sequence in UTF-8`, so `mutineer run` exited 2 for a file that Ruby loads.
  It now matches the marker on the comment's bytes, and the line counts of the run and the report read bytes.
  A marker with an invalid byte after it, before a `--` reason or the end of the comment, is ignored, with a warning, so it cannot silence an operator the user did not name.
- **A hand-edited run cache with a bad timing is a cache miss, not a backtrace (#546).**
  A `coverage.json` in the cache directory with a string, infinite or negative timing raised in test ordering.
  The run now captures again instead. `--coverage-from` also rejects a negative timing.
  A failed test file with a timing far below the fastest one no longer raises `Math::DomainError` in test ordering either.
- **A JSON entry for a source path that is not valid UTF-8 carries a `diff_base64` that applies (#532, partly).**
  `diff` prints such a path as `\xNN`, so no patch named the real file. `diff_base64` now names it by its own bytes, and `git apply --unidiff-zero` finds it. With a credential configured, such an entry has no `diff_base64`, because the path bytes cannot be checked for it (#540).
  A file with a `working-tree-encoding` Git attribute and an invalid byte on a changed line still has no patch that applies. The same holds for such a file whose path is not valid UTF-8. Those limits stay open in #532.
- **The PostgreSQL run lock is never free while a run moves it from exclusive to shared (#556).**
  A `--rails --daemon` run on PostgreSQL takes the exclusive run lock, copies its worker databases, and then shares the lock.
  Before this fix it released the exclusive lock first and asked for the shared lock second.
  For that moment no session held the lock.
  A second run on the same test database could take it there and copy its own worker databases over the first run's. Both runs could then score mutants against the same databases, with no message.
  The run now takes the shared lock on the same session before it releases the exclusive one.
  A second run that asks in that moment now stops with `another Mutineer run is using <base>`.
  A run on its own does not change.
  MySQL keeps a guard lock across that step, so it did not have this window.
  On SQLite a probe found no free moment on macOS and Linux, but the kernel does not promise one. Other systems are not checked (#416).
  The other run lock limits are unchanged (#416).
- **MySQL worker database setup now reports the first error and closes the session when the session is lost during the copy (#571).**
  The cleanup released the lock names with no guard, so a release that raised skipped the close and replaced the first error.

## [1.10.0] - 2026-11-24

### Added

- **`since_paired_tests` runs only the tests of the changed sources under `--since` (#496).**
  Turn it on with `since_paired_tests: true` in `.mutineer.yml` or with `--since-paired-tests`.
  An in-process or `--daemon` run under `--since` then uses only the test files paired with the sources that have a mutant on a changed line: their convention tests and the tests of each matching `tests:` map entry.
  Every source still loads, and the jobs, the mutant ids and the report's source list do not change.
  It is off by default, so no run changes without it. That includes a GitHub Action run on a `pull_request` event with default inputs.
  A mutant that only a test of an unchanged source kills shows as `survived` or `no_coverage`. A mutant that only such a test covers, and does not kill, shows as `no_coverage` instead of `survived`, which is outside the score, so a narrowed `--threshold` gate can pass where a full run fails. Use a full run for a `--threshold` gate you rely on. A `--baseline` run (flag or `baseline` key) does not narrow, so its new-survivor check sees that mutant as `survived` (#552). Run the same command with `--no-since-paired-tests`, and if the mutant is killed there, add that test to the `tests:` map for the changed source.
  `--test`, `--test-command`, `--baseline`, and `--coverage-from` on an in-process `--rails` or `--boot` run keep the full test list, and stderr says the setting has no effect. A run that ignores `--coverage-from` still narrows. A dry run is not changed.
  The test list is part of the coverage cache key, so a narrowed run never gets a full cache hit on a full-run map. Partial recapture can reuse the entries of the tests it kept, when the tests it dropped pair with no source by convention. The narrowed run then saves its map over the full-run one in the same folder. Pass `--cache-dir .mutineer/since` to keep both.
  No rate of lost kills is measured yet. A self-run on Mutineer's own `lib/` for pull request #525 ran 3 of 37 test files in 4.0 s, but its full run exited 1 after 164.6 s, so the two could not be compared (#553).
  The limits are in #552. Making it the default is #553 (2.0).
- **A source in a `packs/` folder pairs with the test in its pack (#494).**
  `packs/catalog/app/models/item.rb` can pair with `packs/catalog/test/models/item_test.rb` or `packs/catalog/spec/models/item_spec.rb`.
  The rule applies to a source at `packs/<pack path>/app/` or `packs/<pack path>/lib/`, only when the other rules find no test.
  Inside the pack, the same rules apply with the pack folder as the root: split tests, `test/lib/`, the concern namespace path, and a longer source keeping its file.
  Existing convention pairs stay the same.
  An app with no `packs/` folder does not change.
  Before this, a pack source with no `tests:` map entry was skipped and added no score.
  The skip line was `no test found by convention`.
  A pack source that was skipped can now run.
  That can change a score or a gate.
  `--baseline` treats new survivors as new.
  Refresh the baseline.
  See `docs/ci.md`, "Refresh the baseline".
  With `use-bundler: false`, an Action with an empty `version` installs the latest gem.
  Pin `version`, or refresh the baseline, before the next run.
  A `tests:` map entry still adds its tests to the pack tests. A pack source that the map paired with other tests, such as integration tests only, now also runs its pack tests. An app whose map entry for each pack already names that pack's test folder runs the same tests. The pack test now runs first for each mutant of its source. A standalone run can rebuild its coverage cache once. A suite that depends on test order can give a different verdict.
  A failed test marks a pack source `uncapturable` only when pairing gives the source that test. A same-named test elsewhere, also one given with `--test` or a `tests:` map, no longer marks it, so its uncovered mutants show `no_coverage`.
  Pass the source folders, such as `packs/*/app`. A source folder that holds test files, such as `packs`, lists each test file as an unpaired source.
  Pack roots other than `packs/`, a `{path}` placeholder for the `tests:` map, and the other limits are in #554.
- **`load_path:` in `.mutineer.yml` and `--load-path DIR` (short `-I DIR`) put directories on `$LOAD_PATH` (#491).**
  A suite that needs an extra directory, such as `test/support`, set it with `RUBYOPT=-I` before. `--daemon` does not pass `RUBYOPT` or `RUBYLIB` to the app (#100), so every mutant of such a suite scored `error` there.
  The value is a directory or a list of directories, relative to the project root or absolute. Repeat the flag for more. The command-line list replaces the file's list, unlike `ruby -I`, which adds.
  Mutineer puts them on `$LOAD_PATH` before it loads the boot file, the sources, the `require:` files and the tests, in-process and under `--daemon`.
  Ruby searches them in the written order, after the test-helper directories Mutineer finds itself. With no boot file, `lib` comes first. That order holds from before the boot file and the sources load, also when Bundler or `RUBYOPT` already put `lib` or a test-helper directory on `$LOAD_PATH`.
  A path that is not a directory exits 2 with `mutineer: not a directory: <path> (<origin>)`. A blank entry, or a value that is not a string or a list of strings, exits 2.
  `--test-command` does not use the directories and does not check them; it warns (#535). A blank entry or a wrong shape still exits 2 there. The daemon still drops `RUBYOPT` and `RUBYLIB`. The directories travel in its boot config.
  The coverage cache key holds the directories in the written order and every `.rb` file under them, except the run's sources and tests. So a reorder (#536), an edit to a file in a directory outside the project root (#539), and a new file that shadows one in a later directory (#544) each capture every test again. Mutineer reads those files on every run, also on a cache hit, so a large directory adds read time. Other files there, such as YAML data, are not part of the key (#548).
  A run without the setting keeps its `$LOAD_PATH` and its coverage cache.
  `--l` and `-l` now stop with "ambiguous option" (`--list-operators` or `--load-path`); before, they listed the operators. Use `--li` or the full name.
- **Reload warns when a class runs a callback more than once (Refs #479).**
  Reload keeps both copies of a callback when it cannot tell which old copy a new one repeats, for example the same `before_save(&:stamp)` in a concern and in the class body.
  A test that counts callback runs or errors can then kill every mutant of that file falsely.
  After a `--strategy reload` or `--daemon` run, stderr names each class whose own callback count grew, once for each class and file, and says how to check those kills.
  The warning changes no verdict, no score and no exit code. `--format json` lists the same classes in `summary.callback_growth` (#505).
  The six cases in #479 remain. The full fix is the full-reload strategy (#389).
  A class body that calls `define_callbacks` itself now keeps its chain on reload (#504), so such a class can show here too. A class body that calls `reset_callbacks` still loses a concern's callback, and this warning does not see that (#530).
- **`killed[]`, `unplaceable[]` and `ran_at_load[]` entries in `--format json` carry `diff` (#498).**
  It is the same unified diff a `survivors[]` entry gives, so a consumer can match a killed mutant by its change, or run an unplaceable or ran-at-load mutant itself, without patching private reporter methods.
  It is in every report, with no flag. A report whose mutants are mostly killed is about twice as large: on Mutineer's own self-check run, 233 killed diffs added 52,242 bytes to a 53,464-byte report.
  The JSON `schema_version` is now `1.11`.
- **Entries with a `diff` carry `diff_base64` when the text is not the exact patch (#518).**
  For a source whose magic encoding is not UTF-8 or binary and a non-ASCII changed line, an invalid byte or a byte with no Unicode mapping on a changed line, or a binary-tagged source whose changed line is not UTF-8, `diff_base64` holds the patch in the file's own bytes, as one line of standard base64. `git apply --unidiff-zero` accepts the decoded bytes.
  To apply any entry: for a file with a `working-tree-encoding` Git attribute use `diff`; else decode `diff_base64` when present; else use `diff`.
  A byte with no Unicode mapping (such as `0xA5` in ISO-8859-3) on a mutant's line no longer stops the report with `Encoding::UndefinedConversionError`: `diff` prints it as `\xNN`.
  The key and `diff_encoding` are absent when the change may hold a credential: redaction would change the text or the bytes, or a credential is configured and the bytes are not valid UTF-8. This holds under `--output` too. Such an entry has no exact patch (#540). A UTF-8 source with an invalid byte still stops the run before the report (#538).
  A project whose files are valid UTF-8 gets no new key. A source path that is not valid UTF-8 still cannot be applied (#532). Additive key (schema `1.11`).
- **`summary.callback_growth` in `--format json` lists the classes that the reload callback warning names (#505).**
  Each row is `{ class, file }`, sorted by file and class, so a JSON-only tool can see which kills of a file a repeated callback may have made false.
  `[]` means that the run logged no growth, and a run that does not reload has `[]`. `null` means that a reload or `--daemon` run could not create its log, so it checked nothing.
  `[]` is not proof that no class grew: a check that fails inside a mutant's child logs nothing (#531).
  No verdict, score, count or exit code changes. Additive key (schema `1.11`).
- **`no_verdict[]` entries in `--format json` carry `diff` (#526).**
  An errored, timed-out or uncapturable mutant's entry has the same `diff` (and `diff_encoding`) as a `survivors[]` entry, so a consumer can run that mutant again itself, for example after a container's memory limit killed its child.
  An entry with no mutation, such as a failure before the fork, has `diff: null`.
  Each entry with a diff grows by about 224 bytes (the #498 measure: 52,242 bytes for 233 diffs).
  `uncapturable[]` entries stay as they are. Additive key (schema `1.11`).
- **The JSON report and the human summary show timing (#495).**
  `--format json` has a top-level `timing` object: `total_seconds`, `boot_seconds`, `coverage_seconds`, `clean_check_seconds` and `mutants_seconds`, with `null` for a phase the run did not have.
  Each `survivors[]`, `killed[]` and `no_verdict[]` entry has `seconds`, the wall-clock time of its run, so slow tests and timeouts near the limit show.
  The human summary of a run with results prints a `Time:` line.
  The values change from run to run, so the JSON report is byte-identical for the same results except `timing` and `seconds`, and a refreshed baseline file now always differs.
- **The GitHub Action step summary shows unpaired sources (#481).**
  When `summary.unpaired_sources` is above 0, a line below the score table gives the unpaired mutants, the sources with no paired test, and the sources whose mutants were not counted.
  Those mutants are not in the score, so a high score no longer hides them.
  A report from a CLI older than 1.9.0 has no such key, and the line stays out.
  No Action input or default changes.
- **`survivors[]` entries have `diff_encoding` for a non-UTF-8 source (#510).**
  The JSON `diff` is UTF-8, so `git apply` rejected it for a source with `# encoding: EUC-JP` (or `Shift_JIS`, `ISO-8859-1`) and a changed line with non-ASCII text.
  The entry now has `diff_encoding`, the source's encoding. Transcode the hunk lines to it, and `git apply --unidiff-zero` accepts the patch.
  The exception is a file with a `working-tree-encoding` Git attribute: Git applies the UTF-8 form there, so use `diff` as it is.
  The key is absent for a UTF-8 or ASCII source, for an invalid or binary-tagged one, and when a changed line does not convert back to its own bytes (some Windows-31J characters), where no transcoding can restore the line. For an invalid, lossy, or binary-tagged source, `git apply` still rejects the diff when the changed lines hold bytes that cannot be restored. Such an entry carries `diff_base64`, the exact patch (#518). A diff whose changed lines are all ASCII still applies. See `docs/json-schema.md`.
  The same key is on a `killed[]`, `unplaceable[]` or `ran_at_load[]` entry, which carries `diff` (#498).
  Additive key (schema `1.11`).

### Changed

- **`collection_method` declines more truthiness-only reads (Refs #501).**
  A condition that only tests the value no longer gets a swap for `each`, `map`, or a `select` or `reject` with an inline block (not `&blk`) and no arguments.
  That covers a call nested in a larger condition: `if a && xs.each { }`, `if (xs.each { })`, and `if xs.each { } || a`.
  Those mutants were equivalent, so the run now counts them as declined.
  On Mutineer's own `lib/` the count does not change: 525 swaps and 119 declined, before and after.
  The score can rise a little, and the mutant count falls, when `collection_method` is selected and your code has such a condition.
  A swap that is declined no longer takes a position: the ids of later swaps of the same name in that method can shift, so a saved `ignore:` entry or baseline can then match a different mutant without a warning. Check those entries after you upgrade. `STABILITY.md` names this as an exception, and #508 tracks the general fix, planned for 2.0.
  In a condition, an `each` or `map` call with arguments or with a `&blk` argument, and a `select` or `reject` on a bare `ENV` or `IO`, keep their swap. A bare statement such as `xs.each(1)` is still declined, as before.
  A custom method named `select`, `reject`, `each` or `map` that returns `false` or `nil` can differ, and the check does not see the class.
  The other limits in #501 stay open. See `docs/equivalent-skips.md`, "Collection method".
- **`collection_method` skips more equivalent swaps, and keeps a stored lazy enumerator (#468).**
  It now declines `select` / `reject` (no arguments), `first` / `last`, and `min` / `max` (no block) when the call is a statement of its own and its value is discarded. `all?` / `any?` still swap.
  It also declines `each` / `map` when only its truthiness is read: an `if`, `unless`, `while`, `until`, or subjectless `when` condition, or the left side of `&&` / `and`.
  A local variable that the same method assigns from a `lazy` chain keeps its `each` / `map` swap.
  Declined swaps count in `summary.declined_by_operator`.
  On Mutineer's own `lib/`, the new rules decline no extra call (118 of 347 `each` / `map` calls were declined before and after, and none of the six other names gained a decline).
  A run with `collection_method` can report fewer mutants. Mutant ids number only the emitted swaps, so the id of a later swap of the same name in the same method can change. A baseline or `ignore:` list can need a refresh.
  The limits that remain are in #501. See `docs/equivalent-skips.md`, "Collection method".
- **126 private methods of `Mutineer::CoverageMap` moved into eight modules
  (#201).** They now live in `lib/mutineer/coverage_map/`, in the modules
  `FailedTestBlame`, `CaptureReuse`, `Capture`, `Cache`, `SkeletonDigest`,
  `Recording`, `CleanCheck` and `ChildScripts`. `CoverageMap` includes each
  module. Each method keeps its name, body and private visibility. The public
  methods, the constants, the constructor, the path helpers and three script
  helpers that read `__dir__` stay in `lib/mutineer/coverage_map.rb`. The
  public API, the coverage cache format, CLI output and the JSON report do not
  change.

### Fixed

- **A one-worker `--rails --daemon` run keeps its run lock while its worker daemon respawns (Refs #416).**
  A `--rails --daemon` run with one worker (`--jobs 1`, `--fail-fast`, a run with one mutant, an app with a second database that `shared_databases` does not list, or an app whose databases Mutineer cannot list) quit its first daemon once the worker daemon had booted.
  When that worker crashed, no process held the run lock until the new worker daemon had booted, so a second run on the same test database could start in that window.
  The first daemon now stays up until the run ends, on SQLite, PostgreSQL and MySQL.
  The cost is one more booted copy of the app, with its coverage data, in memory during the mutant phase of every one-worker `--rails --daemon` run. It adds no boot and uses no CPU.
  A `--boot` run without `--rails` takes no database lock, so it still quits its first daemon once the worker daemon has booted.
  A parallel run still quits its first daemon once its worker daemons hold their locks. While all of its worker daemons are down at once, it holds no lock (#416).
- **A `--rails --daemon` run whose first daemon did not boot now takes the run lock and copies its worker database (Refs #416).**
  When the first daemon failed to boot with an error, the run went on with one worker daemon. A boot timeout still stops the run, with no fallback. That daemon took only the shared lock, so two such runs on the same test database did not stop each other. On PostgreSQL and MySQL it also copied no worker database.
  The one worker daemon of such a run now asks for the exclusive lock, copies its worker database, and then shares the lock, as a first daemon does.
  When another run holds the lock, the run exits 1 with `mutineer: daemon failed to boot under the app bundle: RuntimeError: another Mutineer run is using <base>`.
  On PostgreSQL and MySQL this run now copies its worker database. Before, it used the copy an earlier run left, or none. It needs the same database rights as a normal run, and it exits 1 when the copy fails.
  On SQLite the worker file was already copied on first use, so only the lock changes.
  Like a normal run, such a run now exits 1 at boot when Mutineer cannot copy its database: an adapter other than SQLite, PostgreSQL or MySQL, or MySQL older than 8.0. Before, it booted without a copy, and on an adapter Mutineer cannot route each mutant scored `error`.
  When that one worker daemon crashes, the run holds no lock until the new daemon has booted. The new daemon asks for the lock again and copies the worker database again. So the run stops with the lock message if another run took the lock, and on PostgreSQL and MySQL it exits 1 if that copy fails, for example while another session uses the PostgreSQL test database (#416).
- **A `LoadError` while a `--rails` daemon sets up worker databases fails the boot (Refs #416).**
  This covers every daemon's schema file lookup, the lock of every worker daemon, and the copy of a PostgreSQL or MySQL worker database at boot. A SQLite file is copied later, when a mutant first uses its slot.
  The run exits 1 with `mutineer: daemon failed to boot under the app bundle: LoadError: <message>`. When the first daemon fails this way, the run first prints `daemon coverage map unavailable` and starts its one worker daemon, which then fails with the same line.
  Before, the daemon printed `worker-DB routing unavailable` and went on with routing off. A worker daemon then ran mutants against the app's own test database, and a first daemon skipped the copy when the run asked for it.
  Only a `LoadError` from loading Mutineer's own worker-database file still turns routing off, as before.
- **`docs/rails-setup.md` lists the run lock limits that stay open (Refs #416).**
  A run without `--daemon` takes no database lock. A run takes its lock after its boot file and `--require` files have loaded. A parallel run whose worker daemons are all down at once holds no lock. A fallback run holds no lock while its one worker daemon respawns. A one-worker run whose first daemon dies after it booted holds no lock while its worker daemon respawns.
  Each limit is tracked in #416. The fifth gap in #416, `file:` URI SQLite names, was already fixed in 1.9.0 by pull request #461 (#412).
- **`--daemon --verbose` shows why a test file's coverage capture failed, with the load note (#517).**
  `--verbose` did not reach the daemon's coverage build, so its `[mutineer] coverage skipped for <file>` warning for a failed fork capture said `fork capture produced no result (re-run with --verbose for the error)`, even under `--verbose`.
  The daemon now gets `--verbose`, and the warning shows the real error, as in-process.
  When that error is `LoadError: cannot load such file` and you set `RUBYLIB` or a `RUBYOPT` with `-I`, the first such warning of a run ends with the same `RUBYOPT`/`RUBYLIB` note as a mutant (#491). Later warnings carry no note.
  The note names only the variable, never its value. `--verbose` does not change the coverage cache digest.
  Without `--verbose`, the warning stays generic and has no note (#537).
- **`--coverage-from` (in-process `--rails` or `--boot` runs only) refuses a capture whose `timings` hold a non-number or infinite number (#513).**
  Before, a hand-edited `coverage.json` with a string timing raised in test ordering with a backtrace.
  Now the run stops with the usual "not the shape a coverage cache saves" reason.
  The same change corrects three stale doc comments in `CoverageMap` (`spawn_script`, `fork_capture`, `exact_failed_test?`).
- **A mutant in a block that a class macro stored before the mutant is `ran_at_load`, not `survived` (#493).**
  A class macro such as `language_field` stores blocks (`validate { ... }`, `normalizes ..., with: ->(v) { ... }`).
  A class that calls the macro while it loads keeps the original blocks.
  A mutant inside such a block then passed every test, because no test ran the mutated code, and it counted as a survivor.
  An in-process `redefine` run with a boot file loads the class of each method in the sources before the mutants, so lazy loading did not prevent this.
  `reload` and `--daemon` gave the same false survivors when the class loaded at boot (Rails eager load).
  The run now adds the reach probe of #345 to a mutant in a block or lambda literal whose call ran at load.
  A survivor that the probe did not see return during a test is `ran_at_load`. A survivor that the probe saw stays `survived`.
  A kill, an error and a timeout do not change. The rule holds for in-process `redefine`, in-process `reload` and `--daemon`.
  `--test-command` does not use it: that backend runs the load again for each mutant.
  On the reported shape (a macro with a lambda and a block, 17 mutants), 5 false survivors moved and the score went from 60.0 to 90.0.
  Three runs on other code moved no mutant: this gem's own gate (3 files, 269 mutants), the checks of the bundled Rails app, and the Fizzy sample (63 mutants, `--daemon`).
  In the first two, no mutant carried the new probe. The Fizzy counts and survivor ids equal the recorded sample.
  The probe now stays inside a block or lambda literal. When it cannot, the mutant gets no probe and keeps its verdict.
  An unreached survivor of #345 in that state is `no_coverage`, as is each unreached survivor of #345 with no probe. A kill, an error and a timeout keep their verdict.
  Effects on a run after the upgrade:
  `summary.ran_at_load` can rise and `summary.survived` can fall by the same number. The `ran_at_load[]` list names each mutant.
  The moved mutants leave the denominator, so this move can raise a score and cannot lower it. A `--threshold` gate that failed on the score can pass.
  When each scored mutant moves, the score is `null`. `--threshold` passes a `null` score when no mutant broke, so exit 1 can become exit 0.
  With `--baseline` and no `--since`, a baseline survivor that is now `ran_at_load` is listed as fixed, as for each 1.x status that leaves the score.
  The completeness gate can go from pass to fail. `attempted` gets smaller with each moved survivor.
  A `--threshold` run fails when more than 1 mutant and more than 10% of the attempted mutants have no verdict.
  Example: 14 killed, 5 survived and 2 errored passes `--threshold 70`. With the 5 survivors as `ran_at_load` it fails, and the message gives the count of mutants with no verdict.
  Limits, all in `docs/json-schema.md`:
  a mutated expression in such a block that no test reaches is `ran_at_load` and no longer `survived`, and so is one that raises into a `rescue` in each test (#286).
  A `def` that reload places from a concern's hook block keeps its 1.9.0 verdict, and so does a block whose call runs only sometimes (#507).
  So does a mutant whose probe cannot speak (#507). That is a probed expression that holds `next`, `break`, `return`, `redo`, `retry` or a call of `raise`, `fail`, `throw`, `exit`, `exit!` or `abort`.
  It is also an expression in the operand of `defined?`, which gets no probe.
  When the macro and its caller are both sources, in-process `redefine` does not kill a mutant that only the stored block runs. `--daemon` with lazy loading can (#507).
  A block in a one-line or endless `def` is unchanged (#389). No JSON key and no status is new.
- **The reach probe keeps the value of `return`, `next`, `break`, `yield` and a command call (#345, found in the review of #493).**
  For a mutated expression that spans lines, the probe text started on a new line.
  After `return`, `next`, `break`, `yield` or a command call with no parentheses, that line break ended the statement.
  The statement then lost its value. For example `return` gave `nil`, and the probe did not record the run.
  Such a mutant could score `killed` because of the probe, or `no_coverage` though a test ran it.
  The probe text now starts on the line of the expression.
  Ten more shapes changed the program and are fixed. After a string that a backslash continues, the probe read as an index call on that string.
  A probe around the regexp of `/(?<name>...)/ =~ s` stopped the assignment of the named captures. The probe now goes around the whole match.
  The probe called `Thread.current`, which failed in a namespace with its own `Thread` constant. It now calls `::Thread.current`.
  A wrapper in place of an assignment target (`x.name, y = 1, 2`) stopped the setter. The probe now goes around the whole assignment.
  In the operand of `defined?`, a wrapper changed the answer. The probe is no longer placed there.
  A test with a strict `File` double, or an RSpec mock of `File.write`, saw the probe's write fail and scored a kill. The probe now writes with `IO.sysopen` and ignores any error from that write.
  A flip-flop inside `&&` or `||` in a condition became a range inside the wrapper. The probe now goes around the whole condition.
  The probe kept its "already written" flag per fiber. A run at load on an enumerator fiber hid a later test run on that fiber. The flag is now per thread, so the clear after load reaches it.
  In a condition, a wrapper made a flip-flop a range and a bare regexp a plain value. Around the body of `begin ... end until c`, it stopped the first run before the check. The probe now goes around the whole statement.
  Before this release only a continuation-line mutant (#254, #289) carried the probe, so only such a mutant in one of those places can change its verdict.
  A `killed` or `error` that the probe caused can become `survived`, so a score can fall and a `--threshold` gate can fail.
  A continuation-line survivor whose probe was around a block literal can become `no_coverage`.
- **Reload keeps the callbacks of a class whose body calls `define_callbacks` (#504).**
  `--strategy reload` and `--daemon` run the class body again. A second `define_callbacks :save` gave the class and each subclass a new empty chain.
  A callback from an included concern, or from a subclass in another file, was then lost, because the concern's `included` block and the other file do not run again. Nothing warned.
  A test that needed that callback failed for every mutant of the file (false kills), and a mutant in a method that only that callback called survived (false survivors).
  Now a `define_callbacks` call during the mutant load skips each chain that the class itself defined before the load. `define_model_callbacks` calls it, so it is covered too. A name that is new to the class, and every call outside the load, runs as Rails wrote it.
  The skip also drops the options of the call, so a mutant in a method that calls `define_callbacks` or `define_model_callbacks` (such as a `job_callbacks` helper the class body calls) would never reach Rails. Such a method, and a method of the same file that calls it by name or through `super`, is now `unplaceable` under reload and counted in `summary.unplaceable` (a later line of a multi-line statement stays `no_coverage`). The match is by name and the whole method is marked, so its other lines, and a same-named method in another class of the file, lose their verdicts under reload. In 1,700 Ruby files (Fizzy `app/` and `lib/`, Mutineer `lib/`, seven Rails 7.2 gems), the rule marks 5 methods, all in Rails' own code, and none in Fizzy or Mutineer. `--strategy redefine` is unchanged.
  The class body's own callbacks still run once where reload can pair the copies. Where it cannot, the #479 warning names the class.
  Checked with ActiveSupport 7.2.4, 8.0.5 and 8.1.4.1. On a Rails that does not write `_run_<name>_callbacks` on the class, the guard does nothing and the chain is cleared, as before (#530).
  After the upgrade, such a file can show survivors where it showed kills, so a score can fall.
  Still open: `reset_callbacks` in a class body, a body that adds a callback before its own `define_callbacks`, a method that only computes the names or options of a `define_callbacks` call, a call through `send`, `public_send`, `__send__` or `method`, and a caller in another file (#530), and the cases of #479.
- **Reload scores a class whose superclass is a constant that the same file assigns, such as `BaseRow = Struct.new(:v)` then `class Row < BaseRow` (#503).**
  `--strategy reload` and `--daemon` load the mutant file over its classes. The assignment built a new `BaseRow`, so Ruby raised `TypeError: superclass mismatch` for `Row`, and every mutant of the file scored `error`.
  Now the reload keeps the class that `BaseRow` already has, so `Row` reopens with the same parent, and an instance or a subclass in another file still sees the mutant.
  The reload keeps only a value it can prove holds no class the file builds again: `Struct.new`, `Data.define` or `Class.new` with literal arguments, with or without a block. Any other value, such as `Class.new(Fields)` or a builder method of the file (`BaseRow = build_base`), keeps its text, so that file still errors visibly (#527).
  A bare assignment (`BaseRow = ...`) matches a bare superclass (`< BaseRow` or `< ::BaseRow`) in any scope of the file. A path assignment matches only a path superclass spelled the same, so `Base = ...` beside `class User < ActiveRecord::Base` is not kept. `BaseRow = ...` inside `module Billing` with `class Row < Billing::BaseRow` still errors (#527).
  A method inside the kept value, such as one in the block of `BaseRow = Struct.new(:v) do ... end`, is now `unplaceable` under reload, because that block does not run again. `--strategy redefine` runs it.
  After the upgrade, `summary.errored` can fall for such a file, and `killed`, `survived` and `unplaceable` can rise, so a score can change.
  The shape is in 0 of 392 Ruby files of the Fizzy sample app, 0 of 90 files of Mutineer's `lib/`, and 0 of 1,218 files of seven Rails 7.2 gems.
  Still open: the shapes of #527 that error visibly, a `Struct.new ... do` constant with no class statement for it in the same file (#528), and a `||=` constant whose block does not run again (#529).
- **Reload scores a class whose superclass sets a local variable, such as `class Q < (base = Struct.new(:a))` (#512).**
  `--strategy reload` and `--daemon` now keep the live superclass and still set the local, to that same class, so a later line that reads it works.
  Before, every mutant of such a file scored `error` with "superclass mismatch".
  This covers a plain write (`base = ...`), alone or in one pair of parentheses, and a chain (`a = b = ...`).
  A superclass that sets a local in another way (`||=`, multiple assignment, double parentheses, a write deeper in the expression) keeps its text. When its call builds a new class, the file still errors, visibly (#527).
  A superclass that is a bare variable read (`base = Struct.new(:a)`, then `class Q < base`, also in parentheses) keeps its text too, so that file errors, as in 1.9.0, when the earlier line builds a new class (#527).
  A read deeper in the expression (`Class.new(base)`) is still wrapped and can keep a stale parent (#533).
  The unreleased #492 change kept the old parent there, but the earlier line builds a new class on each load, so a mutant in that class's block survived falsely and a later read of the variable killed mutants falsely.
  After the upgrade from 1.9.0, `summary.errored` can fall for a file with a superclass local write, and `killed` and `survived` can rise, so a score can change.
  The shape is in 0 of 392 Ruby files of the Fizzy sample app.
- **Reload scores a class whose superclass is a call, such as `Data.define` or `Struct.new` (#492).**
  `class X < Data.define(:a)` builds a new superclass each time Ruby runs it.
  `--strategy reload` and `--daemon` load the mutant file over the class, so Ruby raised `TypeError: superclass mismatch` and every mutant of the file scored `error`.
  Now the reload reopens a loaded class with the superclass it already has. The class stays the same object, so an instance or a subclass that another file holds still sees the mutant.
  This covers a superclass that is a call, such as `Struct.new`, `Class.new` and `DelegateClass`, and that sets no local variable of the file. A plain local write of such a call is covered too (#512).
  A method inside the superclass call's block (`class X < Struct.new(:a) do ... end`) is now `unplaceable` under reload, because that block does not run again.
  A superclass constant that the same file assigns from a class builder is covered too (#503). The rare superclass shapes of #527 still error when their call builds a new class. A superclass call that reads a class the file builds again, such as `Class.new(Fields)`, or that calls a builder method of the file, keeps the old class, so a mutant in that class can survive falsely (#533).
- **A `--daemon` mutant run now stops at the first failing test (#490).**
  Before this, each daemon fork ran every covering test, while the in-process run stopped at the first failure.
  One failing test already kills the mutant, so the daemon now stops there too.
  This can change verdicts, not only speed.
  Before, a mutant that its first test killed scored `timeout` when all its covering tests took longer than the daemon's 60-second limit per mutant.
  It now scores `killed`, as with `--no-daemon`. `timeout` is outside the score, so the mutation score can change.
  `--matrix` still runs every covering test in-process. `--matrix` with `--daemon` still exits 2.
- **A `--daemon` mutant that cannot load a file now says why (#491).**
  The daemon does not pass `RUBYOPT` or `RUBYLIB` to the app, so a `-I` path set there is missing.
  When a mutant errors with `LoadError: cannot load such file` and you set `RUBYLIB` or a `RUBYOPT` with `-I`, `no_verdict[].details` now names the variable and the `load_path` setting above, and links "Extra load paths" in `docs/rails-setup.md`.
  The note names only the variable, never its value.
- `--dry-run` with `--rails` or `--boot` no longer needs `--test`. The human listing now shows the unpaired source and mutant counts (#410). A real run still needs a test.
- **The random-order warning of `--test-command` sees two more fixed seeds (#368).**
  It reads the minitest-reporters seed line, so a random order there now gets the warning.
  It also reads `--seed N` and `--order rand:N` in `.rspec` and `.rspec-local`, so those no longer give a false alarm.
  Mutineer still only warns and sets no seed. The remaining blind spots are listed in `docs/rails-setup.md`.
- **The 12 known limits of reading `--test-command` output are documented (#342).**
  `docs/rails-setup.md` lists each one and its result.
  The #515 and #516 entries below fix most of limits 4 and 9. #549 tracks each limit that stays open, and the code comments cite it.
  This entry changes no scoring on its own.
- **A `--test-command` crash no longer scores `killed` because of summary-like text away from a line start (#515).**
  When the clean run prints its Minitest or RSpec summary at the start of a line, a mutant run's summary and its `# Running:` line now count only at the start of a line.
  So summary-like text in a Minitest `-v` test name, after a progress dot, or in an indented RSpec example name no longer makes a crash read as a kill, when the run printed its real summary at a line start.
  Such a crash now scores `error`, not `killed`. It counts in `no_verdict[]` and leaves the score, so the mutation score can change.
  With a positive `--threshold`, a run fails with exit 1 when more than one mutant has no verdict and they are more than 10% of those attempted, or when no mutant was scored and one has no verdict.
  A Minitest run that stops after `# Running:` with no summary text after it still scores `killed`, as before (#342 limits 3 and 8).
  Estimate: far below 1 project in 1,000, unmeasured.
  A real kill can now score `error` when a wrapper or interleaved parallel output moves its failing summary off the line start, on exit 1 or after a SimpleCov gate.
  After a SimpleCov gate, a run whose passing summary is only off the line start also scores `error`, not `survived`.
  The reason then says "not at the start of a line". Estimate: below 1 in 100 `--test-command` setups, unmeasured.
  When no summary of the clean run starts a line, such as with a wrapper that prefixes each line, matching stays as in 1.9.0.
  On exit 1, a line-start `# Running:` followed only by passing summary text away from a line start (a `-v` test name before a stop, or a real summary a wrapper moved) also scores `error` with that reason, never `killed`. 1.9.0 also scored it `error`.
  Limits 3, 7 and 8 of #342 are accepted and keep their verdicts. #549 tracks them.
- **A SimpleCov gate that stops a chain of `--test-command` suites scores `error`, not `survived` (#516).**
  With SimpleCov's gate message and a passing summary, a mutant now scores `survived` only when its run printed at least as many summary lines as the clean run.
  With fewer, a suite of the chain did not run and could have killed the mutant, so it scores `error`. The reason gives both counts.
  Such a mutant leaves the score and counts in `no_verdict[]`, so the mutation score can change.
  With a positive `--threshold`, a run fails with exit 1 when more than one mutant has no verdict and they are more than 10% of those attempted, or when no mutant was scored and one has no verdict.
  Turn the coverage gate off for mutation runs.
  Estimate: below 1 in 100 `--test-command` setups, unmeasured.
  When the clean run printed no summary line, the rule stays as in 1.9.0. #549 tracks the cases that still score `survived`.
- **The random-order warning of `--test-command` follows RSpec's option order (#522).**
  RSpec reads `.rspec`, `.rspec-local`, the command, then `SPEC_OPTS`, and the last order option wins.
  Mutineer now reads them the same way. A seed in `.rspec` that a later `--order rand` overrides now gets the warning.
  With `--options FILE` or `-O FILE` in the command, Mutineer skips `.rspec` and `.rspec-local`, as RSpec does.
  The warning now says "found no fixed seed in effect". It is a warning only: no verdict, score, exit code or JSON field changes.
  #549 tracks the blind spots that stay, such as a `cd` inside a wrapper.
- **A red clean check under `--rails` names the failing test and its error
  (#497).** Rails' Minitest plugin removes every `Minitest::SummaryReporter`.
  The clean check built its failure report on one, so under `--rails` the
  "not green" message named the test file but no test, message or backtrace.
  The report now comes from `Mutineer::MinitestFailureReport`, which that
  plugin leaves in place. It applies to the per-file and the combined clean
  check, in-process, `--boot` and `--daemon`.
- **The JSON and HTML reports, and the human report under `--verbose`, name the cause of an errored mutant (#480).** A
  `--test-command` mutant that scores error adds the command's last non-blank
  output line to its `details`, redacted and cut at 500 characters. An RSpec
  example that fails with a database error now writes the same cause line as
  Minitest (#347). The HTML report has an "Errored mutants" section, and the
  human report lists errored mutants under `--verbose`. Each entry has the
  method, `file:line`, operator, id and cause.
- **The `--daemon` coverage build and clean check name a dropped load path
  too (#500).** When the coverage build fails, or the clean check is red,
  with `LoadError: cannot load such file`, the message ends with the same
  `RUBYOPT`/`RUBYLIB` note as a mutant (#491). So does a daemon that fails
  to boot with that error. Before this, those paths printed the bare
  `LoadError`. The daemon's own warning for one test file it could not
  capture gets the note under `--verbose`, on its first such warning (#517).

## [1.9.0] - 2026-11-16

### Added

- **New opt-in operator `rescue_body` mutates `rescue` clauses (#418).**
  It replaces the whole body of each `rescue` clause with `nil`, including a one-statement body.
  It also turns `x rescue y` into `x rescue nil`.
  A re-raise or a `retry` body is mutated too, because `nil` swallows the error.
  An empty body, a body that is already `nil`, `(nil)` or `()`, and an `ensure` body give no mutant.
  A body whose value is discarded and that holds only literals and variable reads is declined, and counts in `summary.declined_by_operator`.
  See `docs/equivalent-skips.md`, "Rescue body".
  Before this, no operator mutated a one-statement `rescue` body.
  The default operator set does not change.
- **`return_nil` reaches a method with a def-level `rescue`, `else` or `ensure` (#418).**
  It replaces the final expression of the body, or of the `else` clause when there is one, with `nil`.
  It does the same for each `rescue` clause. The `ensure` value is not a return value, so it is left alone.
  Before this, `return_nil` gave such a method no final-expression mutant.
  A run with `return_nil` can now report a different number of mutants and new survivors. With `--baseline`, refresh the baseline.
  With both operators, a one-statement `rescue` body gives the same edit twice. The run keeps the `return_nil` mutant, lists the `rescue_body` id in its `copies`, and counts that copy in `dropped`.
  A final explicit `begin ... end` block gets the same mutants as the def-level form, so RuboCop's `Style/RedundantBegin` autocorrect does not change them (#470).
- **`run` says when an `ignore:` entry matches no mutant (#377).**
  The warning names the id and says the list covers only that run's sources and operators.
  The warning does not change the exit code.
  `--format json` lists the ids in `summary.unmatched_ignores`, in file order, each id once.
  `--dry-run` prints the same warning, and `--dry-run --format json` lists the same ids.
  `--since` does not warn about an entry whose mutant is outside the diff: matching happens before the diff narrows the run.
  A run of some files warns about entries those files and operators do not match. The warning says so.
  A source you passed that has no paired test still counts: its entries are not reported as unmatched, and `run` agrees with `run --dry-run` of the same files.
  `--only` skips the check. The list is then empty, which does not mean every entry matched.
  A dropped repeat of an edit counts as matched.
  An old-format id that still matches is not in this list. The old-id warning still names it.
  `mutineer migrate --dry-run` over every source lists entries that match nothing and exits 1.
  That exit code is the CI check, in 1.x and after 2.0.
  The key is part of schema `1.10`.
- **A report names the dropped copy of an edit (#374).**
  When two operators, or one operator twice, make the same change on one
  line, one copy runs and the other is dropped. The JSON report now lists
  each dropped id on the kept mutant as `copies`, on survivors, ignored
  mutants, and the other mutant rows. `summary.dropped` counts them. They
  stay out of `total` and out of the score. `mutineer triage` prints an
  `ignore:` entry for the survivor and for each of those ids, so one round
  writes every entry. An entry still ignores only its own id. The human
  report, the HTML report, the dry run, and the Action summary show the
  count. A dropped copy of an ignored mutant is listed on the kept mutant,
  so that entry no longer looks unused. Both keys are part of schema `1.10`.
- **A source that cannot load alone points at `boot:` (#376).**
  When a source raises `NameError` (including `NoMethodError`) while it
  loads, and the run has no `boot:` file, stderr adds one line. The names
  it needs come from `boot:` or `--boot`, which loads before the sources.
  Listing the entry file as an earlier source also loads it first.
  In that run, `require:` files still load after the sources, so a source
  cannot use them while it loads. With a boot file they load after the
  boot file, and the parent does not require the sources.
  `--test-command` does not load `require:` files. The hint line is absent
  for any other load error, and for a `NameError` in the boot file or a
  `require:` file. A dry run does not load the source, so it does not print
  the line. `--daemon` and `--test-command` do not require sources in the
  tool process, so they do not print it either. `--help` describes `--boot`
  as an app entry point or a gem's `lib/<name>.rb`, and no longer limits it
  to Rails apps.
- **A run counts sources that have no paired test (#381).**
  The report names each skipped source and how many mutants it holds.
  JSON adds `summary.unpaired_sources`, `summary.unpaired_mutants`, and `unpaired_sources[]`.
  The human report, the HTML report, and the dry run show the same counts.
  Unpaired mutants are excluded from the score and cannot fail `--threshold`.
  They join the unrun-share stderr warning, except under `--fail-fast`.
  That warning does not change the exit code.
  Schema version is `1.10`.
  Compare it as two integers, so `1.10` follows `1.9`.
  On Fizzy at `d5b7b749d`, 106 sources and 312 mutants were unpaired.
  The paired run total was 759, so the share was 29.1%.
  On Fizzy at `f220e4832`, 92 sources and 149 mutants were unpaired.
  The paired total was 922, so the raw share was 13.9%.
  After the 10 ignored mutants leave the denominator, the share is 14.0%.
  Mutineer now parses those sources.
  A disable-line warning or a git-diff warning can name them.
  The Action step summary does not show these counts (#481).
  A dry run with `--rails` or `--boot` and no `--test` still exits 2 (#410).
  #349 measured the unrun share (of attempted plus unrun) on Fizzy at `f220e4832`, with Mutineer at `46ee2bb3`.
  A full daemon run with the default operators had 840 attempted mutants, 1 unplaceable, 0 skipped (invalid) and 149 unpaired.
  Without the unpaired mutants, the share was 1 of 841 (0.12%).
  With them, it was 150 of 990 (15.2%), so the warning fired.
  With all 21 operators, the four paired files that can hold an unrun mutant had 24 under redefine and 20 under reload.
  Against the default run's 840 attempted mutants, that is at most 2.8%.
  The 10% limit stays.
  A share above it that comes from unpaired mutants is a true count, not noise.
  The 2 skipped (invalid) mutants in the all-operator runs came from a `literal_mutation` bug that this release fixes (#469).
- **A concern pairs with the test that mirrors its namespace (#379).**
  `app/models/concerns/storage/totaled.rb` can pair with `test/models/storage/totaled_test.rb`.
  That path matches `Storage::Totaled`.
  The `concerns/` path still wins when it has a test.
  Existing pairs stay the same.
  Before this, the concern was skipped and added no score.
  The skip line was `no test found by convention`.
  A concern that was skipped can now run.
  That can change a score or a gate.
  `--baseline` treats new survivors as new.
  Refresh the baseline.
  See `docs/ci.md`, "Refresh the baseline".
  A failed namespace load can move a `--threshold` run from exit 0 to exit 1.
  Those mutants move from `no_coverage` to `uncapturable`.
  A `nil` score with a broken mutant then fails the gate.
  The share of mutants with no verdict also rises.
  With `use-bundler: false`, an Action with an empty `version` installs the latest gem.
  Pin `version`, or refresh the baseline, before the next run.
  With `use-bundler: true`, the Gemfile picks the version.
  A failed namespace test does not mark a concern that has a test at its `concerns/` path.
  A namespace split name pairs under #408.
- **A concern pairs with a split test at its namespace path (#408).**
  `app/models/concerns/storage/totaled.rb` can pair with `test/models/storage/totaled_bytes_test.rb`.
  The `concerns/` path still wins when it has a test that pairs, exact or split.
  A split owned by a longer source does not count.
  A longer source keeps its file when that source pairs with it.
  That includes a longer concern with no test of its own, and a model or `lib/` file of the longer name.
  A model keeps a split file it already pairs with. The concern may use that same file. The model does not lose it.
  A shorter concern keeps a namespace split when the longer concern already has a test at the `concerns/` path.
  The longer concern does not add that file.
  A namespace spec stays the only file. A failed split beside it does not mark the concern.
  Before this, a namespace split name left the concern skipped, with no score.
  A concern that was skipped can now run. That can change a score or a gate.
  `--baseline` treats new survivors as new. Refresh the baseline.
  See `docs/ci.md`, "Refresh the baseline".
  A failed namespace split moves those mutants from `no_coverage` to `uncapturable`.
  On the Fizzy tree measured for #379, no unpaired concern had a namespace split name.
  One of 352 `app/` sources paired with a split file.
- **Mutineer now reports the methods that got no mutants (#386).** A
  method whose body is one `if` with a `rescue` gets no mutant from the
  default operators, and the run did not say so. The dry run summary now
  ends with `no mutants in N of M methods`, and `--dry-run --verbose`
  prints one `no mutants:` line per method. The human report has a
  `No mutants:` row. The JSON report adds `summary.subjects`,
  `summary.unmutated_subjects` and a top-level `unmutated_subjects[]`
  list, and `schema_version` is now `1.10`. A program that calls
  `Reporter#report` without the method counts gets `null` for all three,
  not `0`; the CLI always fills them. An empty run says how many
  methods it found and points to `--list-operators`. Scores, exit codes,
  the mutants that run and the default operators do not change. The
  README names `condition_true` and `condition_false` for these methods.
  For a one-statement `rescue` body, use the new opt-in `rescue_body`
  operator (#418).
- **`mutineer config KEY` prints a resolved setting (#394).** It prints the
  `cache_dir` or `baseline` that `mutineer run` would use with the same
  options and `.mutineer.yml`. It writes nothing. An unknown key exits 2. The
  GitHub Action now asks the installed CLI for these two settings, so it no
  longer copies the CLI's rules. With an older installed CLI that does not
  have the command, the Action uses its own copy of the rules, as before.
- **The JSON report names why a mutant errored (#388).** When the mutant's
  child raises, under `reload`, `redefine` or the daemon,
  `no_verdict[].details` now holds `Class: first message line`, at most 500
  characters, for example `ArgumentError: enum declared twice`. Before, it
  said only `child exited with status 2` or `daemon verdict: error`, and the
  cause was on stderr alone. The line is redacted in the child, and every
  `details` value is redacted again when the report is written.
- **Errored mutants without a raised exception name their cause (#417).** A
  Minitest database connection or lock error puts
  `a test failed with a database error: Class: message` in `details`. An
  RSpec error outside examples uses a fixed line that names that case. A
  `--matrix` early end after a serial database error uses its own fixed
  line. `--test-command` and the human/HTML errored lists stay deferred (#480).
- **A daemon crash names itself in `details` (#388).** A mutant whose daemon
  died or did not reply in time now has `daemon crashed` or `daemon stopped
  answering`, not `daemon verdict: error`.
- **`no_verdict[]` entries gain `operator` and `token` (#388),** as in
  `no_coverage[]`. Both are `null` for an entry with no mutant. Schema
  `1.10`.
- **`.mutineer.yml` accepts a `tests:` map (#382).**
  Each entry names `sources` and `tests` patterns.
  When the run holds a matching source, those test files join the run's test list beside convention-paired tests.
  Coverage still picks the tests for each mutant.
  `--test` replaces pairing and the map.
  A malformed map exits 2; without `--test`, a pattern that matches no file exits 2 (including `--dry-run`).
- **`--test` accepts a file, a directory, or a quoted glob (#380).**
  A directory selects `*_test.rb`, `*_spec.rb`, and `test_*.rb` files.
  It skips `test_helper.rb`.
  A blank value exits 2.
  A directory or glob with no test file exits 2.
  With `--test-command`, an empty directory stays as typed.
  Each expanded directory or glob prints its file count on stderr.
  The Action `test` input accepts a directory.
  A directory needs mutineer 1.9.0 or later.
- **JSON reports list every killed mutant (#361).** `--format json` adds a
  top-level `killed[]` of lean mutant objects (`subject`, `file`, `line`,
  `operator`, `token`, `id`), sorted like `no_coverage[]`. Its length equals
  `summary.killed`. `schema_version` is `1.10`.
- **`--dry-run --format json` prints candidates with stable ids (#362).** The
  document carries `mutants[]` (same lean shape) and a summary with `total`,
  `by_operator`, `declined`, and `declined_by_operator`. Ids match a later real
  run of the same job plan. `--output` writes the file; `--format html` under
  `--dry-run` stays human and warns that the format is unused.

### Changed

- **Behavior change.** An in-process `--since` run with no mutant on a changed line
  skips the coverage map (#396). It no longer boots the app or runs the unmutated suite to say there is nothing to test.
  A red suite or a boot file that fails no longer fails that run.
  A missing `--boot` or `--require` file is still a usage error.
  Thanks to @dannyward630.
- **`collection_method` skips `each` and `map` when the result is discarded (#436).**
  For Enumerable, `each` returns the receiver and `map` returns a new array.
  No test can tell those two apart when that value is thrown away.
  A method of either name on another class can still differ. The check does
  not see the class, so that skip can hide the difference.
  The swap is declined, and the dry run and JSON report count it in
  `declined_by_operator`.
  The last expression of a method, block, or lambda is still swapped.
  So are assignment, an argument, a chained call, `return` / `break` / `next`,
  and a condition.
  A `while`, `until`, `for`, or `ensure` body is skipped, including its last line.
  The value read by string or symbol interpolation, a backtick or `%x`
  command, or an interpolated regexp still swaps. Interpolation calls `to_s`
  on that value, the command runs, and the regexp is compiled, even when
  their result is thrown away. An earlier statement inside the interpolation
  is still skipped. `defined?` does not evaluate its operand, so an `each` or
  `map` inside it is skipped, including a `lazy` chain and an interpolation.
  A hash key still swaps, because insertion calls `hash` and `eql?`.
  The last line of each `rescue` clause, including a later clause, is kept or discarded as its `begin` is.
  A receiver chain that calls `lazy` still swaps, because `Enumerator::Lazy#each`
  runs the block and `Lazy#map` does not.
  A lazy enumerator stored in a variable is still skipped.
  `all?`, `any?`, `first`, `last`, `min`, `max`, `select`, and `reject` are unchanged.
  The operator is not in the default set, so a default run's mutant count and
  score do not change.
  On `lib/` of this repository, 86 of 149 `each` and `map` calls are discarded
  (57.7%).
  The other 313 `collection_method` swaps on `lib/` stay.
  The operator's mutant count there drops from 462 to 376.
  A run that names `collection_method` can report fewer mutants and a different score.
  With `--baseline`, refresh the baseline.
  The report that opened the issue found this mutant in 4 of 23 ignore entries.
  See `docs/equivalent-skips.md`.
- **Behavior change.** A continuation-line survivor that ran is scored (#345).
  Ruby counts one line of a statement. A mutant on a later line is a `:maybe`
  selection (#254, #289): Mutineer runs the tests of the statement's other
  lines, and a kill already counted. A survivor was `no_coverage` even when
  those tests had run the mutated expression, so it left the score. The child
  now writes a sentinel the first time that expression returns during a test.
  That survivor moves from `no_coverage` to `survived`: it appears in
  `survivors[]` and in `summary.survived`, and it leaves `summary.no_coverage`.
  It enters the score. A survivor the sentinel does not record stays
  `no_coverage`, still outside the score, and `summary.no_coverage` still
  counts it. The same rule covers a trailing operator (`&&`, `+`), a method
  chain, a multi-line argument list, a hash entry, and a heredoc
  interpolation, under `reload`, `redefine`, and `--daemon`. A call that runs
  only while the mutant file loads does not count: that write is cleared
  before the tests. A raise inside the expression does not count, so an
  operand that fails before a mutated operator runs stays `no_coverage`.
  Every one of the 24,918 mutants from every operator on this gem's `lib/`
  and `test/fixtures/` either does not re-parse, as before, or wraps. The
  fallback that would leave an unwrappable mutant as `no_coverage` did not
  occur. A score can fall. A `--threshold` gate that passed can fail.
  `--baseline` treats the new survivors as new. Refresh the baseline.
- **A coverage cache hit checks only the tests that cover the sources
  (#398).** Before, a hit ran every `--test` file alone and then all of them
  together. Now it runs only the files that cover a line of the run's
  sources. With the built-in runner, a mutant runs only those files, so the
  other files cannot change a result. `--test-command` builds no coverage
  map, so its clean run still runs every `--test` file. A red covering test
  still stops the run. A file whose last capture failed is captured again
  on each hit and does not also run alone. The together check after a
  fresh capture and with `--coverage-from` also uses the covering files
  only. Mutineer prints one stderr line with the number of files it did not
  check. When no test covers any source line, every file is still checked.
  A standalone run no longer treats a line that ran only while the sources
  loaded as coverage of every test (#426).
- **Behavior change.** On a cache hit, a red test that covers no source
  line no longer stops the run. A fresh capture still stops on it, because
  capture runs every test (#96). So the same red test can stop a cold run
  and pass a warm one.
- **A method-body edit recaptures only the tests that cover that source
  (#421).** The cache stores a run-inputs digest, a skeleton of each
  source, and a fingerprint of each test. When a source changes only
  inside method bodies, and the edit does not move a line or change a
  method that ran at load, the next run recaptures the tests in that
  source's map entries, plus any test file that was added or edited.
  The paired test keeps lines that ran only at load. Recapturing
  another test does not give it those lines, or another source's
  load-only lines. The map matches a full capture. A red covering test
  still stops the run. A class-body edit, an added or removed line, a
  load-time method, a `--require` file, a change to which test pairs
  with a source, or a project file the tests load still recaptures
  every test. A cache saved before this change rebuilds once.
  #421 stays open for files outside the run's sources, and for the
  Fizzy timing check.
- **The error for a test file passed as a source names three fixes (#380).**
  Quote the glob, pass the directory, or repeat `--test`.
- **`--dry-run` exits 2 for a blank `--test` or a directory with no test file (#380).**
  Those values used to exit 0 on a dry run.

### Fixed

- **A clean check that times out is reported as a timeout (#476).**
  The combined clean check runs the files selected for the clean check in one process.
  It had the same deadline as one file's capture, 120 s by default.
  A green suite that took longer was killed and reported as "the unmutated suite is not green (combined suite)", with the seed hint.
  Now the message says the check timed out after N s, that no test failed, and to set `--capture-timeout` above the longest deadline that passed.
  A real failure still says "not green". When one check times out and another file fails, the message names both.
  The combined check's deadline is now the larger of `--capture-timeout` and 1.5 times the summed capture seconds of the files it runs, rounded up.
  A per-file clean check on a cache hit that times out is reported the same way.
- **`literal_mutation` no longer writes `""` over a string that has no quotes of its own (#469).**
  That covers a heredoc line, a part of a `%(...)` or `%Q(...)` string, a `%w[]` or `%W[]` element, and a text part of a regex, a backtick string or an interpolated symbol (`:"a#{x}"`, a `%I[]` element).
  The edit inserted text instead of emptying the string. Some of these mutants broke the parse and were counted as skipped (invalid). The others ran as the wrong edit.
  Each such string is now declined and counts in `summary.declined_by_operator`. A text part of a `"..."` string still mutates, because `""` closes and reopens the string.
  A run with `literal_mutation` can report fewer mutants. With `--baseline`, refresh the baseline.
  On Fizzy at `f220e4832` (392 files in `app/` and `lib/`), `literal_mutation` made 1290 `""` mutants before this change, and 6 of them did not parse. It now declines 147 of them (11.4%) and makes 1143, none invalid.
- **A standalone cache hit no longer checks every test just because each
  test loads the sources (#426).** Standalone capture loads every source
  before each test. The class line, the `def` line, and any other line that
  runs only then were credited to every test, so the clean check kept them
  all. Those lines still count as `ran_at_load`. A test keeps such a line
  when it is a convention-paired test for that source. A `tests:` map entry
  does not count. When the run has no convention-paired test for the source,
  every test keeps the line, so a reload kill is not dropped.
  A line the test runs after the sources load stays credited to that test,
  including the `def` line of a method the test calls. Boot and daemon runs
  already omitted the load lines and do not change. A coverage cache saved
  before this change rebuilds once. So does a cache whose paired tests no
  longer match, including when an exact spec that the run did not select
  appears or disappears and replaces a split test.
  **Score effect.** The exact-survivor oracle does not change. A reload kill
  of a line that runs only at load stays a kill when the convention-paired
  test is in the run (`Catalog.price`, and a hook def the file calls while
  it loads). `--strategy redefine` still reports `ran_at_load` for that line.
  An unpaired test no longer runs that mutant when a convention-paired test
  is in the run.
  A kill that only the unpaired test would have caught can become
  `ran_at_load` or a survivor. The checked fixtures do not hit that case.
  Issue #467 tracks that case and the run with no paired test.
- **A restored subclass skip keeps the reloaded parent conditions (#440).**
  A parent callback with `if:` or `unless:`, and a subclass `skip_callback`
  with `if:` or `unless:`, leave a merged copy on the subclass. Reloading
  the parent appended the new callback and dropped that copy. The reload
  then put the copy back, so the subclass still ran the parent's old
  conditions. The copy is now built again from the reloaded callback, and
  the subclass's own conditions are added the way `skip_callback` adds
  them. A subclass callback that is not that copy stays as it was. So
  does a copy left when the parent callback had no conditions (#414):
  there is no parent condition object to carry, and a subclass callback
  of the same name must not be rewritten. A parent condition that is only
  a symbol, or another interned object, is also left on the old copy. An
  independent subclass callback can name that same symbol, so the symbol
  is not evidence of a `skip_callback` merge. A Proc copied from the
  parent is evidence, and that Proc is carried. Redefine does not re-run
  the class body, so it does not take this path. Reload and the daemon do.
- **A non-ASCII path and a non-UTF-8 source no longer stop the run (#346).**
  With `LANG` and `LC_ALL` unset, a source file, test file, or project
  folder whose name is not ASCII made coverage fail, or the path missed
  its match, so the run stopped or scored those mutants `no_coverage`.
  Those mutants now get a verdict, so a score can change. With `--baseline`, refresh the baseline.
  Paths are read as UTF-8 when the bytes are UTF-8, and as binary
  otherwise, and compared in that encoding. Minitest is given the path
  in `Dir.pwd`'s encoding when those bytes are valid there, and as binary
  otherwise (under `LC_ALL=C` that encoding is already binary). Its
  failure backtrace is retagged the same way, so a killed mutant is not
  reported as an error. RSpec is given the
  path as UTF-8, which its path regexp requires.
  This covers the in-process coverage subprocess, the fork capture used
  by `--rails` and `--daemon`, pairing (including a split test name),
  and `--since` path keys.
  A source file whose magic comment names an encoding (`# encoding: EUC-JP`,
  and the other forms Ruby accepts) is read in that encoding. The comment
  is taken from the first line, or the second after a shebang, within the
  first 4096 bytes. The mutant keeps those bytes, so Ruby can load it.
  The daemon receives the text through JSON, which is Unicode, and writes
  the file back in the encoding the comment names. The comment forms are
  the ones Ruby accepts, including an indented comment and a vim
  `fileencoding` modeline. `# encoding=NAME` with no space is not one of
  them. A file with no such comment is still read as UTF-8. A redefine
  snippet has no comment of its own, so the write adds one when the
  snippet is already in another encoding. The daemon still reads `db/schema.rb`
  as UTF-8. `rails_worker_db.rb` loads on the app's Ruby, which may not
  ship Prism, and requiring Prism there would turn off worker-database
  routing.
- **The clean check and the mutant runs share one RSpec seed, and one order inside a Minitest file (#282).**
  A random RSpec order used a new seed in every process.
  The clean check and a mutant run could disagree, and a hang could score `killed` on one run and `timeout` on the next.
  A random order now uses seed `1` for coverage capture, the clean checks and the mutant runs, unless the suite sets a seed (`--seed`, `--order rand:N`, `SPEC_OPTS`, `.rspec`, or `config.seed`).
  A defined order is left as it is.
  A mutant run now passes each spec file by its real path, as the clean check does.
  RSpec hashes that path into the random order, so a symlinked project root (such as `/var` on macOS) no longer gives the two runs different orders.
  Reading `config.seed` in a spec helper, as the generated `Kernel.srand config.seed` does, does not set one.
  A `config.seed=` in a spec helper, a `--require` file, or the boot file does, and the clean check and the mutant runs keep it.
  The coverage cache includes `SPEC_OPTS` and the project `.rspec` and `.rspec-local` files, so a changed seed there is captured again.
  `~/.rspec` is not part of that cache key.
  Minitest already used seed `1`.
  Classes inside one file were still shuffled with the whole class list, so adding a file changed their order.
  Each file is now shuffled from that seed alone, on the clean check and the mutant runs.
  Files run in the order that run was given.
  A mutant run's files stay in coverage order (paired, then cheapest).
  The combined clean check uses the order the tests were given.
  Those two file lists can differ.
  `--test-command` still sets no seed (#368).
  A coverage cache from another `SPEC_OPTS`, or from a version that did not pin the RSpec seed, is captured again.
- **Direct stderr and stdout hide the `DATABASE_URL` password in more cases (#341).**
  A boot file, a forked test, and a program that test starts inherit a pipe.
  Mutineer copies each line and hides the `DATABASE_URL` password before the
  line reaches the terminal. `abort` in a boot file is included. A line with
  no password is unchanged. A fork that sets `DATABASE_URL` itself is
  redacted in that process. A password that contains a newline stays
  together until a newline follows it or the stream ends, so neither half is
  printed. The daemon does not boot when stderr cannot be redirected. A fork
  whose own copier cannot start writes nothing further. A fork that execs a
  program hands it the parent's pipe, so that output is still shown and
  redacted. If the program would run with a `DATABASE_URL` the parent does
  not know, its output is dropped instead. The same holds for `spawn` and
  `system` when their environment hash sets a `DATABASE_URL` this process
  does not know. That program's own redirects of stdout and stderr are
  replaced too, so an `Open3` capture of it gets no output. Other ways to start a program with its own password, such
  as backticks, `IO.popen`, or a shell command that sets the variable, still
  pass that password through. Shutdown writes every byte already
  queued, including a report a slow reader has not taken yet. The daemon does this in its own process, so a
  password the boot file assigns is hidden even when the tool's environment
  does not have it. `--test-command` output is redacted with the tool's
  `DATABASE_URL` and with `DATABASE_URL` from dotenv files in the project
  (`.env`, `.env.local`, `.env.development`, `.env.development.local`,
  `.env.test`, `.env.test.local`). A double-quoted value may span lines. A
  quote that never closes is a plain value on its own line, as in dotenv. A
  backslash before `$` is a literal dollar. An invalid byte does not stop
  the read. A Ruby process the command starts hides a bare password it
  assigns itself, including one set only in that process (#457). A program
  that is not Ruby ignores that copier, so when that Ruby execs a program
  with a `DATABASE_URL` the tool did not know, the program's output is
  dropped. A password inside a URL is still hidden.
- **Redaction no longer blanks a host, a database name, one character, or a
  common word (#341).** A password that equals the host or the database name
  stays readable outside a URL, as a password that equals the username
  already did. A one-character password (`a`, `1`) stays readable outside a
  URL, so it does not erase that character from every line. The words
  `password`, `test`, `secret`, `postgres`, and the rest of the list in
  `Redaction::COMMON_WORDS` stay readable as bare words. The password is
  still hidden inside a URL and as the value of a `password=` parameter.
  Local and CI URLs often use these words. A production password usually
  does not.
- **A `file:` SQLite name locks the file it opens (#412).**
  `file:storage/test.sqlite3?mode=rwc` takes the same run lock as
  `storage/test.sqlite3` when both names open that file. A second daemon
  run stops with `another Mutineer run is using <file>`. A memory URI
  (`file::memory:` or `mode=memory`) takes no lock. An empty `file:` URI
  is a private temporary database and takes no lock. A relative `file:`
  path is resolved from the working directory, which the daemon sets to
  the app root before the lock. A later `mode` that adds write or create
  access, such as `mode=ro&mode=rw`, is a URI SQLite rejects, so it takes
  no lock. Other run-lock gaps are unchanged (#416): in-process `--rails`
  runs, the lock taken after boot and `--require` files, a prepare daemon
  that fails to boot, and the `--jobs 1` respawn window. A custom VFS that
  does not open the URI path is not covered.
- **An RSpec example's database error scores `error`, and a parallel Minitest
  class follows queue order (#347).** The first failed RSpec example now
  follows the Minitest rule. An Active Record connection or lock error
  (`ConnectionNotEstablished`, including pool timeouts, `ConnectionFailed`,
  `Deadlocked`, `LockWaitTimeout`) scores `error`, on a full run, a stop, and
  `--matrix`. A later example's connection error does not change an earlier
  assertion. On Rails 8, `ConnectionNotDefined` is a code error and still scores
  `killed`. Rails 7.2 raises a plain `ConnectionNotEstablished` for an undefined
  connection, so that mutant scores `error`. Other statement errors, such as bad
  SQL, still score `killed`. A `before` hook counts as the example's own exception. An `after`
  hook does not replace it. The stderr line is the same one Minitest writes.
  With `--matrix`, that example is not a killer and the row stays incomplete.
  There is no `--daemon` for RSpec. Errors are out of the score, so a lost
  connection during a run no longer raises it, and a run that used to count
  the example as a kill can change its score or fail `--threshold`. Refresh
  the baseline when that happens.
  Under Minitest `parallelize_me!`, the first failure is the earliest test in
  the queue, not the thread that finishes first. A serial failure still
  decides, because those classes run first. A mutant that mixed a database
  error and an assertion in one parallel class no longer flips between
  `killed` and `error` across runs. The JSON report names a Minitest
  in-test database error in `no_verdict[].details` (#417). It does not name
  an RSpec example's database error (#480). Active Record 7.2
  reports SQLite `database is locked` as `StatementInvalid`, so that mutant
  still scores `killed` (#347).
- **`--strategy redefine` no longer false-kills path anchors in a read-only
  source directory (#339).** Redefine loads the mutated method from a hidden
  file. When that directory is not writable, the file is in the system temp
  directory. `__dir__`, `__FILE__`, and `require_relative` then pointed there,
  so every mutant raised `ENOENT` or `LoadError` and scored `killed`. The
  snippet now resolves those against the original source file, including
  calls on `self` and `Kernel` and `send` with a literal name, whether the
  directory is writable or not. A leading `~` stays a path segment, and the
  load does not call an instance method named `require`. A symlinked source keeps the loaded path for
  `__FILE__` and the real directory for `__dir__` and `require_relative`. A
  test that checks `__FILE__` against the source path used to fail for every
  redefined mutant. It now fails only when the mutation changes the result,
  so a redefine score can go down. Reload, in process and on the daemon,
  still needs a writable directory: the write fails and the mutant scores
  `error`, which stays out of the score. The read-only warning is gone.
- **A killed mutant stays killed when the failure message holds raw bytes (#434).**
  Rails' `assert_response` appends a short response body as raw bytes.
  The reporter prints that message on the silenced stdout.
  After Rails sets both `Encoding.default_external` and `Encoding.default_internal`
  to UTF-8, that write raised `Encoding::UndefinedConversionError`, and the child
  scored the mutant `errored`. The silenced stdout is binary now, so the bytes
  are discarded and the failure still counts as a kill. Those mutants move
  from `errored` into the score, so a score can rise. This holds for
  in-process reload and redefine runs and for daemon reload runs.
  The daemon forces reload; redefine is not available there.
  RSpec already writes its failure text to a StringIO, which accepts the bytes.
- **A mutant in `define_method` or `define_singleton_method` on a load line is `ran_at_load` (#435).**
  A class method such as `greets` runs when the including class loads.
  Rails turns eager load on when `CI` is set, so that call happens before
  the mutant. The call's own mutants were `ran_at_load`. A mutant of a
  string inside the block on that same line was a survivor, and the score
  fell to 0.0. It is now `ran_at_load` too, under `reload`, `redefine`, and
  the daemon. A kill still counts. `CI` itself changes nothing: only
  whether the line ran at load does. Without eager load the class loads
  after the mutant, and those mutants stay killed. An equivalent
  `each` → `map` still survives in that case. On the reported method, 2 of
  5 mutants moved, so that run's score goes from 0.0 to no score. A run
  that still has other survivors can score higher, because these mutants
  leave the denominator. `--threshold` passes a nil score when no mutant broke, as here. The new case is
  a `define_method` or `define_singleton_method` call whose line ran at
  load, including the block that call stores. Another block on that line,
  such as `each` with an empty array, stays scored: the line can count
  without the block, and a test can run the mutated block. An
  empty `each` that shares its line with `define_method` can still hide
  that call (#286). That needs the call to have been made with no elements while
  the class loaded, then again with elements by a test that does not check
  the generated method. The reported call is `greets :alice`. Re-running
  the caller's class body, so these mutants can be killed, stays #389. A
  one-line or endless `def` still uses its call count, so a block on the
  `def` line is unchanged (#389).
- **An endless range on a Hash, Proc, or other non-literal receiver is swapped (#344).**
  The `range` operator skipped an endless range (`1..`, `1..nil`) used as an
  index of `[]`, `[]=`, `slice`, `slice!`, `byteslice`, `bytesplice`,
  `values_at`, or an index write. The only exception was a constant whose
  name contained a lower-case letter, such as `Array[1..]`. Every variable,
  call, and other constant was skipped, including `HASH[1..]`, `ARGV[1..]`,
  `list[1..]`, `fn[1..]`, and `{(1..) => :a}[1..]`. A Hash, a Proc, and a
  custom `[]` or `slice` can tell `1..` from `1...`, so the skip hid a mutant
  a test can kill. The operator now skips that range only when the receiver
  is an array or string literal, including parentheses around one. A
  `begin` counts only when every branch that can supply its value is such
  a literal, so a rescue or an else that returns a Hash is swapped.
  Backticks are swapped too, because `` ` `` can be overridden. A
  variable, a call, or a constant is swapped, and an earlier
  assignment is not followed. On a real Array or String the new mutant is
  often equivalent, as in `argv[1..]` or `text.byteslice(offset..)`. In this
  gem's `lib/`, 14 such ranges were skipped and none was a literal, so a
  `range` run there goes from 45 mutants to 59. A run that names `range`
  can gain mutants, survivors, and new mutant ids. Re-check `ignore:` entries
  for `range`, and save a new baseline. Active Record conditions such as
  `where(created_at: time..)`, `where.not`, `find_by`, and `exists?` were
  already swapped. They still are: both ranges become the same `>=` SQL.
  Suppress one equivalent mutant with an `ignore:` entry.
  `# mutineer:disable-line range` hides every `range` mutant on that line,
  so use it only when every one of them is equivalent.
- **Reload pairs a repeated callback when the other entry is a different one (#413).**
  After a class body ran again, the repeat was paired by kind and by a
  filter identity that still put different callbacks in one bucket.
  `&:name` procs have no source, so they shared one bucket. Blocks in
  the reloaded file shared a bucket when Ruby gave them the same label,
  with no comparison of their code. A validator shared a bucket with
  another of its class and attributes, with no comparison of option
  names. `if:` and `unless:` were not part of the bucket. The class
  body's new copy then stayed beside the old one, and a test that
  counts errors or callback runs killed every mutant of the file.
  `&:name` now matches the symbol. A block matches its code, so a value
  it captured that differs on each load (a new object, a time, a random
  value) still pairs when no other entry has that code. A validator
  matches its option names, not values a mutant method can change. An
  `if:` or `unless:` is part of the match.
  A concern entry that is the same symbol, the same code, or the same
  option names still cannot be told apart, so both copies stay. A
  callback the class body adds only on its first run (`@done ||=`) still
  keeps every identical copy. Issue #479 tracks those cases. Full reload
  (#389) would build the class once. Reload and the daemon share this
  path. Redefine does not run the class body again, so it does not add
  the second copy.
  **Score change:** a Rails model whose test counts those callbacks can
  now show survivors that were false kills, so its score can go down.
- **`--since` narrows the No mutants method count (#420).**
  `summary.subjects`, `summary.unmutated_subjects`, and `unmutated_subjects[]`
  keep methods whose `def` range intersects a changed line. The human and
  dry-run lines no longer say the count is un-narrowed.
- **The HTML report and Action step summary show the No mutants count (#419).**
  HTML adds `no_mutants` / `methods` (and `declined` when present). The Action
  summary table gains a No mutants column from `summary.unmutated_subjects`.
- **A not-green clean run names the failing test and the first error (#360).**
  The SmokeCheckError line still says `not green` once and lists the files.
  It now also prints the reporter's failing test name and first failure
  message (capped), for Minitest and RSpec, including `--rails` / `--daemon`
  forks and a warm-cache clean check.
- **The Action accepts an `output` path that starts with a dash, a tilde, or
  ends in a newline (#401).** Before, `output: -dash/pr.json` stopped the step
  with a `dirname` or `ruby` usage error, so a same-file `baseline` was not
  checked. Path ops use Ruby (portable on macOS BSD tools) with `--`, so a
  leading dash stays a path. `report=` uses `File.absolute_path`, so a
  literal `~` name is not treated as a home shortcut. An `output` folder or
  file name that ended in a newline lost it, so the report went to the wrong
  place or the `report` output named the wrong path. A folder that differs
  from the cache directory only by a newline is not created. The same-file
  error keeps a newline in the path. The Action test runs one table of
  unusual names (space, newline, leading dash, `*`, non-ASCII, `~`) through
  every path input. A `.mutineer.yml` baseline that ends in a newline works
  with `mutineer config` (#394).
- **A reload of a parent class no longer puts a skipped callback back on
  its subclasses (#414).** With the subclasses already loaded, Rails
  appended the parent's `before_save` again, including onto a subclass
  that had skipped it. Saves then failed, and a weak test looked strong.
  Reload, redefine, and the daemon now leave each subclass chain as it was.
  A callback replaced on one chain stays on every other chain.
- **A second SQLite daemon run stops instead of sharing worker files (#404).**
  Two `--rails --daemon` runs in one checkout used the same worker database
  files, and both could stop with a false "the unmutated suite is not green".
  A run now holds a lock on `<base file>-mutineer.lock` beside the database
  file, and a second run stops with `another Mutineer run is using <base>`,
  as PostgreSQL and MySQL runs already do. Mutineer never deletes the lock
  file. A `file:` name that opens a disk file takes that same lock (#412).

## [1.8.2] - 2026-11-10

### Fixed

- **Redaction no longer hides a password inside other words (#341).** A
  form of the database password (raw, decoded or escaped) longer than 3
  characters, made only of ASCII letters, digits and underscores, is now
  hidden only as a whole word, like a short one. With
  password `test`, the backtrace path `user_test.rb` stays readable. Such a
  password inside a longer word is no longer hidden. The word `test` on its
  own is still hidden, also right after an escape such as `%40` or `\n`, a
  colour code, or a `-p` flag. That escape rule now covers short forms
  too. A longer form with any
  other character is still hidden wherever it appears.
- **Redaction keeps the host after a password with an `@` (#341).** In
  `postgres://u:p@ss@h/db and p@ss`, only `p@ss` is hidden now. Before, the
  host and the rest of the line were hidden too. One known limit: in a URL
  other than DATABASE_URL, a password that holds an `@`, a host, a `/`, `:`,
  `?` or `#`, and a space, shows the part after that `@` when the URL's own
  host has nothing after it, or has an `@` in its path or query. #341 tracks
  it.
- **Daemon shutdown no longer waits a second (#341).** A process the app
  started could keep the daemon's error output open. Each quit or respawn of
  `--daemon` then waited one second. Mutineer now stops waiting once the
  daemon has exited and its output is read.
- **One line that Prism 2 rejects no longer skips every mutant in the file
  (#392).** Prism 2.0 and later report an operator write to a bare constant
  inside a method (`T += 1`, `T ||= 1`, `T &&= 1`) as a dynamic constant
  assignment. Ruby's `parse.y` does the same, but Ruby 3.4 and 4.0 load such
  a file with their own Prism 1. Mutineer kept a mutant only when the mutated
  file parsed with no errors, so on Prism 2 every mutant of that file was
  counted as `skipped (invalid)`. When Prism reports an error, Mutineer now
  asks the running Ruby to compile the mutant, and skips it only when Ruby
  cannot. This holds in the dry run, in process, with `--test-command`, on
  `--daemon`, and for the redefine strategy's method snippet. A project gets
  Prism 2 when its bundle loads it, for example
  through minitest 6.1. On Prism 2, the mutants of such a file that were
  skipped now get a verdict, so the score, the counts, and the JSON report
  can change for those projects. Prism 1 runs do not change.
- **`--test-command` warns about a random test order (#338).** Mutineer
  sets no seed for your command, so the clean run and each mutant run can
  run the tests in different orders. An order-dependent suite can then fail
  a mutant run for a reason the mutant did not cause, and that mutant
  scores a false `killed`. When the clean run prints a random seed
  (Minitest `Run options: --seed N`, RSpec `Randomized with seed N`) and
  Mutineer finds no fixed seed, it now prints one warning with the fix for
  that runner: put `SEED=1` before the `mutineer` command for Minitest, or
  add `--order defined` to an RSpec command and keep `--order rand` out of
  `SPEC_OPTS`, which RSpec reads after the command. The docs for
  `--test-command` say the same. Mutineer does not set the seed itself, so scores do not
  change. It cannot see a seed set in a wrapper script or `.rspec`, or a
  Minitest `test_order`, so the warning can print when the order is
  already fixed. #368 tracks these limits.
- **Reload places a hook-block mutant before the rest of its file runs
  (#348).** Under `--strategy reload`, a placeable mutated method from a
  concern's `included` or `prepended` block reached the classes that include
  or prepend the concern only after the whole mutant file loaded. Methods
  that reload cannot place still score `unplaceable`. A later line in the same
  file that called the method while the file loaded, such as
  `TOTAL = Host.new.doubled(2)`, still used the original method. Mutineer
  now places the mutated method when the load reaches the hook call, before
  the rest of the file runs, in-process and on `--daemon`. Such a mutant can
  now be killed where it used to survive or score `ran_at_load`, so the
  score of an affected file can change. A mutant that raises in such a
  load-time call now scores `error`. The alias and kept-method checks
  still score `error`. The kept-method check runs after the load, so a
  method handle the file holds only while it loads does not count.
- **The Action creates the cache folder when `output` points into it
  (#340).** On a fresh checkout, `output: .mutineer/pr.json` exited 2,
  because `.mutineer/` did not exist yet. The CLI already created that
  folder (#270), but the Action checks the path itself before it runs the
  CLI. The Action now creates the cache folder when it is the missing parent
  of `output`: `.mutineer` by default, the `cache_dir` from `.mutineer.yml`,
  or a `--cache-dir` in `extra-args` (any short form the CLI accepts, such
  as `--cache`). Any other missing folder still exits 2.
  or a `--cache-dir` in `extra-args` (or a prefix of it down to `--cac`, such as
  `--cache`). Any other missing folder still exits 2.
- **Reload runs a Rails class body a second time without errors (#378,
  #384).** Reload loads the mutant file over the class that is already
  defined, so its body runs again. A model that declares an `enum`, and a
  class that calls `skip_callback` (a controller's `skip_before_action` or
  `allow_unauthenticated_access` calls it), raised on that second run, and
  every mutant in the file scored `error`. While the mutant file loads, an
  enum the class had before the load now skips Rails' conflict check, and
  `skip_callback` does not raise for a callback the first run already
  removed: one named by a method the class has, such as a callback from the
  parent class or an included concern. A skip that names no such method or
  parent callback still raises. Both checks run as usual while the tests
  run. This holds on `--daemon` and with `--strategy reload`.
- **Reload no longer runs validators and block callbacks twice (#390).**
  The second run of a class body added a second copy of each `validates`,
  each `validate` block, and each callback written as a block or a lambda,
  such as `before_save do ... end`. Rails removes a repeated callback only
  when it names a method. A test that counts errors or side effects then
  failed for every mutant in the file, so those mutants scored `killed`
  falsely. After the mutant file loads, Mutineer now keeps one copy of each:
  the new one, in the place of the old one, so the order of callbacks does
  not change. Entries from an included concern stay, because the reload does
  not run the concern's block again. When Mutineer cannot tell which old
  entry a new one repeats, it keeps both, as before (#413). This holds on
  `--daemon` and with `--strategy reload`. With eager loading on, a mutant
  of a parent class file still adds a callback back to each subclass that
  skipped it (#414).
  **Score change:** a Rails model with such a test can now show survivors
  that were false kills before, so its score can go down.
- **Concern mutants load when the test app loads lazily (#383).** With
  `eager_load` off (the Rails test default), the mutant's load was the first
  use of the concern, so Rails loaded the original file inside it. The
  original `included` block then came back, and the mutant's block raised
  `MultipleIncludedBlocks`. Mutineer now loads the original file first, through
  the app's autoloader, so the mutant's block replaces it.
- **The pending-migration check no longer trips `shared_databases` (#385).**
  `rails/test_help` checks every database for pending migrations when the
  tests load, shared ones too. A parallel `--daemon` run then reported the
  shared database as used and scored every mutant `error`. Mutant forks of a
  run with `shared_databases` now turn that check off. The clean check, which
  runs before any mutant, still makes it.
- **No Rails deprecation warning from concern mutants (#387).** Placing a
  mutant inside an `included` block looked at every module. Rails 8.2 keeps a
  deprecated constant as a module that warns on every call, so each such
  mutant printed `LoadInterlockAwareMonitor is deprecated`. Mutineer now skips
  that module.

## [1.8.1] - 2026-11-02

### Fixed

- **No "already initialized constant" warnings under reload (#364).** Each
  mutant loads its whole file again, so every constant in the file was
  assigned twice. Ruby then printed two warning lines per constant, per
  mutant, on stderr. Mutineer now turns warnings off while it loads the
  mutant file, in-process and on `--daemon`, and turns them back on before
  the tests run. Warnings that the tests raise still print. Other warnings
  raised while the mutant file loads, such as an unused variable under `-w`,
  no longer print either. Scores and the JSON report do not change.
- **The "not green" message says it once (#360).** When the clean run of a
  file's tests failed, the message said "the unmutated suite is not green"
  twice. It now says it once, then names the test files after `Failed:`.
  A failure that only the check of all test files together finds is listed
  as `Failed: combined suite`.
  Under Minitest, the seed hint follows them.
  The message itself still does not name the failing tests or the first
  error; #360 tracks that. On the default in-process path, the failing
  test's own report still prints on stderr before the message.
- **An unexpected error no longer prints an unredacted message (#341).**
  An error that no other handler expected went to Ruby's default printer,
  which did not hide a database password in its message. The CLI now prints
  that error with the password hidden, with its backtrace, and exits 1, as
  before. No known path raised such an error with the password.
- **An ambiguous or malformed option is a usage error (exit 2).** An option
  that matches more than one flag, such as `--ver` (`--verbose` or
  `--version`), or a value given to a flag that takes none, such as
  `--verbose=1`, crashed with a backtrace and exit 1. It now prints one line
  and exits 2, like every other bad option. This holds for `init` and
  `triage` too.

## [1.8.0] - 2026-10-29

### Highlights

Read these before you upgrade. Details are in the sections below.

- **Scores can change after the upgrade.** Under `--strategy reload`, most methods
  in a concern's `included` or `prepended` block are now scored (#297). Runs
  that list `call_to_receiver` get more mutants (#274). Runs that list
  `range` get new mutants for endless ranges (#299). A mutant that two
  operators make now counts once (#275). These can change counts, scores
  and survivors. If you gate on `--baseline`, write a new full baseline.
- **Delete `ignore:` entries for `range` mutants (#299).** A new `range`
  mutant can take an old id, so an old entry can hide a real survivor.
- **Fewer false kills.** Under `--test-command`, a non-zero exit other than 1
  scores `error`, and so does an exit 1 with no failing test in the summary
  line (#292). An Active Record connection or lock error inside a Minitest
  test scores `error` too (#296). Before, these scored `killed`.
- **Exit codes match STABILITY.md (#288).** A boot, source or `require:`
  file that raises while it loads exits 1. A missing boot or `require:`
  file exits 2.
- **`--threshold` compares the exact score (#280).** A run with 1999 of
  2000 mutants killed shows 100.0% but no longer passes `--threshold 100`.
- **New report data.** The JSON report adds `summary.declined` and
  `summary.declined_by_operator` (schema `1.9`), and stderr warns when many
  mutants could not run (#291).
- **Parallel `--daemon` with unused test databases (#316).** List them under
  `shared_databases` to run more than one worker. Needs Rails 7.1 or later.
- **The gem ships the agent skill (#315).**
- **Releases wait for a maintainer.** Nothing publishes on a schedule or on
  a tag push.

### Added

- **`shared_databases` config key** (#316). An app with a second test
  database ran one worker under `--daemon`. List the databases your tests
  never use (`shared_databases: [cable]`), and the workers share them and run
  in parallel. After each mutant, a parallel worker checks those databases.
  The mutant scores `error` when a pool for one is still connected after the
  tests, or ran SQL during them. A replica in the same `connects_to` counts
  as its database. Listing the primary database stops the run with exit 2.
  A name that matches no test database warns and is not checked. The check
  needs Rails 7.1 or later. Three safety changes come with it for
  `--rails --daemon`: a test database with `database_tasks: false` now
  counts toward the one-worker limit, and the run keeps one worker when the
  app's databases cannot be listed or the first daemon does not boot
  (before, each case could start several workers). See
  [More than one database](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#more-than-one-database)
  for the transactional-tests caveat.
- **Counts of mutants that were not scored (#291).** Operators now count the
  candidates they decline: a heredoc they cannot mutate safely, or an
  equivalent skip such as an endless range or a skipped chain-link name. The
  dry run prints the count. The human report prints it when the run has
  mutants; when every candidate was declined, the empty-run warning names the
  count instead (that warning is off under `--allow-empty`). The JSON report
  adds `summary.declined` and `summary.declined_by_operator` (schema `1.9`).
  A new stderr warning fires when unplaceable and skipped-invalid mutants are
  more than one and more than 10% of the mutants a run tried to score. The
  warning does not change the exit code. Measured on commit caa9e1a (this
  change merged with main) with every operator: the dry run on `lib/`
  declines 195 candidates beside 17,374 mutations (call_to_receiver 122,
  chain_link 45, range 12, statement_removal 10, return_nil 6); the dry run
  on the Rails fixture app declines 0 beside 69 mutations. A
  `--strategy redefine --rails` run on the fixture app models (order,
  price_list, billing/fee) has 0 unplaceable and 0 skipped-invalid of 12
  attempted, so no warning. The fixture has no concerns, so it cannot tune
  the 10% limit.
- **Included and prepended block methods under reload.** After you upgrade,
  follow the [full baseline refresh recipe](https://davidteren.github.io/mutineer/agentic-coding.html#ci-gate)
  with `--no-since --format json --output .mutineer/refreshed-baseline.json` and your
  existing source and test options. Review the report and replace the stored
  baseline. This applies only to runs that use `--strategy reload`: under
  redefine these methods stay `unplaceable`. GitHub Action users on reload,
  the Action's default (a Rails app without a daemon uses redefine), must
  replace the file passed to the `baseline` input too. A check against an older
  report lists the new survivors as regressions.
  Under `--strategy reload`, in-process and on the daemon, a method in a
  concern's `included` or `prepended` block is now mutated and scored (#297).
  Mutineer loads the mutated method into each class that already has it. A
  prepended wrapper that calls `super` reaches that mutated method too. A
  concern included into an object's singleton class is supported. A class
  that includes the concern later gets it from the reloaded block. The
  rest of the block does not run again, so validators and callbacks are not
  added twice. These mutants used to be `unplaceable`, so a reload score can go
  down and a `--threshold` gate can start to fail. Some methods stay
  `unplaceable`: a method in a class, module or `Struct.new` block inside the
  block, a method inside another method or block, a method with an explicit
  receiver other than `self` (such as `def base.tag` in `included do |base|`),
  a hook-block method whose source line conflicts with another `def` or an
  explicit Ruby method creator (the full rule is in `docs/json-schema.md`),
  every method in a block that uses `alias` or `alias_method`, a method the
  block itself calls, and every method in a block whose `included do` call is
  not a plain line of the module
  body (for example inside `if`, `unless`, or `x = included do`). The full list
  is in `docs/json-schema.md`. If a class aliases a method that Mutineer does
  run (one not in that list) outside the block, the mutant scores `error`,
  because the alias keeps the original method. This also applies when a
  wrapper replaces the original name and calls the saved alias. A retained
  `Method` or `UnboundMethod` for the original also makes the mutant score
  `error`: a wrapper can call that handle without testing the mutated method.
  `--strategy redefine` still
  reports all of these methods `unplaceable`.
- **The gem ships the agent skill.** `skills/mutineer/SKILL.md` is now
  packaged in the gem, and the gemspec opts in as a
  [Rails Hyperdrive](https://github.com/rails-hyperdrive/rails-hyperdrive)
  companion (`hyperdrive_targets: "*"`, `hyperdrive_artifacts: "skill"`). In a
  Rails app that bundles mutineer, `bin/rails hyperdrive:init` installs the
  skill to `.claude/skills/mutineer/SKILL.md`. A test in the default suite
  fails if the gemspec stops shipping the skill or drops the opt-in (#315).

### Fixed

- **`--daemon` stops on MySQL older than 8.0 (#298).** The support matrix said
  MySQL 5.7 is not supported, but `--daemon` ran on it. Mutineer now reads the
  server version before it copies any worker database. MySQL older than 8.0
  stops the run with `could not provision <base>: MySQL <version> is not
  supported`. Pass `--no-daemon` (or set `daemon: false`) to stay serial.
  MariaDB, MySQL 9 or later, and a server version Mutineer cannot read print
  one warning and run.
- **An in-test database error scores `error`, not `killed` (#296).** When
  the first failing test of a Minitest mutant run failed with an Active
  Record connection or lock error (`ConnectionNotEstablished`, including pool
  timeouts, `ConnectionFailed`, `Deadlocked`, `LockWaitTimeout`), the mutant
  now scores `error` on `--daemon` and in-process. This includes an error in
  `setup`. Errors are out of the score, so a lost database connection during
  a run no longer raises the score. A stderr line names the error. A mutant
  that really causes a deadlock, or that breaks connection-handling code, now
  also scores `error`. More `error` verdicts can fail a `--threshold` run
  through the existing no-verdict gate. Other database errors, such as a bad
  SQL statement, still score `killed`. So does `ConnectionNotDefined`, which
  Rails 8 raises for an unknown role or shard. Rails 7.2 raises a plain
  `ConnectionNotEstablished` there, so such a mutant scores `error` on 7.2.
  With `--matrix`, a database-failed test is never a killer and leaves its
  row incomplete, even if an earlier assertion already killed the mutant.
- **An old temp file of the other mode no longer stops the boot (#287).**
  Before the app boots, each mode sweeps the source directories. In 1.7.0
  an in-process run removed only old `mutineer_mutant*.rb` files and the
  daemon removed only old `mutineer_daemon*.rb` files, so a file the other
  mode left made Zeitwerk raise. Now both boot sweeps remove an orphan of
  either mode, and the daemon tells Zeitwerk to skip both names. You no
  longer delete such a file by hand. A file of your own whose name only
  starts with `mutineer_mutant` or `mutineer_daemon`, such as
  `mutineer_mutant_helper.rb`, is no longer removed: a sweep now matches
  only the temp file shape. An unlocked old file is removed even when its
  creator's pid has been reused; a held file lock still protects it.
  Do not run Mutineer older than 1.7.0
  at the same time in the same checkout: it still writes temp files
  without the dot, and a newer run's mutants error when Zeitwerk finds
  one.
- **A second in-process run no longer deletes a live mutant file (#295).**
  Each in-process run sweeps the source directories before its boot and
  after its run. That sweep treated every `.mutineer_mutant*.rb` file as an
  orphan, so it could delete another run's file between the write and the
  load, and that mutant scored `errored`. Now the file is locked while it
  loads, as the daemon's file is, and a sweep keeps a file whose creating
  process still runs.
- **The `range` operator swaps endless ranges outside slices.** Before, it
  skipped every endless range (`1..`, `1..nil`) as equivalent. But `(1..)`
  and `(1...)` differ on `==`, `hash`, `exclude_end?` and `to_s`, so a test
  can kill that mutant. Now the operator skips an endless range only when it
  is a direct index argument of `[]`, `[]=`, `slice`, `slice!`, `byteslice`,
  `bytesplice`, `values_at` or an index write, and the receiver is not a
  class (`Array[1..]` is swapped). A Hash, Proc, or custom `[]`/`slice` can
  still tell `1..` from `1...`, so those skips can hide a killable mutant. See
  [Equivalent skips](https://davidteren.github.io/mutineer/equivalent-skips.html#endless-range).
  A run that names `range` can get new mutants, new survivors and new mutant
  ids. A new mutant can take the id of an older `range` mutant in the same
  method, so an old `ignore:` id can name a different mutant. If you use
  `range`:
  - Delete the `ignore:` entries for `range` mutants.
  - Save a new report with the same operators you gate with:
    `mutineer run <paths> --operators <list> --no-since --format json --output <file>`.
    Use it as your new baseline.
  - Print new entries with
    `mutineer triage <file> --reason TEXT (--id ID ... | --all)` and paste
    them under `ignore:`. The command does not edit files.

  Some new mutants are equivalent, for example a range used only with
  `include?`, or a range in an Active Record query such as
  `where(created_at: time..)`. Suppress them with `# mutineer:disable-line`
  or an `ignore:` entry. (#299)
- **A test file given as a source after `--test` now exits 2 in more layouts
  (#293).** The check missed Minitest `test_*.rb` files under `test/` or
  `spec/`, and `*_test.rb` or `*_spec.rb` files in the same directory as a
  `--test` file, such as the project root. Mutineer then mutated that file as
  a source and never ran it as a test. With `--format json`, the stray file's
  Minitest output also made the report invalid JSON. A support file with a
  `test_` name under the top-level `test/` or `spec/` (other than
  `test_helper.rb`) now also exits 2 when given as a source with `--test`.
- **A mutant on a later line of a call inside a one-line block can be killed
  (#289).** A call can span several lines, such as
  `users.map { |u| format("%s",` with arguments on the next lines. Mutineer
  used to pick no tests for a mutant on a later line, so it was always
  `no_coverage`. Now, when the lines of the statement give no tests, Mutineer
  retries. It runs the tests that ran the first or last line of the
  statement, never the `def` line. A kill counts. A survivor stays
  `no_coverage` (or `ran_at_load`), because those tests may not have run it. A
  score can rise with no test change. Such a mutant can now also end as
  `error` or `timeout`. That counts toward the `--threshold` completeness
  check.
- Mutineer reads its files and pipes as UTF-8 when `LANG` and `LC_ALL` are
  unset (#303). Before, a non-ASCII character in a source file, a baseline, a
  coverage cache, a triage report, `.mutineer.yml` (for `migrate`),
  `db/schema.rb`, a `--since` diff, test-command output, or a daemon message
  stopped the run with "invalid byte sequence in US-ASCII" (exit 2) or a
  backtrace (exit 1). An invalid byte in test-command output now shows as
  `\xNN`. Non-ASCII file and folder names are not covered yet (#346).
- **Upgrade note for `--test-command` with a custom failure exit code (#292).**
  An RSpec setup with `--failure-exit-code 3` now scores every kill as
  `error`. Use the default exit code, or a wrapper that maps a failure to
  exit 1. An `error` verdict leaves the score, so the score can drop, and more
  `error` verdicts can fail a `--threshold` run through the existing no-verdict
  check. A mutant that only trips a SimpleCov `minimum_coverage` gate now
  scores `survived` when the output has SimpleCov's gate message and a
  passing Minitest or RSpec summary line. Without a summary line that
  Mutineer recognizes, the gate's exit scores `error`, which leaves the
  score. Either way the old false kill is gone, so the score can drop. A `--baseline` made before
  this change can report new survivors and errors: make a new baseline after
  the upgrade.
- **A `--test-command` exit other than 1 no longer counts as a kill (#292).**
  Only exit 1 scores `killed`, the same rule as the in-process backend. One
  exception: a SimpleCov gate exit whose summary reports a failing test also
  scores `killed`. Any other non-zero exit scores `error`, such as a wrapper's
  137 after an out-of-memory kill.
- **A load crash under `--test-command` scores `error` (#292).** When the clean
  run prints a Minitest or RSpec summary line, an exit 1 also needs a failing
  test in that line. Code under test that calls `exit 1` or `abort` while the
  default Minitest reporter runs its tests still scores `killed`, as in
  process. Under RSpec or minitest-reporters, that case now scores `error`.
  When a SimpleCov `minimum_coverage` gate replaces the exit code, the summary
  line decides: a failing test is a kill, and a passing run is `survived`, as
  in process. When the clean run
  prints no summary line, Mutineer warns once and keeps the exit-code rule.

- **`--output .mutineer/run.json` on a fresh checkout.** The documented
  report path no longer exits 2 when `.mutineer/` does not exist yet. The
  output check now creates the cache directory (`cache_dir`) when it is the
  missing parent. Any other missing directory still exits 2. This is a CLI
  fix: the GitHub Action's `output` input still needs an existing directory
  (#270, #340).

- **`--output` can no longer replace its own baseline.** When `--output`
  and `--baseline` or `baseline:` in `.mutineer.yml` name the same file
  (also through a symlink or hard link), a real `mutineer run` exits 2
  before the run, with the GitHub Action's error adapted for the CLI. A dry run
  still works because it writes no report. Before, a
  failing run wrote its report over the baseline, and the next run passed
  against it (#281).

- **`--threshold` compares the exact score, not the rounded one (#280).** The
  score is rounded to one decimal for display, and the gate used to compare that
  rounded value. A run with 1999 of 2000 mutants killed showed 100.0% and passed
  `--threshold 100` with a survivor. The exit code, the Action, and the PASSED or
  FAILED line now use the exact counts. When the rounded score points the other
  way, the PASSED or FAILED line gives the counts and says that the score is
  rounded.

- **The Minitest clean check now runs the tests in the order the mutant runs
  use (#282).** Since 1.1.0, each mutant run used seed `1`, but coverage
  capture, the clean checks and the `--daemon` mutant runs used a random
  seed. An order-dependent suite could pass the clean check and then fail in
  every mutant run, so each mutant scored a false `killed`. Every Minitest
  run that Mutineer starts itself (not `--test-command`, see #338) now uses seed `1`,
  or `SEED` when the environment sets it. Such a suite now stops the run
  with "the unmutated suite is not green". The message names the configured
  seed or default and notes that test helpers can change it. Capture, clean
  checks and mutant runs all read `SEED` after loading the tests and helpers.
  Check the listed test files with the same seed and helpers to investigate
  the order-dependent test. A coverage cache from another
  `SEED` in Mutineer's environment or an older version is captured again. A
  `--coverage-from` capture from another `SEED` or an older version is
  rejected with exit 2: capture it again with this version. The internal constant
  `MinitestIntegration::STOP_AT_FIRST_FAILURE_SEED` is now `PINNED_SEED`.
  One gap stays: when a mutant runs several covering test files, their test
  classes can still run in a different order than in the combined clean
  check. RSpec does not change.

- **`--daemon` SQLite workers load the schema file the app names (#317).**
  The daemon always loaded `db/schema.rb` over an out-of-date worker copy,
  even when `config/database.yml` sets `schema_dump:` to another file. An
  app that keeps its SQLite schema in `db/schema_sqlite.rb` beside a MySQL
  `db/schema.rb` errored every mutant. The booted daemon now asks Rails for
  the file: `SCHEMA` when it is set, else `schema_dump:`, else
  `db/schema.rb`. With `structure.sql`, a missing file, or
  `schema_dump: false` (unless `SCHEMA` is set) it loads no schema, even
  when a `db/schema.rb` exists: the worker keeps its copy of the test
  database. A Postgres worker is a copy of the test database, so it was not
  affected. MySQL already asked Rails for the file. It now also reads the
  database's own `schema_format:` (Rails 8.1) and a string format such as
  `"sql"`, the same as SQLite.

- **No `DATABASE_URL` password in load errors and mutineer's own messages (#288).**
  A load error in the tool process (an
  in-process `--boot` or `--rails` run, a source file, or a `require:`
  file) no longer prints the raw password or a backtrace. The run prints a
  `mutineer: cannot load <path>: ...` message (a `SyntaxError` keeps its code
  excerpt) and exits 1. By default, a load error adds a hint to re-run with `--verbose`;
  verbose output gives a redacted backtrace and cause chain. CLI error messages, the
  fork child's error line, the worker crash text in the report, the daemon's
  stderr lines (except bare passwords known only to the app after boot),
  the failing test report and any load error from the
  clean-suite and coverage checks, and the `--verbose` test command output
  are redacted too. Output that app code or a test writes straight to
  stderr in a fork or subprocess is not filtered (#341 tracks this and the
  other known gaps). A `password=` query parameter in DATABASE_URL is now
  hidden too.
  Daemon stderr is now copied line by line as UTF-8, so an invalid byte
  shows as U+FFFD. Output without a newline waits for a newline or EOF, so
  credentials split across writes can be redacted together. A password that
  equals the username no longer blanks the same text elsewhere (for example
  `role "postgres"`). Each password form of 3 characters or fewer is hidden
  only when no ASCII letter, digit or underscore touches either edge.
  The limit applies separately to raw, decoded and escaped forms: `%61%62`
  is still replaced inside longer text, while its decoded `ab` is matched
  only as a whole token. A longer form is hidden wherever it appears,
  and the password inside a URL is always
  hidden.

- **`--strategy redefine` and path-relative methods.** Redefine now loads
  the mutated method from a hidden file beside the source, as reload does.
  It used the system temp directory before, so `__dir__` and
  `require_relative` in the method pointed there, and every mutant of such
  a method was falsely killed (#279). Redefine is also the default under
  `--rails` without `--daemon`. When a source directory is not writable,
  redefine still uses the system temp directory there, as before, and
  the run warns that path-relative methods there can be falsely killed
  (tracked in #339).

- `--test-command` now sets `DISABLE_BOOTSNAP_COMPILE_CACHE=1` for the test
  command. Mutineer writes each mutant over the source file, and Bootsnap keys
  its compile cache on path, size and whole-second mtime. Two same-size mutants
  written in the same second could load the first one's cached code, so a
  mutant could be scored on code that was not the mutant. Each mutant boot now
  compiles the app again, which is slower. The variable works through
  `require "bootsnap/setup"` on Bootsnap 1.7.0 or later; an app that calls
  `Bootsnap.setup` itself must pass
  `compile_cache_iseq: ENV["DISABLE_BOOTSNAP_COMPILE_CACHE"].nil?`, so only
  mutant runs lose the cache. The `--daemon` path is unchanged (#285).

- **A mutant that two operators make is scored once** (#275).
  `literal_mutation` and `string_literal` both turn `"hi"` into `""`, and
  `chain_link` and `call_to_receiver` both turn `node.name.name` into
  `node.name`. Each copy had its own id, so one surviving edit counted twice.
  Now one copy runs: the copy of the operator that comes first in
  `mutineer --list-operators`, whatever the `--operators` order. Only the
  same text counts: a single-quoted `'hi'` still gives two mutants (`""` and
  `''`). Both edits must also start on the same line: in a chain with one
  call per line, the two copies start on different lines, so both are kept,
  and `--since` filters each copy by its own start line.
  - Every kept mutant keeps its id. The dropped copy's id no longer appears
    in reports. Runs that use only one of these operators keep the same
    mutants and ids.
  - If you combine these operators, the mutant count and the score can move
    with no code change, so a `--threshold` or `--baseline` gate can change
    its result. Regenerate a `--baseline` file after upgrading, from a full
    `--format json` run with no `--since`, `--only` or `--fail-fast` (pass
    `--no-since` and `--no-fail-fast` when `.mutineer.yml` sets them). A
    scoped report is refused as a baseline, and a partial one misses
    mutants. In a full (unscoped) comparison, a dropped copy that survived
    is listed as fixed.
  - An ignore entry for one copy's id still ignores only that copy, as for
    the #159 copies. So if you ignore the copy a report shows, the other copy
    then runs and is reported, and it needs its own entry. Keep both entries:
    a run with one operator alone still uses its entry, and
    `mutineer migrate` keeps both as current ids. This also fixes the #159
    copies: an `ignore:` list that names both copies of a repeated edit no
    longer makes `mutineer migrate` exit 1.
  - An old-format ignore entry that matches only a dropped copy gets the
    old-id-format warning and counts in `summary.legacy_id_matches.ignore`,
    so `mutineer migrate` updates it. For the #159 copies this is new: such
    an entry was not counted before, so with one operator the count can go
    up, and the warning can name an id that no report shows.
  - Within a method, mutants now run and list in the `--list-operators`
    order. This applies to any run whose `--operators` or `operators:` list
    is in another order, so `--dry-run` lists and `--fail-fast` can differ.
- **A nested method's mutant under `--strategy redefine`.** Redefine now
  also loads the mutated method into each method that encloses it. Before,
  a call to the outer method defined the original inner method again, so
  the mutant could falsely survive (#290). For a method nested in other
  methods, redefine now gives the same verdict as reload when a test calls
  an enclosing method by its own name. Mutant ids do not change, so
  baselines and `ignore:` entries stay valid. Scores under redefine can
  rise, and an `ignore:` entry added only to hide such a survivor can now
  be removed. A method defined inside a non-builder block (for example
  inside `define_method`), inside a `module_function` method, inside
  `class << self` in a method, or called through an alias of the outer
  method can still falsely survive under redefine. An enclosing method
  that a memoizer or decorator wraps after its `def` loses that wrapper
  when redefine loads it, so its verdict can differ from reload. Use
  `--strategy reload` for those cases.

### Changed

- **A release waits for a maintainer.** The Monday release-PR schedule is
  gone, and pushing a `vX.Y.Z` tag leaves the gem unpublished. A human
  collaborator with maintain or admin prepares a release PR by hand, tags by
  hand, then runs the Release workflow on that tag with `confirm=publish`.
  A required reviewer approves the `rubygems` GitHub environment before the
  gem is pushed. A new Release run refuses to start the publish when that
  environment is missing, has no required reviewers, or lets admins bypass
  them. Re-running only the publish job of an earlier run does not repeat
  that check. The publish job builds the commit that was dispatched, and it
  stops before `gem push` if the tag moved while the job waited for
  approval. The job no longer moves the floating major tag (`v1`). When the
  release is the newest stable tag in its line, the job prints the command
  and a maintainer runs it, so a ruleset can keep that tag for maintainers.
  For a patch on an older line, it prints no command.
- **Load failures now use the runtime-error exit code (#288).** An
  `ArgumentError` or `SystemCallError` raised while a boot file, a source
  file or a `.mutineer.yml` `require:` file loads now exits 1 (runtime
  error), instead of 2 (usage error). A missing boot or `require:` file now
  exits 2 (usage error) with a one-line message. Before, it crashed with a
  raw `LoadError` and a backtrace, and exited 1. With `--daemon` it is
  checked before the daemon starts, so it exits 2 there too. Both moves bring
  the code in line with the exit-code table in STABILITY.md, which already
  lists a bad path as 2 and a runtime error as 1.
- **`call_to_receiver` now mutates last-call conversions such as `to_s` and
  `to_i`.** `m[1].to_i` now gives the mutant `m[1]`. Before, the operator skipped the
  same names as `chain_link`. Now it skips only `new`, `dup`, `clone`,
  `freeze`, `itself` and `to_set`. `chain_link` does not change. Only runs
  that list `call_to_receiver` in `--operators` (or `operators:`) change: they
  get more mutants (113 more on Mutineer's own `lib/`). If you gate such a run
  with `--threshold` or `--baseline`, expect new survivors: write a new
  full-scope baseline with `mutineer run ... --no-since --no-fail-fast
  --format json`, with no `--only`. A `to_s` mutant on a value that is already
  a String is equivalent: suppress it with
  `# mutineer:disable-line call_to_receiver` or an `ignore:` entry. (#274)
- Explain mutation testing before setup, with a runnable beginner guide and a
  first run on one file. Simplify wording across the website and clarify Rails
  setup, CI baselines, and reasons for ignoring a mutant.

## [1.7.0] - 2026-10-23

### Added

- **Call-to-receiver operator** (Tier-2, opt-in via `--operators`):
  `call_to_receiver` replaces the last call of a chain with its receiver, with
  the arguments and block of that call (`user.full_name` -> `user`). The mutant
  survives when no test checks what that last call does. It does not overlap
  with `chain_link`: `chain_link` drops a call in the middle of a chain, and
  `call_to_receiver` drops only the last call. The two give the same source
  only when the last call repeats the call before it (`node.name.name`). It
  skips the same names as `chain_link`, and it skips operator calls and
  setters.
- **Reasons on ignored mutants.** Text after `--` on
  `# mutineer:disable-line`, and a `.mutineer.yml` `ignore:` mapping
  (`id` plus `reason`), is stored on the ignored mutant. The JSON report
  (`schema_version` 1.8) and the HTML report show it. A mapping with no
  `id`, or with an unknown key, warns. Mutineer 1.7 is the first version
  that reads a mapping. An older version matches no mutant to a mapping
  and does not warn, so the mutant it names is not ignored. Upgrade
  every gate that reads the file before you add a mapping.
  `mutineer migrate` rewrites the old id inside a mapping and keeps its
  reason.
- **`mutineer triage`.** It prints `ignore:` mapping entries for survivors
  in a JSON report. `--reason` is required. Pass `--all` or `--id`. It
  does not edit files.
- **Equivalent-skip page.** The docs list every built-in chain-link skip
  and the endless-range skip, and why each one is equivalent.
- **Postgres worker databases for `--rails --daemon`.** Each worker gets
  `<base>-mutineer-<N>`, copied from the test database before mutants run.
  A second run cannot drop a database another live run holds. An app with
  more than one database config runs one worker and says so once.
  The worker databases stay after the run.
- **MySQL 8 worker databases for Minitest on `--rails --daemon`.** Each worker gets
  `<base>-mutineer-<N>` on `mysql2` or `trilogy`, with the base shortened to fit
  MySQL's 64-byte name limit. Mutineer creates the
  database, loads `schema.rb` or `structure.sql`, and copies rows once at
  the start. Triggers from the schema do not fire on the copied rows.
  Mutineer creates them again after the copy.
  A second run cannot drop a database another live run holds.
  That work uses the TLS and timeout settings from the database config.
  MariaDB is not tested. MySQL 5.7 is not supported. The worker databases
  stay after the run.
- **`mutineer migrate`.** It rewrites old-format ids in `.mutineer.yml`
  `ignore:` to the current ids. It keeps comments and every other line.
  One old id that matches several mutants becomes every new id. An id that
  matches nothing stays, and the command exits 1. A block scalar under
  `ignore:` is not supported: the command exits 2 and does not change the
  file. `--dry-run` prints each change and writes nothing. It does not
  rewrite a baseline. Generate a new baseline with `--format json`. An
  old-id warning names `mutineer migrate` and says that this becomes an
  error in Mutineer 2.0. The baseline warning says to generate a new
  baseline with `--format json`.
- **`mutineer init`.** It writes a commented `.mutineer.yml` with the default
  operators. `since` stays commented, so the first run is a full scan.
  `init --rails` also sets `rails: true` and prints the first run command.
  An existing file is kept unless you pass `--force`.
- **Rails rollout guide.** The page walks from one model, to a report-only CI
  job, to a `--since` and `--baseline` pull request gate, to `--threshold`
  on chosen folders. It has a GitHub Actions recipe and a GitLab CI recipe.
- **A mutation-testing primer in the README.** "What is mutation testing?"
  walks through one small example, from a surviving mutant to the test that
  kills it, and says what each report row means and what to do with a
  survivor. The usage block lists all four commands.
- **A production-ready section and a stability contract.** The README opens
  with a support matrix for Ruby, database, framework, and parallelism.
  `STABILITY.md` lists what a release keeps and what 2.0 will change.
  `SECURITY.md`, `CONTRIBUTING.md`, and GitHub issue forms are new.
  The docs home page takes the same section from the README at site build.
- **`--allow-empty` and `allow_empty:`.** A run with no mutants now warns
  that Mutineer 2.0 will fail it, unless `--allow-empty` marks it as expected.
  A `--since` run whose changes hold no mutants does not warn: it says the
  changes hold nothing to test. A `--since` run with no mutants even before
  scoping still warns. The exit code does not change in 1.x.
- **`--no-daemon`.** It beats a `.mutineer.yml` `daemon: true` for one run,
  like `--no-fail-fast`. A Minitest `--rails` run without a `daemon` value now
  prints a notice that 2.0 uses `--daemon` by default for `--rails`;
  `--no-daemon` (or `daemon: false`) keeps the run serial and stops the
  notice.
- **"Did you mean" hints.** Unknown names in `--operators`, in
  `.mutineer.yml` `operators:` and keys, and in `# mutineer:disable-line`
  markers get the closest valid name. The `.mutineer.yml` warnings also say
  that 2.0 makes them errors.
- **`--coverage-from FILE` lets parallel shards share one coverage capture.**
  A `--rails`/`--boot` run reads the `coverage.json` of an earlier run with
  the same tests over these sources or more. It skips the capture. Each test
  that covers one of its sources still runs alone, as on a cache hit, because
  a mutant runs only those tests. A test that covers none of them does not,
  so a shard runs far fewer tests alone than a full suite. All tests then run
  once together, and the run saves its own cache.
  Boot-mode caches now also record each source's fingerprint, the ownership
  list and a digest of the other inputs. A capture that does not fit is an
  error (exit 2), never a silent recapture. So is one where loading its other
  sources ran these sources' code, which happens under lazy loading with
  `--strategy redefine`. Without boot mode, and with `--daemon`,
  `--test-command` or `--dry-run`, the flag warns that it has no effect.

### Changed

- **Rails test workers stay off during a mutant run.** Mutineer sets
  `PARALLEL_WORKERS` to `1` for in-process, `--daemon`, and `--test-command`
  runs. A value you already set is replaced, and Mutineer prints one line.
  The coverage cache stores the `PARALLEL_WORKERS` value, so a cache from an
  older version rebuilds once. `--test-command` also sets `DISABLE_SPRING=1`.
  The README explains `parallelize`, Bootsnap, and Redis after a fork.
- **`--test-command` exit codes 126 and 127 are scored `error`, not
  `killed`.** A wrapper that could not start the suite ran no test. Under
  `--threshold`, such a run can now score lower or fail the no-verdict limit,
  where before it passed on false kills.
- **A run with errored mutants and no `--threshold` says so.** Errors are not
  in the score, so they do not fail the run; the message says what
  `--threshold` would enforce.
- **`--since` also narrows suppressed mutants.** A scoped report lists only
  `ignored` mutants on changed lines, as `--dry-run --since` already did.
- **The empty-run message moved from the human report to one stderr warning
  for every format.** "No mutations generated" is gone. An empty `--since`
  run prints "nothing to test in the changes since REF" instead.

### Fixed

- **Daemon errors no longer show the database password.** Rails parses
  `DATABASE_URL` itself, and a malformed URL makes it raise an error that
  quotes the whole URL. The daemon sent that error to the terminal when
  the app failed to boot, and the same could happen when it set up worker
  databases or the coverage map, and in a `--verbose` coverage warning.
  Mutineer now replaces the password in any URL, and the `DATABASE_URL`
  password anywhere else (escaped or cut short included), with
  `[REDACTED]` before it reports the error.
- **`--strategy reload` runs concern files with an `included` or `prepended`
  block (#256).** Every mutant in such a file was `errored`: ActiveSupport
  raised `MultipleIncludedBlocks` (or `MultiplePrependBlocks`) because the
  mutant loads from a temp file with another path. Before each reload mutant
  loads, in-process and on the daemon, the forked child now forgets the blocks
  that the source file stored, so methods in the concern body and in
  `class_methods` are killed or survive as usual. A block the mutant's load
  does not store again (a concern under an `unless defined?` guard) is put
  back. A method inside an
  `included` or `prepended` block is `unplaceable` under reload too: the block
  does not run again in a class that already includes or prepends the
  concern, so the mutant would falsely survive. That includes a method of a
  class defined inside the block. Use `--test-command` to run those mutants.
- **No heredoc opener without its body.** A mutation that kept a heredoc
  opener but replaced the lines of its body gave source that does not parse,
  such as `operand_removal` on `foo(<<~EOS) ||` with the body and `bar` on
  the next lines. The mutant showed only as `skipped (invalid)`. Now the
  operator does not emit it.
- **An RSpec run that fails only on an error outside examples scores the
  mutant `errored`, not `killed`.** A spec file that raised while loading, or
  a failing `before(:suite)` hook, made RSpec exit 1, and every mutant was
  scored `killed`. On a Rails app, `rails_helper` called `SimpleCov.start`
  after `--rails` had suspended Coverage (#228), so each spec file raised as
  it loaded, and 18 of 18 mutants were scored `killed`; 3 of them survive.
  Now the runner returns 2 when RSpec recorded an error outside examples and
  no example failed, so the mutant is `errored`: out of the score and in
  `no_verdict`, so that run now fails `--threshold` instead of passing at
  100%. A failed example still kills.
  Minitest and `--daemon` already score a test file that raises at load as
  `errored`. `--test-command` sees only the exit status and still scores it
  `killed`.
- **A Rails daemon boots again while a mutant file is still open.**
  The file stays when another process holds it. The next boot skips
  that file name instead of stopping.
- **A daemon crash no longer leaves a mutant file in your source folder
  (#250).** When a daemon dies during a mutant, its child dies a moment
  later. The new daemon cleaned up before that, so the child's file stayed.
  The next Rails boot then failed on the file name. Each daemon run now
  cleans up again when it ends or stops early. It waits up to 1.5 seconds
  for the child to go. A file whose owner still runs after that stays
  until the next daemon run removes it. On Linux, a file whose owner is a
  zombie (in a container whose pid 1 does not reap it) is now removed.
  With `--jobs N`, an error in one worker stops the others after their
  current mutant, and a Ctrl-C quits every worker daemon before the run
  ends.
- **SimpleCov in a test helper no longer breaks every mutant under
  `--rails` or `--boot` (#248).** After the coverage map is built, mutineer
  pauses Ruby's coverage (#228). SimpleCov saw the paused coverage as off and
  tried to start it. Ruby refuses that while coverage is paused, so the test
  helper raised in every mutant. Now a start in a mutant first stops the
  paused coverage. A mutant whose tests start nothing keeps it paused and pays
  nothing. This applies to `--daemon` too.
- **Methods in an ActiveSupport::Concern `class_methods` block are mutated
  under `--strategy redefine` (#252).** ActiveSupport puts these methods in
  the concern's `ClassMethods` module, and each includer gets them as class
  methods. Mutineer named them as instance methods of the concern itself.
  Redefine (the `--rails` default) then loaded each mutant onto the concern.
  The tests called the includer's method, so every mutant falsely survived.
  A concern with an instance method of the same name failed the other way:
  the mutant replaced that instance method, so tests calling it ran the
  wrong method and failed (an ArgumentError, when the arities differ), and
  the mutant counted as killed whatever it changed. Both false survivors
  and false kills are gone. An earlier redefine score is unreliable for
  any file with a `class_methods` block: too low from false survivors, or
  too high from false kills. Re-run those files.
  These methods are now named `Concern::ClassMethods#name`, and redefine
  loads the mutant onto that module. This applies to a module that ran
  `extend ActiveSupport::Concern` earlier in the same file. The mutant ids of
  these methods change, because an id contains the qualified name (owner and
  method). An instance
  method with the same name, later in the same file, can get a new id too.
  An `ignore:` entry or a `--baseline` survivor for one of these methods no
  longer matches. Replace it with the new id from a new run.
- **Methods in other `class_methods`, `included` and `prepended` blocks are
  `unplaceable` under `--strategy redefine` (#252).** ActiveSupport runs an
  `included` or `prepended` block in each includer, so no constant names the
  class that owns its methods. A `class_methods` block that Mutineer cannot
  tie to a concern has the same problem: one in a def, in Rails'
  `concerning`, in an unassigned `Module.new`, or in a module that does not
  run `extend ActiveSupport::Concern` earlier in the file. Redefine loaded each
  mutant onto the enclosing module, and the mutant could falsely survive. Now
  redefine reports these mutants as `unplaceable` and does not run them. Like
  every `unplaceable` mutant, they leave the score and do not count toward
  `--threshold`, so a gate that failed on these false survivors can now pass.
  Their names and mutant ids do not change. `--strategy reload` runs them, except a
  method in an `included` or `prepended` block (see #256 above). Another library's
  method with one of these names is `unplaceable` under redefine too, even
  when that library runs the block in the module itself and redefine used to
  run it correctly. Mutineer cannot tell that library from ActiveSupport, so it
  does not guess. For that other library's mutants, use `--strategy reload`.
- **A file in a namespace directory scores under `--rails --strategy reload`
  and `--rails --daemon` (#253).** Mutineer writes each mutant to a temp file
  next to the source and loads it. With lazy loading, loading it can be the
  first time Zeitwerk scans that directory, such as `app/models/billing/`.
  Zeitwerk then raised `Zeitwerk::NameError` on the temp file's name, and the
  mutants of the file errored. Parallel daemon workers hit the same error on
  each other's files. Now the temp files are hidden: `.mutineer_mutant*.rb`
  and `.mutineer_daemon*.rb`. Zeitwerk skips hidden files, in every loader.
  The cleanup sweeps still remove a file an older version left without the
  dot. Each mode sweeps its own files before the app boots: an in-process run
  now removes an old `mutineer_mutant*.rb` first, and the daemon removes an
  old `mutineer_daemon*.rb`. An old file of the other mode still stops the
  boot, so delete it by hand. Eager loading, the default on CI, scans every
  directory at boot, so it never hit the error.
- **A mutant on a later line of a multi-line `&&` or `||` can be killed
  (#254).** Ruby counts only the first line of a statement. For code that runs
  only sometimes on a later line, such as the right side of `verified &&` on
  its own line, Mutineer picked no tests, so the mutant was always
  `no_coverage`, however good the tests were. Now it runs the tests that ran
  the statement. A kill counts. A survivor stays `no_coverage`, because the
  run cannot tell whether those tests reached it, so no survivor is added and
  a score can rise with no test change. Such a mutant can now also end as
  `errored` or `timeout`; like any mutant with no verdict, that counts toward
  the `--threshold` completeness check, so a failure is reported, not hidden.
  This also applies to a later `when` condition, the value of `x rescue y`,
  `&.` arguments and an `||=` value on a later line, and to `--daemon`. A
  branch of a ternary or `if`, and the body of `x if c`, keep the verdict they
  had before.

## [1.6.0] - 2026-10-08

### Added

- **An `unplaceable` mutant status.** Under `--strategy redefine`, a mutant in
  a method whose class or module has no constant name is not run. It is left
  out of the score and, unlike `uncapturable`, out of `no_verdict`, so it does
  not fail `--threshold`. The human report gives it an `Unplaceable:` row, the
  HTML report a count, and the JSON report `summary.unplaceable` and an
  `unplaceable[]` list; `schema_version` is `1.7`.
- **The agent skill installs with `gh skill` and `npx skills` (#125).** It
  moved from `docs/skill.md` to `skills/mutineer/SKILL.md`, the layout of the
  Agent Skills specification, so `gh skill install davidteren/mutineer
  mutineer` finds it and `npx skills add davidteren/mutineer --skill mutineer`
  installs one `SKILL.md` instead of the whole `docs/` site. The site build
  copies that file to `skill.md`, so its URL still works. The skill's
  description now says when to use it, and the README shows how to install it.
- **A `ran_at_load` mutant status** (#187). A mutant on a method-body line
  that ran while the app booted or its class loaded gets this status when it
  survives, or when only the load ran the line. A kill stays a kill. It is
  left out of the score and out of `no_verdict`, so it does not fail
  `--threshold`. The human report gives it a `Ran at load:` row that points
  to `--test-command` to verify these mutants, the HTML report a count, and
  the JSON report `summary.ran_at_load` and a `ran_at_load[]` list, within
  schema `1.7`.

### Changed

- **Mutants no longer run under Coverage with `--boot` or `--rails` (#228).** Coverage
  starts before the app boots so the coverage map can be built, and it used to
  keep running in every mutant fork after that, though nothing read it. It is
  now suspended once the map is built, from a fresh capture or from the cache.
  Coverage that a host process started before the run is left running.
  On a small app whose test calls tiny methods in a loop, the CPU time of a
  whole in-process `--boot` run fell from 0.76s to 0.57s (median of five). On
  the Rails fixture app the run is mostly boot, and the change is within noise
  (1.61s before, 1.60s after). `--daemon` runs its mutants in worker daemons
  that never start Coverage, so its time does not change (3.48s before, 3.44s
  after); the map-building daemon now suspends Coverage after the map too.
- **A mutant runs its paired test files first, then the cheapest (#203).** The
  covering test files used to run in the order the coverage map stored them,
  so a mutant that one fast file kills could still score `timeout` when slow
  files ran first. Now the files that pairing finds for the source run first,
  then the rest from fastest to slowest by the time each file took during
  coverage capture, less the fastest file's time (the startup cost each
  capture pays). The order is fixed for a given cache. Costs compare in
  doubling buckets, so files of close cost keep their path order when a
  rebuilt cache measures them again; a file near a bucket edge can still move,
  so keep `.mutineer/` between CI runs for the most stable `--baseline`. The
  order applies to Minitest (after the seeded class shuffle, with
  `parallelize_me!` classes still last) and to RSpec. `--daemon` runs every
  covering test with no stop, so the order does not change its verdicts. The
  coverage cache now saves these timings, so a cache from an earlier version
  rebuilds once. A complete run gives the same verdicts and `--matrix` rows,
  but the new order can change which mutants time out, so a `--baseline` gate
  can see a one-time change on upgrade.
- **Job selection moved from `Mutineer::Runner` to a new `Mutineer::JobPlan`
  module (#75).** The in-process runner, the `--daemon` backend and
  `--dry-run` share it, so each file now requires what it uses and no
  `require_relative` cycle exists in `lib/mutineer`. The moved methods are
  `collect_jobs`, `filter_since`, `coverage_selection`, `ran_at_load?`,
  `load_verdict`, `abort_if_unclean!`, `test_load_roots`, `source_dirs`,
  `sweep_orphans`, `suppress_map`, `suppressed?` and `result_keys`. These were
  internal methods, so `Runner` keeps no copies. Runs, reports and caches do
  not change.

### Fixed

- **An endless method that only the tests call is no longer `no_coverage`
  under `--rails`, `--boot` or `--daemon` (#209).** Ruby counts no line when
  an endless method such as `def half(x) = x / 2` runs, only its `def` line
  when it is defined. The boot defines it before any test runs, so the forked
  coverage capture never saw that line run. Coverage now also
  counts methods (`Coverage.start(lines: true, methods: true)`), and a test
  that calls such a method covers its `def` line. Coverage caches from earlier
  versions rebuild once.
- **`module_function :name` in a reopened module inside `class << self`
  promotes the method from the earlier opening (#216).** Ruby treats both
  openings as one module, but Mutineer matched them only within one body, so
  it named the method `#<Class:App>::M#c` instead of `#<Class:App>::M.c`.
  The two openings now match by the module's full name. A module whose name
  Mutineer cannot be sure of still matches only within its own body: a path
  such as `self::X` or `Foo::X` written directly inside `class << self`, a
  name under an anonymous class, or a module in a `class << self` inside a
  method or a `class_eval` block. A `module self::X` in a block, or a
  `self::X = ...` in a `class_eval` block, matches only openings in the same
  block. A `self::X` like these now also stays apart from a
  module of the same name outside `class << self`, where a `module_function`
  in that module used to promote its methods.
- **A `module self::X` or `class self::X` in a block is `unplaceable` under
  `--strategy redefine` (#229).** In a block, `self` is not always the
  enclosing class: in `Other.class_eval do` it is `Other`, and in
  `Foo = Class.new do` it is the new class. Mutineer gave these modules a
  known owner on the enclosing namespace, so redefine loaded the mutant onto
  a module the tests never use, and the mutant could falsely survive or
  score `error`. Such a module, everything nested in it, and a
  `self::X = ...` in a block that does not build a class now have
  their owner unknown: redefine reports their mutants as `unplaceable`, and
  `--strategy reload` still runs them. In a `Data.define`, `Struct.new`,
  `Class.new` or `Module.new` block, the module is now named under the
  builder's constant (`Outer::Foo::X#c`, was `Outer::X#c`), so the subject
  names and mutant ids of those methods change. `self::X` directly in a class
  or module body is unchanged.

- **`--daemon` worker databases start as a copy of the test database
  (#222).** Each worker slot's SQLite database used to start from
  `db/schema.rb` alone. Rows the daemon wrote while it booted, in
  initializers or `--require` files, were only in the base test database, so
  a test that read them passed in-process but failed under `--daemon`. On its
  first use, a worker database is now a copy of the base test database (schema
  and rows, made with the SQLite online backup API). The worker still loads
  `db/schema.rb` when the copy's schema differs from it (another schema
  version, or another or no `schema_sha1` checksum in `ar_internal_metadata`),
  for example when the test database is empty, out of date, or set up with a
  plain `load "db/schema.rb"`. That load drops the
  copied rows of the tables it defines.
- **Standalone coverage capture loads the `--require` files (#217).** A run
  without `--boot` requires the sources and then each `--require` (or
  `require:`) file before it forks the mutants, but the coverage capture
  loaded only the sources. A source method that a `--require` file called
  while it loaded was then not seen as run at load, so its mutant was a false
  `survived` instead of `ran_at_load`. The capture and the clean-suite check
  now load the `--require` files after the sources. With or without
  `--boot`, the coverage cache rebuilds when one of them changes, is added,
  is removed, or moves in the load order.
- **`--daemon` loads the `--require` files (#220).** The daemon booted the app
  but never loaded the `--require` (or `require:`) files, so a test that
  needs one failed under `--daemon` and passed in-process. A source method
  that such a file called while it loaded was also not seen as run at load,
  so its mutant could be a false `survived` instead of `ran_at_load`. The
  daemon now loads the files after the app boots, as an in-process run does,
  and the daemon's coverage cache rebuilds when one of them changes.
- **The release workflow publishes only stable tags** (#161). Its trigger,
  `v*.*.*`, also matches a prerelease tag such as `v1.3.1-rc1`, and the only
  guard checked that the tag matched `Mutineer::VERSION`. A prerelease tag
  could then publish the gem and move the floating major tag (`v1`) that
  Action users pin. The workflow now stops with a clear error before any
  publish step unless the tag is a stable `vMAJOR.MINOR.PATCH`.
- **Coverage capture keeps to `capture_timeout` from start to finish.** Under
  `--boot` and `--daemon`, a hung test file ignored the timeout and blocked
  the run; it is now skipped as "timed out", like a standalone capture. A
  process that a test started and left running could keep the result pipe
  open and make a boot-mode capture wait for it to exit. Each capture now runs
  in its own process group, and a timeout stops the whole group, not only the
  test process. A capture whose test finished just before the deadline could
  also lose its valid result and report "invalid coverage output"; it now
  gets a short grace period to read the result. (#101, #129)
- **`--daemon` no longer waits forever on a daemon that stops answering**
  (#101). A mutant whose verdict has not arrived 30 seconds after its own
  timeout is scored `error`, and the daemon is killed and respawned, as after
  a crash. A boot that has not finished after 600 seconds ends the run with a
  message that says so (it is not retried by a second daemon), and shutdown no longer waits on a stuck daemon.

- **A method in a `Data.define`, `Struct.new`, `Class.new` or `Module.new`
  block belongs to the class or module the block builds.** In
  `class App; Argo = Data.define(:url) do def self.load = ...; end; end` the
  subject is now `App::Argo.load`, not `App.load`; at the top level it was
  `.load`, with no owner. Under `--strategy redefine` (the `--rails` default)
  the mutated method was loaded into the wrong class, so the real method never
  changed and every such mutant falsely survived. The class or module is
  named after the constant it is assigned to with `=`, `||=` or `&&=`, through
  parentheses or `begin`, resolved as Ruby resolves the assignment: `X` in the
  current namespace, `::X` and any path at the top level from `Object`,
  `self::X` under the current class. When it cannot be named statically (no
  constant, a relative path such as `User::Permission` inside a namespace, or
  a constant assigned in `class << self`), redefine reports its mutants with
  a new status, `unplaceable`, rather than load them onto the wrong class;
  reload still runs them. `module_function :name` in a `Module.new` block
  promotes that module's method. Mutant ids for these subjects change:
  regenerate `ignore:` entries and baselines that name them.
- **The automated release PR gets its required CI checks without a token
  secret (#85).** `release-pr.yml` pushes the release branch with the default
  `GITHUB_TOKEN`, which starts no other workflow, so the four required checks
  never ran and the PR stayed blocked until a person closed and reopened it.
  The job now dispatches `ci.yml` on the release branch (CI gained a
  `workflow_dispatch` trigger), and those runs report the required checks on
  the PR's head commit. With a `RELEASE_PR_TOKEN` secret set, the push
  triggers CI as before and no dispatch is made.
- **Code that runs while the app boots or a class loads no longer gives a false
  `survived` or `no_coverage`** (#187). A class body such as
  `ALL = [price(3)].freeze` runs `price` before any mutant is applied. Under
  `--strategy redefine` (the `--rails` default) the load never runs again, so
  a test that checks `ALL` saw the original value and the mutant falsely
  survived. Under `--rails` or `--boot` no test was credited with lines that
  ran during boot, so those mutants were falsely `no_coverage`. Mutineer now
  reads the lines that ran at load (from the boot, or from requiring the
  sources in standalone capture) and reports these mutants as `ran_at_load`,
  under both strategies and with `--daemon`: reload runs the file's class body
  again but not an initializer or another file's code, so a survivor there is
  not trusted either. Under `--boot` with redefine, a
  lazily loaded class (Zeitwerk, `autoload`) is loaded before the boot lines
  are read, so its class body counts as load too. A baseline survivor that is
  now `ran_at_load` is listed as fixed, not as a regression. Standalone
  coverage caches from earlier versions rebuild once. A one-line or endless
  `def` keeps its body on the `def` line, which Ruby counts when the method is
  defined, so Mutineer reads the method's call count at load for it instead
  (#209).
- **A boot file that prints to stdout no longer breaks the daemon handshake
  (#102).** Output from `puts`, `STDOUT`, `$stdout`, a direct fd 1 write, or a
  subprocess reached the JSON channel before the ready message, so the daemon
  failed with "daemon exited before the handshake". The daemon now keeps a
  private copy of its original stdout for the protocol and points the app's
  stdout at stderr, where that output stays visible.
- **A class or module opened inside `class << self` belongs to the singleton
  class (#208).** In `class App; class << self; class Q; def q1 ...` the
  subject was `App::Q.q1`, a class method of a constant Ruby never defines:
  `Q` is `App.singleton_class::Q`, and `q1` is an instance method. It is now
  `#<Class:App>::Q#q1` with no known owner, as is a class or module opened in
  a builder block there, and anything nested in either. Inside a builder
  block, `class << self` opens the built class's singleton class, so a class
  or constant there is named under it, for example `#<Class:App::P>::W`. Under
  `--strategy redefine` loading the mutant raised `NameError` and scored
  `error`; redefine now reports these mutants as `unplaceable`, and reload
  still runs them. A compact `class Foo::X` and a top-level `class ::X` or
  `::X = Class.new do` there are named as written (`::X` as `X`, now with
  instance methods) and are owner-unknown too: redefine reopens them without
  the singleton class, so constants their bodies look up through it would not
  resolve. `module_function :name` in a body whose owner is unknown now
  promotes that body's own methods, wherever it is: a `Foo::X = Module.new`
  block's `c` is `Foo::X.c`, not `Foo::X#c`, and a def in an anonymous
  `Class.new` block is no longer promoted by a `module_function` of the module
  around it. Mutant ids for these subjects change: regenerate `ignore:`
  entries and baselines that name them.

## [1.5.0] - 2026-10-06

### Added
- **`--timeout SECONDS` and `--capture-timeout SECONDS`**, also `timeout:` and
  `capture_timeout:` in `.mutineer.yml`. They set the in-process per-mutant
  time limit (default 10s) and the coverage-capture time limit (default 120s),
  which were fixed. On a large Rails suite the clean run of the unmutated
  tests took longer than 120s, so every run that offered the whole suite
  stopped as not green, and a mutant on a line many tests cover took longer
  than 10s and was scored `timeout`. `--daemon` keeps its own per-mutant
  limit but uses `--capture-timeout` for its coverage capture;
  `--test-command` uses neither. Either backend warns about a limit it was
  given and does not use.
- **`--cache-dir DIR`**, also `cache_dir:` in `.mutineer.yml`, sets where the
  coverage cache is written (default `.mutineer`, as before). Two runs from the
  same project root shared `.mutineer/coverage.json` and could overwrite each
  other's map; each can now have its own directory. `--daemon` uses it too.
  A blank value (an unset CI variable) exits 2 rather than writing the cache
  into the project root.
- **The README states how timeouts affect the score** (#62): a timed-out
  mutant is left out of the score, and counts as a mutant with no verdict
  under `--threshold`.
- **`--matrix` reports which tests kill each mutant** (`matrix: true` in
  `.mutineer.yml`). Each mutant runs every test in its covering files instead
  of stopping at the first failure, and the child sends each test's outcome to
  the parent as it is recorded. The report names blind tests, which ran in a
  complete row and killed no mutant, and redundant tests, whose every kill
  another test also makes. Redundancy is judged one test at a time, so delete
  redundant tests one at a time. The human report lists up to 20 of each, the
  HTML report all of them, and the JSON report moves to schema `1.5` with a
  `matrix` block that appears only with the flag. A test is its file and its
  id (the example id under RSpec), so examples that share a description stay
  apart and an example whose generated description changes with the mutant
  stays one test. Verdicts, the score and the exit code do not change: each
  mutant gets the verdict a run without the flag gives. After a serial test
  fails, an exit, a crash or the timeout in a later test, class or group
  leaves it `killed`; an end in the code that run still reaches (the failing
  test's class wrapper or group hooks, the suite's own cleanup) and a failure
  in a `parallelize_me!` class keep the exit status. A row is complete only
  when the child's stream arrived in order and every test reported (under
  Minitest the recorder saw every test, under RSpec every planned example),
  so a caught `Interrupt` leaves it incomplete. The human report names up
  to 20 incomplete rows and the HTML and JSON reports all of them; the human
  and HTML reports warn not to delete a blind test until its rows are
  complete.
  Minitest and RSpec 3.3+ are supported, on the in-process backend only;
  `--daemon`, `--test-command`, `--fail-fast` and `--dry-run` exit 2 with it.
  `--no-matrix` and `--no-fail-fast` beat the matching `.mutineer.yml` key,
  so a file that sets one can still run with a flag that conflicts with it.
- **`no_coverage[]` and `uncapturable[]` name each mutant.** Every entry in
  the JSON report now has `operator`, `token` and `id`, as `ignored[]` has, so
  mutants on one line can be told apart and an `id` can go in `ignore:`. The
  entries are sorted by `(file, line, operator, id)`. `schema_version` is `1.6`.

- **The site and README explain "clean-room" and compare Mutineer with
  Mutant**, and the landing page hero has a one-minute explainer video. It
  plays at 55% volume while in view (not with reduced motion; muted until
  the first click or key where the browser requires it), pauses when it scrolls
  away or the tab is hidden, and has an Enlarge button.

### Changed
- **The human report has a `Timeout:` row**, and the score line lists timeouts
  apart from errored mutants. Before, the `Errored:` row and the score line
  added the two together, while the JSON report kept them apart. The HTML
  summary now shows a `timeout` count apart from `errored` too.
- **A test file given as a source after `--test` exits 2.** `--test` takes one
  file, so in `mutineer run app/x.rb --test spec/a_spec.rb spec/b_spec.rb` the
  second spec became a source to mutate, and the run tested with one spec file
  without a word. Now a source named `*_test.rb` or `*_spec.rb` inside a
  `test/` or `spec/` directory, given with `--test`, is a usage error that says
  to repeat `--test`. The usage line now reads `--test <test> [--test <test>...]`.

### Fixed
- **The RSpec runner keeps what gems configured before the run.** It called
  `RSpec.reset`, which drops the whole configuration. Under `rails: true`, a
  `--boot` file or `require:`, the app's gems load first, so a setting such as
  rspec-retry's `verbose_retry` was gone, and a support file that set it
  raised `NoMethodError`. The run stopped with "the unmutated suite is not
  green". The runner now calls `RSpec.clear_examples`, which keeps the
  configuration. Hooks that gems added now apply too: an example with
  rspec-retry's `retry: 3` runs up to 3 times per mutant, as under `rspec`.
- **`--since` no longer scores a file that Git ignores** (#168). A file
  outside the index is scored in full, so a new file is not missed. That
  check also caught files that Git ignores on purpose (`.gitignore`,
  `.git/info/exclude` or the global excludes file), such as generated code
  inside a directory run. Those files now get no mutants under `--since`,
  and a warning names each one. Other untracked files are still scored in
  full, and so is a file when Git cannot tell, such as one beyond a symlink or
  inside a submodule.
- **The human report escapes control characters from the source** (#163).
  A surviving line that held a terminal control byte (for example ESC) was
  printed as that byte, so it could change what the terminal showed. The
  token, the replacement, the diff lines, method names, file paths and the
  kill matrix's test names now print each control character except tab as
  its Ruby escape (`\e`), and a byte that is not valid UTF-8 (a Latin-1
  source) as `\xNN`. The JSON and HTML
  reports already escaped text and do not change.
- **One edit on a line is scored once** (#159). Some opt-in operators emitted
  two mutants that give the same source: `literal_mutation` on `0` (the
  "change to 1" and "add 1" rules), `negation_removal` on `!!x` (either `!`
  removed), and `chain_link` or `operand_removal` on a repeated part such as
  `a.b.b.c` or `x || x`. Each copy had its own id, so one surviving edit
  counted twice. Now only the first copy on a line runs. Copies that start
  on different lines (a multi-line chain) both stay, so `--since` never
  loses the edit. Ids are assigned before the copy is dropped, so every kept
  mutant keeps its id, and the dropped copy's id simply stops appearing.
  Default runs do not change. If you use these operators with `--baseline`,
  regenerate the baseline after upgrading: the score can move with no code
  change, and in a full (unscoped) comparison a dropped copy that survived
  is listed as fixed. An ignore entry for one copy's id still ignores only
  that copy; the other copy still runs.
- **`# mutineer:disable-line` inside a string no longer silences a line**
  (#158). The marker was found with a text search, so a string such as
  `"# mutineer:disable-line"` ignored every mutant on its line and left
  them out of the score. Only a real `#` comment counts now. A heredoc or
  regex that holds the text is ignored too.
- **`./lib/x.rb` and an absolute path pair with a test** (#104). Auto-pairing
  found the test for `lib/calc.rb` but not for `./lib/calc.rb` or the
  absolute path to the same file. It reported "no test found by convention"
  and exited 2. A file argument inside the project is now made relative to
  the project root first, so equivalent spellings (`./`, `..`, absolute)
  pair with the same test and run once. A symlink keeps its own name, so it
  stays a separate source from its target. Reports show that root-relative
  path. A path outside the project stays as typed.
- **A mutant on another line of a multi-line statement runs its tests**
  instead of being reported as `no_coverage`. Ruby counts one line of a
  statement only. When the mutant's own line has no count, the runner now uses
  the tests that ran the statement that holds the mutation. A heredoc body
  belongs to its statement. This fallback skips a first or last line that also
  holds other code, such as the `def` line, and the body of `x while c` and
  `x until c`. It also gives no tests to a mutant in code of the statement
  that runs only sometimes: a `when` or `in` condition, a `rescue` class
  list, a parameter default, the rescue side of `x rescue y`, the value of
  `||=` or `&&=`, the operand of `defined?`, the right side of `a ||` or
  `a &&`, a branch of `x if c`, `x unless c`, a ternary or `else`, the
  pattern of `v in p` or `v => p`, an
  argument or block of `x&.m(...)`, and the value of `x&.m += v`. Those
  mutants stay `no_coverage`, as before.
- **A survivor diff for a multi-line mutant applies with `git apply`** (#106).
  The JSON `diff` header always read `@@ -N +N @@`, even when the mutant
  removed two lines and added one, so `git apply` rejected the patch as
  corrupt. The header now carries each side's line count (`@@ -3,2 +3 @@`).
  A one-line diff keeps its old header. A mutant that empties a line now
  shows that empty line as a `+` line. A side whose last line has no final
  newline gets `\ No newline at end of file`. Lines of a CRLF file now keep
  their `\r`, so the patch applies to that file.
- **Split test files pair with their source** (#87). A source such as
  `app/foo/bar.rb` now also uses `test/foo/bar_upsert_test.rb` and
  `test/foo/bar_guards_test.rb`, together with `test/foo/bar_test.rb` when
  that file exists. The same names under `test/lib/` pair with a `lib/`
  source. Before, only the exact `bar_test.rb` name was tried, so a suite
  split across `bar_*_test.rb` files was skipped and a gate could pass with
  no mutants run. A spec the old rules already find is unchanged. The
  split name is left for `user_session.rb` when that file exists, so
  `user.rb` does not run `user_session_test.rb`. The same rule holds outside
  `app/` and `lib/`: `src/user.rb` does not take `test/src/user_session_test.rb`
  when `src/user_session.rb` exists. A longer source claims a split file
  only when that source itself searches the directory the file is in.
  A failed capture of `test/foo/bar_upsert_test.rb` can mark `app/foo/bar.rb`
  uncapturable only when no successful capture covered that source and
  `bar_upsert.rb` does not exist. A test outside that directory does not,
  and neither does a source that only shares the test basename.
  `user_session__test.rb` stays with `user.rb` when `user_session.rb`
  exists, because that name is not the exact test or a split test for
  `user_session`. A failed exact spec in the mirrored `spec/` or `spec/lib/` directory
  marks an `app/` or `lib/` source the same way. A failed spec in another
  directory does not. A project rooted at `/` still finds split tests
  inside that root. A stored failure keeps the pairing from the moment it
  was checked. Adding or deleting a longer source rebuilds the coverage
  map, so that failure is not moved onto the shorter source.
- **A blank `operators` key no longer runs zero mutants and exits 0** (#167).
  `operators:` with no value became an empty list. The run made no mutants
  and the gate passed. A blank operator list is now an error, and so is a
  list of only unknown operator names. An empty `require` or `ignore` list
  is still valid. `--operators` on the command line still replaces the
  file list, including a blank or unknown file list.
- **The daemon no longer runs the tool's Ruby settings inside the app** (#100).
  Open3 keeps a variable when the spawn hash omits it, so a parent `RUBYOPT`
  ran inside the app. The child now gets the environment Bundler saved before
  it activated, passed with `unsetenv_others`. The app keeps its gem home,
  excluded groups, Bundler config, and chruby path. An `RBENV_VERSION` or
  `ASDF_RUBY_VERSION` already in the environment stays. That pin is often
  the Ruby that started the tool. `.ruby-version` applies only when no pin
  is set. The tool's `RUBYOPT` and `RUBYLIB` do not reach the child, including
  a value Bundler had saved. A gem home, `BUNDLE_PATH`, or `BUNDLE_WITHOUT`
  reaches the child only when Bundler saved the app's value. The same
  rule covers `GEM_PATH` and `BUNDLER_VERSION`. An rbenv version
  bin under `RBENV_ROOT`, or under `~/.rbenv` when that variable is unset,
  leaves `PATH` only when that root has a shim directory. An asdf version
  bin leaves only when an asdf shim directory exists, including
  `ASDF_DATA_DIR/shims`. Without that shim, the bin stays and `bundle` can
  still be found. The app Gemfile, an explicit Ruby pin, and Rails env are
  applied after that.
- **The Action refuses to run when `output` and `baseline` are the same file** (#160).
  That setup used to work, and a failing run copied its report onto the
  baseline. The next run then treated the failed report as the baseline, so
  the gate could pass. The Action now stops before the run and exits 2.
  The baseline may come from the `baseline` input, from `--baseline` in
  `extra-args`, or from `.mutineer.yml`. A numeric path such as `123` is
  read the same way as the CLI. Write the report to a separate path. Copy
  that file onto the baseline in a later step, and only when this step
  exits 0. You can also refresh the baseline with the CLI, and keep the
  file only when the run exits 0. The next release moves the `v1` tag, so
  workflows on `@v1` get this refusal then.
- **A mutation no longer leaves a heredoc body behind as Ruby** (#134).
  Replacing a node deletes the heredoc opener and not the body. The body
  then parses as code, raises, and counts as a kill. A mutation that drops
  the opener is skipped. A replacement that still contains the opener stays.
- **A bare `public`, `private` or `protected` ends `module_function` mode**,
  so later `def`s in the module body are named as instance methods, not
  singleton methods (#144).
- **Turning on reduced motion mid-visit finishes the landing page count-ups**,
  so no number keeps changing after the visitor asks for less motion (#176).
- **`rake site:build` can no longer delete a directory such as `lib/` or
  `.git`** (#162). The task removed the destination it was given, and only
  refused the checkout, its parents and `docs/`. It now always builds into
  `_site/` at the checkout root, and `rake "site:build[DEST]"` and
  `SITE_BUILD_DEST` are gone.
- **Documentation matches the 1.4 behavior.** Config examples use supported keys,
  agent loops check the exit code and a real score, and report totals explain
  partial `--fail-fast` runs. The README lists every config key and its validation
  rules. API README links work outside GitHub, repeated changelog headings have
  unique anchors, and the website checks validate built links and anchors.
  Mutant-id wording and the gem's Minitest/RSpec description are also corrected.
- **A mutant in a nested method counts once** (#157). A `def` inside
  another method is a subject of its own, but most operators also mutated
  its code on the outer method. The same edit then counted twice in the
  score, with two ids. Every operator now skips a nested `def` when it
  mutates the outer method. A `def` inside `class << obj`, where `obj` is
  not `self`, is not a subject, so the outer method still mutates its code.
  `array_literal`, `chain_link`, `condition_true`, `condition_false`,
  `operand_removal`, `operator_assignment` and `return_nil` skipped that
  code before. Their new mutants there can show as new survivors against a
  baseline.

  A mutant id includes an ordinal among the mutants with the same operator
  and token in a subject. When the duplicates leave the outer method, the
  ordinals of its own mutants change. An old duplicate id can then name a
  different mutant on the outer method, and an `ignore:` entry or a
  baseline entry with that id applies to that mutant with no warning. If
  your code has nested methods, regenerate the `ignore:` entries and the
  baseline for the outer methods.

  Under `--strategy redefine` (the `--rails` default), a mutant in a nested
  method can survive or error even when a test would catch it. `redefine`
  loads only the inner method, and a call to the outer method defines the
  original inner method again. Before, the copy of the edit on the outer
  method was killed. Now each edit has one verdict, from the inner method.

## [1.4.0] - 2026-09-30

### Added
- **Condition-forcing operators** (Tier-2, opt-in via `--operators`):
  `condition_true` and `condition_false` replace an `if`/`elsif`/`unless`,
  ternary, modifier or `case`/`in` guard condition with `(true)` or `(false)`, so
  its branch always runs or never runs. A surviving mutant means no selected
  test detected the forced condition. A literal condition, also in
  parentheses, makes no mutant: forcing it changes nothing or repeats the
  `boolean_literal` flip. A condition that holds a heredoc makes no mutant.
  A condition that assigns a variable keeps its code, and only its value
  is forced (`(m = x; true)`), so later code still sees the variable.
  The never-runs side of an else-less conditional can
  be the same program as the `nil` that `statement_removal` or `return_nil`
  puts in its place; it is still made, so these mutants and their ids do not
  depend on which other operators run.
- **Operator-assignment operator** (Tier-2, opt-in via `--operators`):
  `operator_assignment` swaps the operator of a compound assignment:
  `+=` <-> `-=`, `*=` <-> `/=`, and `%=` and `**=` -> `*=`. It covers local,
  instance, class and global variables, constants, calls (`a.b += 1`) and
  index calls (`a[i] += 1`). The `arithmetic` operator never sees these
  forms, because Prism does not parse them as calls. The operator does not
  change `||=`, `&&=`, or the bitwise and shift forms (`|=`, `<<=`).

### Fixed
- **A typed `--rails`, `--verbose` or `--debug` beats `rails: false` and
  `verbose: false` in `.mutineer.yml`** (#103). The flag was dropped, so the
  run went on without Rails boot or verbose output. The config layers now keep
  only the keys the user wrote, and "did the user write this" comes from those
  keys, not from a hand-kept list.
- **`framework: rspec` in `.mutineer.yml` survives test pairing** (#103).
  Pairing re-detected the framework from the test file names, so an RSpec
  suite in `test/calc_test.rb` ran under Minitest.
- **A bad number is an error, not a rounded value** (#105). `--jobs 1.9` and
  `--baseline-epsilon abc` no longer become `1` and `0.0`. One option schema
  parses each value once, where it enters, for both the command line and
  `.mutineer.yml`.
- **`--since` keeps a source file that git does not track yet** (#156). Before,
  such a file counted as unchanged. The run scored no mutants, and a positive
  `--threshold` still exited 0. The file is now new in full, so all its
  mutants run.

### Changed
- **These now exit 2 with a message that names the option**: `jobs: 1.9` or
  `jobs: true` in `.mutineer.yml` (before: `1`, or a crash); a bad, negative
  or non-finite `--baseline-epsilon` (before: `0.0`); a boolean key in
  `.mutineer.yml` that is not `true` or `false`, such as the string `"yes"`
  (before: `false`).
- **`--jobs` takes plain digits only.** `0x2`, `+2`, `" 2"` and `1_0` exit 2.
  Before, `Integer()` read them as 2, 2, 2 and 10. `--threshold` and
  `--baseline-epsilon` take a plain decimal, such as `2` or `2.5`, from a
  string. `0x10`, `+2`, `1_0` and `1e2` exit 2. Before, `Float()` read them
  as 16.0, 2.0, 10.0 and 100.0.
- **A string option that gets `true`, `false` or no value exits 2**, such as
  `only: false` or `baseline:` in `.mutineer.yml`. A blank `since` also exits 2,
  in the file and on the command line, so an unset shell variable does not
  turn scoping off. `since: false` still means no scoping.
- **Config file errors start with the file and key**, for example
  `.mutineer.yml: threshold must be a number between 0 and 100`, where they
  started with `--threshold`.
- **The docs site is built in CI** — a Pages workflow runs `rake site:build`
  and deploys the result, so the YARD HTML under `/api/`, `llms-full.txt`,
  `json-schema.html` and `sitemap.xml` are no longer committed. CI checks
  that the site builds, in place of `rake yard:pages:check`. The site keeps
  its URLs (#153).

## [1.3.0] - 2026-09-29

### Changed
- **Mutant ids now include the project-relative file path** (#126). Before, two
  mutants with the same method name, operator and token in different files got
  the same id. That happened with a top-level `def` or block in two files, and
  with a class reopened in another file. One `ignore:` entry then suppressed
  both mutants, and `--baseline` could hide a new survivor behind an old one.
  - Every survivor id changes once in this release. This affects any external
    tool that tracks survivors by id.
  - Moving or renaming a file now changes its ids.
  - Ids follow the project root: the directory mutineer runs from, or the
    Action's `working-directory`. A run from a different root gives different ids.
    mutineer finds `.mutineer.yml` by walking up, so a run from a subdirectory
    prints one `[mutineer]` warning that the loaded ignore ids will not match.
  - A source outside the project root uses its absolute path, so its ids differ
    between machines.
  - Two methods with the same qualified name in one file (for example two
    top-level `def index` in two DSL blocks) now get different ids. The second
    and later ones hash their position among those methods; the first keeps its
    id.
- **The JSON report marks its id format** (schema `1.4`, additive).
  `summary.id_format` is `2` for ids that include the file path.
  `summary.legacy_id_matches` counts old-format `ignore:` entries (`ignore`) and
  survivors matched only through an old-format baseline id (`baseline`). The
  GitHub Action shows one warning annotation when either count is not zero.

### Deprecated
- **Old-format ids in `ignore:` and in baselines.** Matching on them is removed
  in 2.0. Replace each old `ignore:` entry with the new ids from the warning
  (only the intended ones when it over-matched several mutants).
  Regenerate a baseline (`--format json`) only after every gate that reads it
  runs this version or later (the Action's `version:` pin, your CI
  `Gemfile.lock`). An older version treats every new-format survivor as new.

### Fixed
- **`module_function :name` and `module_function def name` promote only
  their own module's methods** — a class or module in the same file with a
  method of the same name kept an instance method in Ruby, but mutineer
  named it as a class method. `--strategy redefine` then mutated a method the
  tests never call, so a killable mutant falsely survived, and
  `--only Class#name` selected nothing (#98). The affected methods now get
  their correct names, so their mutant ids change: regenerate any ignore
  entries or baseline survivors that pointed at them.
- **A root-anchored reopening names the top-level constant** — a
  `module ::Root` or `class ::Solo` written inside another module now gives
  `Root` and `Solo`, not `Outer::Root` and `Outer::Solo`. This applies to every
  method in such a body, with or without `module_function`, so their mutant
  ids change too. `--strategy redefine` rebuilds such a body's scope as
  written (`module Outer` then `class ::Solo`), so a constant from `Outer`
  still resolves in the mutated method, as it does under `reload`. Before,
  the method raised NameError in the test, which counted as a false kill
  (#145).
- **Old-format ids keep working, with a warning** (#126). An old-format
  `ignore:` entry still suppresses the mutants it matched before. The run prints
  one `[mutineer]` warning per entry with each new id, its file and its method.
  When the entry matched several mutants (in different files, or same-named
  methods in one file), the warning says it
  over-matched and to keep only the ids for the mutant you meant to ignore. A
  `--baseline` file without `summary.id_format` matches on new ids, or on old
  ids from the same file, so no survivor reads as new or fixed only because its
  id changed. A stored file outside the project root (a baseline written on
  another machine) matches on the old id alone. The run prints one
  `[mutineer]` warning to regenerate the baseline.

## [1.2.0] - 2026-09-28

### Added
- **Operand-removal operator** (Tier-2, opt-in via `--operators`):
  `operand_removal` replaces `a && b` with `(a)` and with `(b)`, and does the
  same for `||`, `and` and `or`. The mutant survives when no test needs the
  operand that the mutant removes. The operator never keeps a jump operand
  (`return`, `break`, `next`, `redo`, `retry`) alone, because a jump does not
  parse in a value context. It never removes an operand that holds a heredoc,
  because the heredoc body stays behind as code. It skips nested method
  definitions, because mutineer mutates each one as its own method.
- **Array-literal operator** (Tier-2, opt-in via `--operators`):
  `array_literal` replaces a non-empty array literal, such as `[a, b]` or
  `%i[a b]`, with `[]`. The mutant survives when no test checks the contents
  of the array. The operator skips an implicit array (`x = 1, 2`), an array
  that holds a heredoc, and nested method definitions.
- **Sources also pair with Minitest's `test/**/test_*.rb` files** — after the
  `_test.rb` forms, so existing projects pair as before. `lib/helper.rb` does
  not pair with the `test/test_helper.rb` support file. A failed capture of a
  `test_<name>.rb` file now marks `<name>.rb` uncapturable, as `<name>_test.rb`
  does (#120). Without `framework:` set, a source with `spec/<name>_spec.rb`
  and `test/test_<name>.rb` but no `<name>_test.rb` now pairs with the
  Minitest file, as the "Minitest first" order says.

### Fixed
- **`reload` loads the mutant by an absolute path** — a relative source path
  gave the mutant relative backtrace paths, so code that checks its own frames
  by absolute path failed for every mutant, a false kill (#123).
- **`require "test_helper"` works without `RUBYOPT`** — a standalone run puts
  `lib`, then each test file's `test_helper.rb` directory, on the load path,
  as boot mode and `rake test` do. A run where no test records coverage because
  captures failed now exits 1 instead of reporting N/A (#119).
- **A disable-line marker warns about an operator it does not know** — a
  reason written without `--` became part of the operator name, so the marker
  suppressed nothing and said nothing (#124). A marker followed only by spaces
  or commas, such as `disable-line  -- why`, now disables the whole line.
- **Coverage capture and the clean check run each source once** — they read
  sources with `load`, so a test's own `require` ran them again: a `Struct`
  superclass raised `superclass mismatch`, and load-time code ran twice (#122).
  A mutant of such a class still errors under `--strategy reload`, which loads
  the mutated file again; `--strategy redefine` runs it.
  Code that guards itself to run once (`unless defined?(X)`) can now show as
  covered, so its mutants run where they were `no_coverage` before.
- **A red unmutated suite now shows why it failed** — in a standalone run, the
  Minitest summary or RSpec output of the failing test, with its failure
  message, goes to stderr before the "not green" error. A passing run prints
  nothing extra. Boot mode (`--rails`, `--boot`) is unchanged (#121).

## [1.1.0] - 2026-09-28

### Added
- **Safe-navigation operator** (Tier-2, opt-in via `--operators`):
  `safe_navigation` replaces `&.` with `.`. The mutant survives when no test
  passes `nil` to the call.
- **Range operator** (Tier-2, opt-in via `--operators`): `range` replaces
  `..` with `...` and `...` with `..`. The `..` -> `...` mutant survives when
  no test checks the last element of the range. Endless ranges (`1..`) are
  skipped, because `(1..)` and `(1...)` give the same result for slicing,
  `include?`, `===` and pattern matching.
- **Negation-removal operator** (Tier-2, opt-in via `--operators`):
  `negation_removal` removes the `!` from `!x` and the `not` from `not x`.
  The mutant survives when no test depends on the negated value. The
  explicit form `x.!` is skipped, because `x.` does not parse.

### Changed
- **Stderr of tests and specs is visible** in the in-process and `--daemon`
  runs. Mutineer silences stdout once per child process and no longer hides
  stderr, so its own child diagnostics always reach you. `--test-command`
  runs still capture stderr with stdout and show it under `--verbose`.
- **A mutant's test run stops at the first failing test** — one failure
  already kills the mutant, so the forked child does not run the tests that
  remain. Killed mutants cost less time, and survived mutants cost the same.
  Under Minitest, when the outer reporter of the run records a failure or an
  error (a skip does not count), each remaining test and each remaining test
  class returns before it starts. A skipped class does not start its
  class-level hooks. The run does not unwind: a class that is running
  finishes normally, so its `after_all` hooks and a class-level
  `transaction { super; raise ActiveRecord::Rollback }` still run. RSpec runs
  with `--fail-fast`. This applies to the in-process backend only: coverage
  capture and the clean checks still run every test, and the `--daemon` and
  `--test-command` backends do not change. The CLI `--fail-fast` flag keeps
  its meaning. On rack's `lib/rack/utils.rb` (`--jobs 1`), a full run takes
  about 35–41 s instead of about 86–89 s. With the same coverage map, the
  verdicts are the same.
- **The mutant run uses a fixed Minitest seed** — with the stop, the test
  order can decide the verdict, so the child runs Minitest with seed `1`
  unless the environment sets `SEED`. The same code then gives the same
  verdict on each run. Coverage capture and the clean checks keep the random
  seed, so the clean check runs the tests in a random order while each mutant
  run uses the fixed order. RSpec keeps its configured order: a suite configured with
  `config.order = :random` can still get a different verdict on each run for
  the case below. In an order-dependent Minitest suite, the fixed seed makes
  a false `killed` happen on every run or on no run, not on some runs.
- **A mutant whose failing test runs before a hanging test is now `killed`,
  not `timeout`** — the run stops at the failure, before the hang. The tests
  did detect the mutation, so `killed` is the correct verdict. If the hanging
  test runs first in the fixed order, the verdict stays `timeout`. Compared
  with a baseline from an earlier version, the score usually goes up. In an
  order-dependent suite it can also go down: a mutant that a random order
  killed on some runs can survive on every run in the fixed order. A change
  to the tests can change the fixed order, so a later run can move such a
  mutant from `killed` to `timeout`, and a `--baseline` gate then reports a
  score drop.
- **Some runs still run most tests** — Minitest `parallelize_me!`, and Rails
  `parallelize` above its threshold (by default more than 50 tests in the
  child, or at any test count when `PARALLEL_WORKERS` is 2 or more in the
  environment), queue their tests before the first result comes back, so the
  queued tests still run. The verdict is the same as before. Below the
  Rails threshold, the tests run one after the other in the child, and the
  stop works.

### Fixed
- **Tests that reopen `$stdout`** (Minitest's `capture_subprocess_io`,
  RSpec's `to_stdout_from_any_process`) no longer make a green suite
  "not green" or count as false kills.
- **Test or source files that print while they load** no longer make coverage
  capture fail with `invalid coverage output`. The capture subprocess now
  sends its result over a separate pipe, not over stdout.
- **Chain-link operator** (Tier-2, opt-in via `--operators`):
  `chain_link` drops one call from a chain, with its arguments and block
  (`user.account.name` -> `user.name`). The mutant survives when no test tells
  the chain apart from the same chain without that step. Conversions and copies
  (`to_s`, `to_a`, `dup`, `freeze`, ...) and `new` are never dropped.

## [1.0.2] - 2026-09-21

### Added
- **AI-readable docs wiring**: HTML pages with Markdown twins now advertise
  `rel="alternate" type="text/markdown"`, `index.md` is the landing/CLI
  essentials twin, `skill.md` is listed under Optional in `llms.txt`, and
  `sitemap.xml` is generated from the same catalog as `llms.txt` (#91).
- **Single-source CLI contract**: exit codes and `--threshold` live in
  `docs/fragments/contract.yml`; `rake docs:generate` writes `llms-full.txt`,
  `json-schema.html`, and the marked copies so they cannot drift (#82).
- **YARD API on Pages**: the current gem's YARD HTML is published at
  `/api/`, linked from the docs site, and `rake yard:pages:check` keeps it
  from lagging the shipped sources. `documentation_uri` stays the Pages
  root (#92).

## [1.0.1] - 2026-09-18

### Added
- **RubyGems `documentation_uri`**: the published gem now points at the docs
  site (`https://davidteren.github.io/mutineer/`) so gem-page discovery
  reaches the Pages docs (#90).

### Fixed
- **A red unmutated suite can no longer pass a mutation gate** — coverage
  capture now keeps the original Minitest/RSpec result, and a failing clean run
  aborts with the existing smoke-check error (exit 1) instead of scoring those
  assertion failures as killed mutants. A warm coverage cache re-checks the
  current suite and cannot bypass this (#96).
- **Concurrent external runs no longer restore each other's source files** —
  swap and orphan recovery share one exclusive OS lock per source, acquired
  before reading or healing. A live owner's mutant and backup stay intact; a
  dead owner's backup still restores the original bytes (#99).
- **Coverage cache now invalidates when a required test helper changes** —
  a successful map records fingerprints of project-local loaded Ruby files,
  old cache entries without that data rebuild, and a helper-only edit no
  longer hides a new survivor behind a stale 100% score (#97).
- **Release version calculation ignores floating major tags** — `release-pr.yml`
  selects the newest complete `vMAJOR.MINOR.PATCH` ancestor and validates the
  next version before writing files, so a later `v1` tag can no longer produce
  `v1..1` (#95).

## [1.0.0] - 2026-09-08

The GitHub Action's PR default changes in this release, which is why it is a
new major: workflows pinned to `davidteren/mutineer@v0` keep the old full-scan
behavior; upgrading to `@v1` opts into diff-scoped PR runs (details under
Changed).

### Added
- **The Action reports where CI readers look**: with the default JSON format it
  writes a score/pass-fail table (plus the baseline delta, when `baseline` is
  set) to the job step summary, and emits one `file=…,line=…` annotation per
  surviving mutant (up to 50; the summary lists the first 20, the full set
  stays in the JSON report) so results land on the PR diff instead of only in a
  collapsed log group — `error` level when the gate failed, `warning` when it
  passed. When `output` is unset the JSON report is routed to a temp file and
  still printed to the log, and the `report` output now exposes the report
  path in both cases so a later step can consume the JSON without scraping
  the log (#86).
- **Progress during the run**: every backend prints `[mutineer] N/M mutants
  (P%)` to stderr at each 10% step, so a long run is never silent between
  config resolution and the report. Stdout stays byte-exact for `--format json`
  and `--output`. `WorkerPool#run` gains an optional `on_result:` callback for
  this (called in the parent per reaped result) (#86).

### Changed
- **PR runs scope themselves in the GitHub Action**: on `pull_request` events
  the `since` input now defaults to the PR base, so the action grades just the
  diff out of the box. **Migration note (the reason for the major bump)**: a
  PR gate that previously full-scanned now scores only the PR's changed lines,
  so `threshold` applies to fewer mutants. Stay on `@v0` to keep the old
  default, or pass `since: none` on `@v1` for full scans. Workflows that
  already pass a non-empty `since` are unchanged (an explicit empty string is
  indistinguishable from unset and picks up the new default). A PR with no
  changed source lines (docs- or test-only) scores zero mutants and passes the
  scoped gate vacuously; keep a full-scan baseline refresh on main as the
  backstop. With `use-bundler: true` the caller's Gemfile picks the gem, and
  the new default needs mutineer >= 1.0.0 (the action enforces the floor with
  a clear error). The action scopes to the PR's exact base commit from the
  event payload (immune to the
  base branch advancing mid-job), falling back to a fresh fetch of the base
  branch tip; when neither can be resolved it warns and runs without an
  action-provided `--since` (a `.mutineer.yml` `since:` key, if any, still
  applies). The default deliberately does NOT fire on `pull_request_target`:
  checkout there defaults to the base branch, so auto-scoping would diff the
  base against itself and green the gate on an empty run (#86).
- **`--baseline` on a diff-scoped run gates on new survivors only**: a
  `--since` run's score covers only the changed-line mutants, a different
  denominator from a full-run baseline, so comparing the two scores
  manufactured false regressions (a 3/4-mutant PR at 75% "dropped" from a
  92% whole-repo baseline with zero new survivors). With `--since`, the
  score-drop half of the baseline gate is skipped; new-survivor detection by
  stable id (and the reported before/after scores) are unchanged. The JSON
  report records the scope in a new additive `summary.scoped` key
  (`schema_version` 1.3), and the `baseline` block records `score_comparable`
  so a consumer knows when not to render the two scores as a comparison
  (`fixed_survivors` is likewise empty under a scoped side: an out-of-scope
  survivor was never re-tested, so absence does not mean fixed). The reverse
  direction is a hard guard: a scoped report is refused as a baseline (exit 2
  with a regenerate hint), because survivors outside its diff would all read
  as new regressions. A new `--no-since` flag disables diff scoping explicitly: a
  typed no beats a `.mutineer.yml` `since:` key, and the action's
  `since: none` passes it through (#86).

## [0.11.4] - 2026-07-29

### Fixed
- **`--threshold` now gates on the run being complete, not just its score** — a
  score is `killed / (killed + survived)`, so mutants that error, time out or come
  back uncapturable are excluded from the denominator: a broken harness *raised*
  the score instead of lowering it. Ninety errored mutants and ten that ran (nine
  killed) reported 90% and exited 0, so CI could not tell a complete run from a
  mostly-broken one. Past 10% of attempted mutants producing no verdict, a positive
  `--threshold` now exits 1 whatever the score, and the report says which states
  broke, on every `--format`. A single bad mutant never trips it, however small the
  run, so a `--since` PR with a handful of mutants keeps its flake tolerance (#78).

### Added
- **`no_verdict[]` in the JSON report** (`schema_version` 1.2) — every attempted
  mutant that produced no verdict, with its `status` and, where there is one, the
  `details` explaining the cause. `Result#details` was built and rendered in no
  format at all, so a daemon crash reached the user as nothing but a larger errored
  count. `summary` gains `attempted` and `no_verdict`, the two figures the
  completeness gate is computed from (#78).

## [0.11.3] - 2026-07-29

### Fixed
- **Nothing to mutate now costs nothing** — `--since` matching no changed line (a
  docs-only PR, which README documents `--since origin/<base>` for) still did the
  expensive part before discovering there was no work: `--daemon` booted the app
  once for the coverage map and again for every `--jobs` worker, and
  `--test-command` ran the whole suite for a smoke check that calibrates a timeout
  no mutant would use. Both backends now return as soon as the job list is empty.
  The in-process path is unchanged: it boots before collecting jobs, so it cannot
  know the list is empty yet. One consequence worth stating: a zero-job `--daemon`
  run no longer boots the app, so an app that fails to boot now exits 0 (nothing
  to do) instead of exit 1 (#76).
- **A dead daemon ends the run instead of scoring the rest against it** — a
  daemon that dies while running one mutant was already handled: `DaemonClient`
  respawns and answers `error` for that mutant. But a daemon that could not come
  back was not. `restart!` closes the pipes before respawning, so if the respawn
  failed at the OS level (`EMFILE` or `ENOMEM` under `--jobs N`, `ENOENT` when
  `bundle` does not resolve) the client was left permanently dead while raising
  errors that read as ordinary per-mutant failures. Every remaining mutant scored
  `error` against nothing, and Mutineer printed a mutation score built on the
  fraction of mutants that ran before the daemon died. `DaemonClient` now raises
  `DaemonBootError` whenever it is gone for good — a refused spawn, a failed boot
  handshake on respawn, closed pipes, or `MAX_RESTARTS` crashes — and the CLI
  reports it as a message and exit 1 rather than a backtrace. Under `--jobs N`
  the remaining queue is dropped so sibling workers stop too. Errored mutants
  still cannot fail the `--threshold` gate once any mutant is scored (#78).

### Changed
- **Daemon orchestration split out of `Runner`** — the persistent-daemon backend
  (job fan-out, worker DBs, coverage-map build, boot config, verdict mapping) now
  lives in `Mutineer::DaemonBackend`. `Runner` keeps job collection, coverage
  selection and the single in-process mutant run, and drops from 662 to 439 lines.
  The external backend's orchestration stays on `Runner` for now, so the two
  backends are not yet symmetrical. No CLI or behaviour change (#58).
  Internal-only removals: `Runner.execute_daemon`, `Runner.daemon_coverage_map`
  and `Runner::DAEMON_TIMEOUT` no longer exist. They were never documented —
  the supported programmatic contract is the JSON report, the stable mutant ids
  and the exit codes — so only code calling `Runner` internals directly is
  affected.
- **Comment diet on orchestration files** — present-tense YARD contracts; drop
  ticket/phase/KTD history tags from runner, CLI, daemon pair, coverage map,
  reporter, result, and related modules. Safety and score invariants kept (#57).

## [0.11.2] - 2026-07-24

### Fixed
- **`--test-command` under version managers** — scrub Mutineer's rbenv/asdf
  version bins and bundler/gem env from the child so the suite can resolve the
  app's Ruby via shims / `.ruby-version`. Smoke check prints a targeted hint on
  `Bundler::RubyVersionMismatch` instead of only blaming DB/migrations. Docs
  cover a wrapper recipe for stubborn setups (#32).

## [0.11.1] - 2026-07-23

### Fixed
- **`--daemon` score disclosure** — stop claiming “no coverage narrowing / lower
  bound” on every run (narrowing already ships). Warn only when the coverage map
  is unavailable and the run falls back to the full `--test` set (#48).
- **`--threshold` CI fidelity** — exit 1 when a positive threshold is set but the
  run produced only errors/timeouts/uncapturable (nil score with a broken harness)
  instead of silently green; pure no_coverage / all-ignored still skips the gate
  (#49). Non-numeric `--threshold` / YAML `threshold` is a usage error (exit 2),
  not a silent gate-off (#51).
- **`--daemon` contracts** — reject `--framework rspec` (exit 2); force
  `--strategy reload` with a clear warning when redefine was requested (daemon
  whole-file only) (#50). **In-process `--rails` always serial** unless
  `--daemon` (only daemon has per-worker DB isolation) (#55).
- **Isolation timeout** — kill the child process group and honor a clean exit
  that races the deadline (not always timeout) (#52). **External backend** —
  signal death is `error`, not `killed` (#53).
- **`--fail-fast` is serial** on the in-process path (matches daemon) so the
  survivor set is deterministic under any `--jobs` (#54).
- **Dry-run uses `collect_jobs`** so candidates match a real run (#59).
- **Daemon schema load once per worker** (not every mutant fork) (#56).
- **Nested `statement_removal`** visits inner statement lists (#62).
- Dead seams: remove unused `RailsWorkerDb.provision`, simplify parallel daemon
  fail-fast branch, drop unused `validate_daemon!` arg (#60).
- Archive historical implementation spec under `docs/archive/` (#61).

## [0.11.0] - 2026-07-02

### Added
- **`--daemon` backend — fast, parallel-safe Rails mutation testing** (#26/#27
  Phase 2). Boots the app **once** in a persistent daemon and forks per mutant
  (restoring shared-boot speed), and gives **each parallel worker its own
  database** so `--jobs N` is safe under Rails for the first time — parallel
  verdicts are proven identical to serial (no fixture cross-talk). Coverage
  narrowing is restored on this path (each mutant runs only its covering tests;
  a mutant on an uncovered line is `no_coverage`), so the daemon score is
  comparable to the in-process `--rails` score. Opt in with `--rails --daemon`
  (also `daemon: true` in `.mutineer.yml`); `--daemon` can't be combined with
  `--test-command`. **SQLite** today (hermetic, CI-proven); **Postgres**
  per-worker provisioning is in progress (#34/#35). The gem core stays Prism +
  stdlib, zero runtime dependencies — worker-DB routing uses the app's own
  ActiveRecord.

## [0.10.0] - 2026-07-02

### Added
- **`--test-command` external backend** (#27) — mutation-test apps pinned to Ruby
  < 3.4. Mutineer stays on ≥ 3.4 but runs your suite as a subprocess in the app's
  own runtime via `--test-command "bundle exec rails test %{files}"` (`%{files}`
  expands to the `--test` paths; env is inherited). The mutant is applied on disk
  with crash-safe backup/restore (self-heals a hard-killed run on next startup); a
  smoke check aborts before scoring if the unmutated suite isn't green. This path
  is reload-only, serial (`--jobs` forced to 1), and does no coverage narrowing —
  so its score is an upper bound, not comparable to an in-process `--rails` score
  (Mutineer prints this caveat). Also settable as `test_command:` in `.mutineer.yml`.
  Safe parallelism for this path is tracked in #26.

## [0.9.1] - 2026-07-01

### Fixed
- **Per-method uncapturable granularity** (#25) — the `:uncapturable` taint was
  whole-file, so a method reachable only by a *failed* capture in an otherwise-
  covered file was mislabeled `no_coverage`. It's now attributed per method (by
  the method's body coverage), so only the affected method is tainted. Fully-
  failed files are unchanged.

## [0.9.0] - 2026-06-30

### Added
- **`--fail-fast`** (#21) — stop at the first surviving mutant; in-flight workers
  drain, the rest are skipped. Fast red signal for PR gates.
- **`--format html`** (#23) — a single self-contained HTML report (inline CSS, no
  external assets) with the score, per-source table, and a card per survivor
  (subject, file:line, operator, stable id, diff).
- **String, regex, and collection-method operators** (#24, Tier-2, opt-in via
  `--operators`): `string_literal`, `regex`, `collection_method`
  (`map`↔`each`, `all?`↔`any?`, `first`↔`last`, `min`↔`max`, `select`↔`reject`).

### Changed
- **`--dry-run` now honors suppression** (#22) — inline `# mutineer:disable-line`
  and `.mutineer.yml` `ignore:` entries are omitted from the preview and counted
  as "ignored (suppressed)", matching a real run.

## [0.8.0] - 2026-06-30

### Fixed
- **Singleton methods are now mutated** (#20) — `class << self` and
  `module_function` methods were discovered but applied to the instance scope, so
  the mutant never ran on the singleton the caller dispatches to; every such
  mutant falsely survived and the file read a false 0%. `module_function` methods
  are now discovered as singletons, and the redefine strategy re-opens
  `class << self` so the mutation lands on the called method. (Scores for
  singleton-heavy files will rise to their true values.)
- **Write-heavy Rails tests are capturable again** (#19) — capture/worker pipes
  are `binmode`: a binary Marshal payload over a text-mode pipe could raise an
  encoding error the child then swallowed → empty pipe → false `:uncapturable`.
  That was the root cause of the residual write-heavy failures too. A child that
  dies without writing now also reports how it died (exit status / signal), and
  `--verbose` always surfaces a real reason. Verified on a real Rails app: all 6
  previously-uncapturable interactors (incl. caxlsx + Google-client) now capture
  with real scores, 0 uncapturable.

## [0.7.1] - 2026-06-30

### Added
- **GitHub Action** (`action.yml`, composite) wrapping the CLI for CI — gate a PR
  on new survivors / score drop with `sources`, `since`, `baseline`, `threshold`,
  etc. Inputs are passed via `env` (no `${{ }}` interpolation into the run script)
  for command-injection safety.
- Docs site (GitHub Pages) with Open Graph / Twitter Card share image; YARD doc
  comments across the library.

## [0.7.0] - 2026-06-30

Rails hardening + CI batch (issues #8–#13), all verified Rails-free.

### Added
- **Equivalent-mutant suppression** (#10) — inline `# mutineer:disable-line [ops]`
  and a `.mutineer.yml` `ignore:` list keyed on a stable, offset-free mutant id;
  suppressed mutants are excluded from the score (100% reachable). The stable id
  (and readable token) is emitted per survivor in JSON.
- **Source→test auto-pairing + multi-source runs** (#11) — pass a directory or
  several sources with `--test` omitted; tests are inferred by convention
  (`app/`,`lib/` → `test/…_test.rb` / `spec/…_spec.rb`) and run under one boot,
  with per-source results (human + JSON `per_source`).
- **`--baseline <file.json>` CI gating** (#13) — diff against a prior run by stable
  id; exit 1 on new survivors or a score drop (with `--baseline-epsilon`), naming
  what regressed. Combines with `--threshold` via max exit code.
- **`--verbose`/`--debug`** (#8) — surface the real error when a fork capture fails.
- **`:uncapturable` status** (#9) — distinct from `no_coverage`; reported separately
  ("tests failed to run" vs "genuinely uncovered"). Both excluded from the score.

### Fixed
- **Fork capture no longer drops fixture transactions** (#8) — `reconnect` skips
  `clear_all_connections!` when a fixture transaction is open, and stops swallowing
  the child error; write-heavy Rails tests are mutation-testable again.

### Changed
- JSON `schema_version` → `1.1` (additive: survivor `id`/`token`, `ignored`,
  `uncapturable`, `per_source`).

## [0.6.2] - 2026-06-29

### Fixed
- **`--rails` defaults `RAILS_ENV` to `test`** (#7) — an unset `RAILS_ENV` booted
  development, where the suite isn't loaded, so every mutant was falsely reported
  `no_coverage` (score N/A, exit 0). An explicit `RAILS_ENV` is respected.
- **`--rails` defaults to `--jobs 1`** (#12) — parallel mutant forks share one
  database and deadlock on transactional fixtures; explicit `--jobs N` opts back
  into parallelism.

### Added
- **Tier-2 operator discoverability** (#14) — the human-format run summary now
  lists the available opt-in tier-2 operators and how to enable them.

## [0.6.1] - 2026-06-29

### Changed
- **Removed `eval` entirely** — the redefine strategy now `load`s the wrapped
  method snippet from a tempfile instead of evaluating a string. Behavior is
  identical (top-level load rebuilds the same `Module.nesting`), but the gem no
  longer uses dynamic string execution, clearing supply-chain scanner flags.
  Zero runtime dependencies unchanged.

## [0.6.0] - 2026-06-28

### Added
- **RSpec support** (#6) — `--framework rspec` (or auto-detected when most
  `--test` files end in `_spec.rb`) runs RSpec suites instead of Minitest, via a
  pluggable test-runner abstraction. Both frameworks are loaded lazily, so
  Mutineer keeps zero runtime gem dependencies and works in an rspec-only
  project; coverage selection works for both. `.mutineer.yml` accepts `framework:`.

### Fixed
- **Redefine strategy keeps compact `class A::B` as a single nesting wrapper**
  (#5) — avoids a constant-resolution disagreement with the reload strategy.

## [0.5.0] - 2026-06-28

### Fixed
- **`class << self` methods are now discovered and mutated** (#3) — previously
  they were treated as instance methods, so the redefine strategy mis-targeted
  them. `class << other_obj` blocks are skipped (not representable).
- **Worker pool no longer deadlocks on large results** (#4) — pipes are drained
  with `IO.select` and children reaped on EOF, so a result bigger than the OS
  pipe buffer (~64KB) can't wedge the run.

## [0.4.0] - 2026-06-28

### Added
- **`--since <git-ref>`** (#2) — mutate only the lines changed since a git ref
  (e.g. `--since origin/main`), so CI on a pull request mutation-tests just the
  new/changed code. Composes with coverage selection; `--dry-run --since`
  narrows the preview too. Unknown ref / not-a-git-repo exits 2.

## [0.3.0] - 2026-06-28

### Added
- **Coverage-guided test selection in boot mode** (#1) — `--rails`/`--boot` now
  captures coverage by forking the booted app and runs only the test files that
  cover each mutant's line (uncovered lines report `no_coverage`), instead of
  running every `--test` file for every mutant. Cached like standalone mode.

## [0.2.0] - 2026-06-28

### Added
- **Boot mode for Rails (and any app needing its environment booted)** —
  `--rails` boots `config/environment` once in the parent and forks per mutant
  (children inherit the booted app), defaults the strategy to `redefine`, and
  reconnects ActiveRecord in each fork for DB fork-safety. `--boot FILE` boots a
  custom entry point. Boot mode requires `--test` files and runs them for every
  mutant (coverage-guided selection in boot mode is future work). `.mutineer.yml`
  accepts `boot:` and `rails:`.
- GitHub Actions CI (test suite + gem build on Ruby 3.4, ubuntu + macos).

### Changed
- `--strategy` values are now `reload` / `redefine` (canonical); `7a` / `7b`
  remain accepted as deprecated aliases.

## [0.1.0] - 2026-06-28

### Added
- Initial release of Mutineer — a clean-room, Prism-based mutation-testing tool
  for Ruby with zero runtime dependencies (Ruby ≥ 3.4).
- Mutation operators: arithmetic, comparison, boolean-connector, boolean-literal,
  statement-removal (Tier 1, default); return-nil, literal-mutation,
  condition-negation (Tier 2, opt-in via `--operators`).
- Coverage-guided test selection with a digest-keyed, auto-invalidating cache.
- Fork-isolated, parallel execution (`--jobs`) with per-mutant timeouts.
- Two application strategies: `reload` (whole-file, default) and `redefine`
  (surgical), verified to agree on namespaced multi-statement methods. (`7a`/`7b`
  accepted as deprecated aliases.)
- `run`, `--dry-run`, `--threshold`, `--only`, `--operators`, `--strategy`,
  `--format human|json`, `--output`, `--list-operators`.
- `.mutineer.yml` configuration (CLI > config > default precedence).
- Byte-correct source handling for multibyte (UTF-8) sources.

[1.15.0]: https://github.com/davidteren/mutineer/releases/tag/v1.15.0
[1.14.0]: https://github.com/davidteren/mutineer/releases/tag/v1.14.0
[1.13.0]: https://github.com/davidteren/mutineer/releases/tag/v1.13.0
[1.12.0]: https://github.com/davidteren/mutineer/releases/tag/v1.12.0
[1.11.0]: https://github.com/davidteren/mutineer/releases/tag/v1.11.0
[1.10.0]: https://github.com/davidteren/mutineer/releases/tag/v1.10.0
[1.9.0]: https://github.com/davidteren/mutineer/releases/tag/v1.9.0
[1.8.2]: https://github.com/davidteren/mutineer/releases/tag/v1.8.2
[1.8.1]: https://github.com/davidteren/mutineer/releases/tag/v1.8.1
[1.8.0]: https://github.com/davidteren/mutineer/releases/tag/v1.8.0
[1.7.0]: https://github.com/davidteren/mutineer/releases/tag/v1.7.0
[1.6.0]: https://github.com/davidteren/mutineer/releases/tag/v1.6.0
[1.5.0]: https://github.com/davidteren/mutineer/releases/tag/v1.5.0
[1.4.0]: https://github.com/davidteren/mutineer/releases/tag/v1.4.0
[1.3.0]: https://github.com/davidteren/mutineer/releases/tag/v1.3.0
[1.2.0]: https://github.com/davidteren/mutineer/releases/tag/v1.2.0
[1.1.0]: https://github.com/davidteren/mutineer/releases/tag/v1.1.0
[1.0.2]: https://github.com/davidteren/mutineer/releases/tag/v1.0.2
[1.0.1]: https://github.com/davidteren/mutineer/releases/tag/v1.0.1
[1.0.0]: https://github.com/davidteren/mutineer/releases/tag/v1.0.0
[0.11.4]: https://github.com/davidteren/mutineer/releases/tag/v0.11.4
[0.11.3]: https://github.com/davidteren/mutineer/releases/tag/v0.11.3
[0.11.2]: https://github.com/davidteren/mutineer/releases/tag/v0.11.2
[0.11.1]: https://github.com/davidteren/mutineer/releases/tag/v0.11.1
[0.11.0]: https://github.com/davidteren/mutineer/releases/tag/v0.11.0
[0.10.0]: https://github.com/davidteren/mutineer/releases/tag/v0.10.0
[0.9.1]: https://github.com/davidteren/mutineer/releases/tag/v0.9.1
[0.9.0]: https://github.com/davidteren/mutineer/releases/tag/v0.9.0
[0.8.0]: https://github.com/davidteren/mutineer/releases/tag/v0.8.0
[0.7.1]: https://github.com/davidteren/mutineer/releases/tag/v0.7.1
[0.7.0]: https://github.com/davidteren/mutineer/releases/tag/v0.7.0
[0.6.2]: https://github.com/davidteren/mutineer/releases/tag/v0.6.2
[0.6.1]: https://github.com/davidteren/mutineer/releases/tag/v0.6.1
[0.6.0]: https://github.com/davidteren/mutineer/releases/tag/v0.6.0
[0.5.0]: https://github.com/davidteren/mutineer/releases/tag/v0.5.0
[0.4.0]: https://github.com/davidteren/mutineer/releases/tag/v0.4.0
[0.3.0]: https://github.com/davidteren/mutineer/releases/tag/v0.3.0
[0.2.0]: https://github.com/davidteren/mutineer/releases/tag/v0.2.0
[0.1.0]: https://github.com/davidteren/mutineer/releases/tag/v0.1.0
