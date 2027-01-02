# CLI reference

Flags and defaults for `mutineer run`. Flags override `.mutineer.yml`; configuration overrides defaults.
`--[no-]` flags accept `--no-` to override configuration.
Source of truth: `lib/mutineer/cli.rb` parses options; `lib/mutineer/config.rb` sets defaults.

| Flag | What it does | Default |
|------|--------------|---------|
| `--test PATH` | Test file, directory or quoted glob; repeat for more | Paired with each source by convention, plus any matching `tests:` map entries. A source at `app/<dir>/concerns/<rest>.rb` with no pairable test there also pairs with an unclaimed split test at its namespace path. A source at `packs/<pack path>/app/` or `packs/<pack path>/lib/` with no test by those rules pairs by the same rules inside its pack, such as `packs/catalog/test/models/item_test.rb` for `packs/catalog/app/models/item.rb`. In a real run, unmatched sources are skipped and counted in the report; a dry run keeps them in its listing and counts them as unpaired; `--test` replaces pairing and the map; `--dry-run` with `--rails` or `--boot` needs no `--test` |
| `--framework minitest\|rspec` | Test framework | `rspec` if most tests end in `_spec.rb`; otherwise `minitest` |
| `--operators LIST` | Comma-separated operator names | Tier-1 (default) set; see `mutineer --list-operators`. The Tier-3 names `macro_removal` and `macro_option_removal` run with `--test-command`, or with `--daemon --strategy full_reload` on Minitest |
| `--only NAME` | Mutate one subject, such as `Calculator#add` | All subjects |
| `--since REF` / `--no-since` | Mutate lines changed since git `REF`. With a reused coverage map, and in the together check of a fresh capture, the clean check runs only the tests of the sources that hold a mutant, when a test covers them, and not with `--only` ([clean check](#clean-check-since)) | Off |
| `--[no-]since-paired-tests` | With `--since`, an in-process or `--daemon` run uses only the tests paired with the sources that have a mutant on a changed line. Every source still loads. `--test`, `--test-command`, `--baseline`, `--coverage-from` on an in-process `--rails` or `--boot` run, and `--dry-run` keep the full test list. See [Tests of the changed sources](#tests-of-the-changed-sources) | On for a `--since` run with no `--threshold` above 0 and no `--baseline` |
| `--threshold FLOAT` | Exit 1 below this score (0 to 100); exit 3 for an incomplete run. See the README [options table](https://github.com/davidteren/mutineer#options) | `0` (off) |
| `--baseline FILE` | Exit 1 for new survivors or score drops on full runs, against a prior `--format json` report from a full run; exit 3 for an incomplete run. Not with `--fail-fast` (exit 2). Under `--only` the score check is skipped. A run with other operators, or one that does not select a source file of the baseline run that still exists, skips the score check. A report from a `--since`, `--fail-fast` or `--only` run exits 2. A merged kill matrix from `matrix merge` exits 2. | None |
| `--baseline-epsilon FLOAT` | Allowed baseline score drop (CLI only) | `0` |
| `--jobs N` | Parallel workers | One per CPU; `1` under `--test-command`, `--fail-fast`, or an in-process `--rails` run. Under `--fail-fast`, a written `--jobs` (or `jobs:`) above 1 has no effect, and Mutineer prints one line that says so (not under `--dry-run`). Each worker has its number in `MUTINEER_WORKER` ([Rails setup](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#rails-parallel-tests-spring-bootsnap-and-redis)) |
| `--rails` | Boot `config/environment` once; reconnect Active Record per fork. Minitest uses the daemon; `--no-daemon`, RSpec without a written `--daemon`, `--matrix` and `--coverage-from` stay in-process with one worker | Off |
| `--boot FILE` | Require this file once before the sources, then fork. An app entry point, or a gem's `lib/<name>.rb` | None |
| `--[no-]daemon` | Boot once; separate worker test databases. Requires `--rails` or `--boot`. When Mutineer refuses to copy the test database (SQLite in memory, a role without CREATEDB, an unsupported adapter or MySQL version), a default daemon falls back to one daemon worker on the test database, with one warning; a written `--daemon` exits 3. A held run lock and any other setup failure exit 3 (the default daemon's message names `--no-daemon`, except for a held lock) | On for Minitest `--rails`, else off |
| `--strategy reload\|redefine\|full_reload` | Reload the file, redefine the method, or reload the Rails app for each mutant. `full_reload` needs `--daemon`, Minitest, a Rails app, and MRI Ruby 3.2 or later in the app. A written `redefine` with no written daemon keeps a `--rails` run in-process; a written `--daemon` forces `reload` | `reload`; `redefine` on an in-process `--rails` run |
| `--test-command CMD` | Run tests in another Ruby subprocess; include `%{files}` as a word of its own (`--files=%{files}` exits 2). Forces one worker and sets `PARALLEL_WORKERS=1`; a wrapper can reset it. Run the tests in a fixed order: for Minitest, put `SEED=1` before the `mutineer` command (not inside `CMD`); for RSpec, add `--order defined` to `CMD` and keep `--order rand` out of `SPEC_OPTS` | None |
| `--timeout SECONDS` | Per-mutant limit. The daemon uses at least 60 seconds. `--test-command` ignores it | `10` in process, `60` on the daemon |
| `--capture-timeout SECONDS` | In-process and `--daemon` coverage capture and clean-run limit; `--test-command` ignores it. The combined clean check gets the larger of this and 1.5 times the summed capture time of its files, rounded up | `120` |
| `--cache-dir DIR` | Coverage cache directory | `.mutineer` |
| `--load-path DIR`, `-I DIR` | Put `DIR` on `$LOAD_PATH` before the boot file, the sources and the tests; repeat for more. Replaces `load_path:` in `.mutineer.yml` (unlike `ruby -I`, which adds). See the `load_path` key | None |
| `--coverage-from FILE` | Reuse previous `coverage.json` (CLI only) | None |
| `--capture-only` | Build the coverage map for every source, run the clean check, and save `<cache-dir>/coverage.json`. No mutant runs and no report is written. The result line `[mutineer] coverage map saved to <cache-dir>/coverage.json. No mutant ran.` is on stderr. Mutineer writes nothing to stdout, but project code that prints while it loads (a boot or source file) still can. Exit 0 when the map is saved, 3 when the clean check fails, the map cannot be built or saved, or the capture of a test file fails: a load error, a timeout or a crash (the error names the files, and the run deletes the incomplete map it saved), 2 for a usage error. It cannot be combined with `--dry-run`, `--test-command` (or `test_command:`), or a `--coverage-from` that an in-process `--rails` or `--boot` run would reuse (exit 2). Where the run would not reuse it (`--daemon`, or no boot file), `--coverage-from` prints its usual "no effect" line. A typed `--since`, `--since-paired-tests`, `--baseline`, `--baseline-epsilon`, `--threshold`, `--only`, `--fail-fast`, `--matrix`, `--output`, `--timeout`, `--operators`, `--allow-empty` or `--jobs` has no effect: the run prints one line for each and ignores it (the same keys in `.mutineer.yml` print nothing; `--output` and `--baseline-epsilon` have no `.mutineer.yml` key). One exception: on a `--rails` run, `--matrix` keeps the capture in-process, as it does for the full run, and prints no line. In the GitHub Action, use `format: human` with it (see [Reuse main's coverage map on pull requests](https://github.com/davidteren/mutineer/blob/main/docs/ci.md#reuse-mains-coverage-map-on-pull-requests)). CLI only, 1.13.0 ([#739](https://github.com/davidteren/mutineer/issues/739)) | Off |
| `--format human\|json\|html` | Report format (CLI only). With `--baseline`, the HTML report shows the baseline comparison | `human` |
| `--output FILE` | Report file | stdout |
| `--dry-run` | List mutants without testing. With `--format json`, print them with their ids | Off |
| `--[no-]fail-fast` | Stop at first survivor. Not with `--baseline` (exit 2) | Off |
| `--[no-]matrix` | Run all covering tests; report blind and redundant tests. In-process only | Off |
| `--[no-]allow-empty` | A run without mutants is expected: do not fail it (exit 3). The no-mutants warning is skipped. On a real run (not `--dry-run`), the line about mutants in sources with no paired test, and the `--since` line "nothing to test in the changes since REF", still print | Off |
| `--verbose` (alias `--debug`) | Full error details. The human report also lists each errored mutant and its cause | Off |
| `--list-operators`, `--version`, `--help` | Print and exit | |

`--test` takes a file, a directory, or a quoted glob.
Repeat the flag to add another value.
A directory selects `*_test.rb`, `*_spec.rb`, and `test_*.rb` files.
It skips `test_helper.rb`.
It includes system tests and `test_` support files, such as `test/support/test_helpers.rb`.
Quote a glob, or the shell expands it first.
This selects the `*_test.rb` files under `test/models` and `test/controllers`: `--test 'test/{models,controllers}/**/*_test.rb'`.
With `--test-command`, a directory is passed as typed.
That run prints no count for the directory.
A glob still expands.
A blank value exits 2.
A directory or glob with no test file exits 2.
Each expanded directory or glob prints its file count on stderr.

## Test order

Coverage capture, the clean check and each mutant run share one seed (#282).
A green clean check uses that seed.
When a mutant runs several files, its file order can still differ from the combined clean check.

Minitest uses seed `1`, or `SEED` when you set it.
A test helper can change `SEED` after it loads.
Those runs read it then.
To reproduce a failure, run the listed files with the same seed, for example `SEED=1 bundle exec ruby -Itest test/models/order_test.rb`.

A random RSpec order uses seed `1`.
A defined order is left as it is.
Set another seed with `--seed N` or `--order rand:N` on the command line, in `SPEC_OPTS`, or in `.rspec`, or with `config.seed = N` in a spec helper, a `--require` file, or the boot file.
RSpec reads `SPEC_OPTS` after the command line, so a seed there replaces `--seed` on the `rspec` command.
A spec helper that only reads `config.seed`, as the generated `Kernel.srand config.seed` does, does not set one.

Files run in the order that run was given.
For Minitest, class order inside one file depends only on the seed, not on the other files in the run.
RSpec's random order does the same: each example is ordered by a hash of the seed and its id.
A custom RSpec order that looks at the whole list can still change when another file is added.
A mutant run's files are the covering tests, paired files first, then the cheapest.
The combined clean check runs the covering tests in the order you passed them.
When one mutant runs several files, those two orders can differ.

`--test-command` is the exception.
Mutineer does not set its seed.
See that flag.

Other commands:

- `mutineer init [--rails] [--force]`
- `mutineer triage REPORT.json --reason TEXT (--id ID ... | --all)`. Prints one `ignore:` entry per survivor, and one per id in that survivor's `copies`. An id from `copies` selects that whole group. It writes nothing. A report whose `summary.id_format` is not `3` exits 2: write a new one with this version.
- `mutineer matrix merge REPORT.json...`: merge the `--format json` reports of `--matrix` runs over different sources into one kill matrix, with the kill counts, blind tests and redundant tests that one `--matrix` run over all those mutants would report. It prints JSON on stdout and writes no file. The reports must come from runs of the same code and tests; Mutineer cannot check that yet ([#732](https://github.com/davidteren/mutineer/issues/732)). A report whose matrix has no rows adds nothing. It exits 2 for no report, a report that is missing, unreadable or not JSON, a mutant in two reports or twice in one, a report without a `matrix` block, a merged report, a `schema_version` that is not `2.x` (such as a report from Mutineer 1.x), a `summary.id_format` other than `3`, and a malformed matrix. See [Merged kill matrix](https://davidteren.github.io/mutineer/json-schema.html#merged-matrix).
- `mutineer migrate <source...> [--dry-run] [--operators LIST]`: rewrite `ignore:` ids from Mutineer 1.3.0 through 1.x (format 2). For an id written before 1.3.0, run `mutineer migrate` on the last 1.x release first. `--dry-run` lists each change and every entry that matches no mutant, writes nothing, and exits 1 when any entry matches nothing. It exits 3 when a source cannot be read. `run` warns about those entries for its own sources and operators, lists them in `summary.unmatched_ignores`, and still exits 0. `--only` skips that warning. It still warns about a format-2 id that hits a mutant of the run, and lists only those ids, so an empty list does not mean every entry matched. See [Mutant ids](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids).
- `mutineer config cache_dir|baseline [run options]`: print the value `run` would use with these options and `.mutineer.yml`. An unset baseline prints nothing. It writes nothing. The GitHub Action uses it.

Exit codes: [README](https://github.com/davidteren/mutineer#exit-codes).

## Configuration

Mutineer searches upwards for the nearest `.mutineer.yml`.
Pass sources as positional arguments and tests with `--test`.

A source of `run` or `migrate` is a file, a directory or a glob pattern. Quote a pattern in a shell, so that Mutineer expands it and not the shell:

```sh
mutineer run 'lib/**/*.rb'
```

- `**` matches every directory level. A relative pattern is read from the directory you run `mutineer` in.
- `**` does not enter a symlinked directory. Pass that directory as its own source.
- A path that exists is never a pattern, also when its name holds `[` or `{`.
- A pattern keeps only files that end in `.rb`. A matched directory gives the `.rb` files below it. A `--test` glob differs: it keeps files only, and it skips a matched directory ([#648](https://github.com/davidteren/mutineer/issues/648)).
- In `run`, a pattern follows the folder source rules for test files. It leaves out a file of the `--test` list, and a file in a test folder that those rules name. Any other test file stays a source. A file that you type is kept. See [CI](ci.md) for the full rule.
- Stderr prints one line for each pattern, such as `[mutineer] source pattern lib/**/*.rb: 12 .rb files`. The count is before test files are left out and before `--since`.
- A pattern that matches no `.rb` file exits 2, also beside a valid source and under `--dry-run`.
- With `--test`, a pattern that names test files, such as `'test/**/*_test.rb'`, exits 2. Put `--test` before it.

| Key | Value and purpose |
|-----|-------------------|
| `operators` | Operator name or list; defaults to Tier-1 |
| `threshold` | 0 to 100; 0 disables the score gate |
| `jobs` | Positive integer; defaults to CPU count. `test_command`, `fail_fast`, or an in-process `--rails` run forces 1 |
| `only` | Fully-qualified subject, such as `Calculator#add` |
| `require` | Extra file path or list. These files load after the boot file, or after the sources when no boot file is set, so a source cannot use them while it loads. `--test-command` does not load them |
| `boot` | File to require once before the sources. An app entry point, or a gem's entry file (`lib/<name>.rb`) |
| `rails` | Boolean; enables Rails boot defaults |
| `since` | Nonblank git ref; `false` disables diff scoping |
| `since_paired_tests` | Boolean. Not set: on for a `--since` run with no `--threshold` above 0 and no `--baseline`. `true` also narrows a `--threshold` run; `false` runs every test. Under `--since`, an in-process or `--daemon` run uses only the tests paired with the sources that have a mutant on a changed line. It narrows the tests, not the sources. `--test`, `--test-command`, `--baseline`, `--coverage-from` on an in-process `--rails` or `--boot` run, and `--dry-run` keep the full test list. See [Tests of the changed sources](#tests-of-the-changed-sources) |
| `framework` | `minitest` or `rspec`; preserved during test pairing |
| `tests` | File only. List of mappings with `sources` and `tests` patterns; adds those tests to the run when a matching source is in the run. See [Extra tests for a source](#extra-tests-for-a-source) |
| `verbose` | Boolean; shows capture diagnostics, and lists each errored mutant and its cause in the human report |
| `ignore` | Mutant ID or list, or mappings with an `id` and optional `reason`, to suppress |
| `baseline` | Prior JSON report path. Not with `fail_fast: true` (exit 2). A report from a `--since`, `--fail-fast` or `--only` run exits 2. A `baseline:` key refuses each `--fail-fast` run of the project, and no flag turns the key off for one run. |
| `fail_fast` | Boolean; stops scheduling after first survivor |
| `test_command` | External Ruby test command containing `%{files}` as a word of its own; see [Apps on Ruby < 3.4](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#apps-on-ruby--34) |
| `daemon` | Boolean; persistent app daemon with separate worker databases. On by default for Minitest `--rails`; `false` keeps the run in-process |
| `timeout` | Positive integer; seconds per mutant (default 10 in process, 60 on the daemon; the daemon uses at least 60; `--test-command` ignores it) |
| `capture_timeout` | Positive integer; coverage capture and clean-run seconds (default 120); `--test-command` ignores it. The combined clean check gets the larger of this and 1.5 times its files' summed capture time, rounded up |
| `cache_dir` | Coverage cache directory (default `.mutineer`) |
| `load_path` | Directory or list of directories, relative to the project root or absolute. Mutineer puts them on `$LOAD_PATH` before it loads the boot file, the sources, the `require` files and the tests, in-process and under `--daemon` (the daemon does not pass `RUBYOPT` or `RUBYLIB` to the app), and passes them to `--test-command`. Ruby searches them in the written order, after the test-helper directories Mutineer finds itself; with no boot file, `lib` comes first. `--load-path DIR` or `-I DIR` replaces the list. With `--test-command`, Mutineer sets `RUBYLIB` for the command to these directories (1.11.0, [#535](https://github.com/davidteren/mutineer/issues/535)), in place of your own `RUBYLIB`; it does not pass your `RUBYOPT` either (#100). With `--test-command`, an entry that is not a directory, that cannot be resolved (such as `~nosuchuser/lib`), or that has the path separator (`:` on Linux and macOS) in its path exits 2 with `mutineer: --test-command cannot use these load_path entries: ...` (2.0, [#581](https://github.com/davidteren/mutineer/issues/581)). 1.11 skipped such an entry with a warning. Ruby searches them after any `-I` the command passes and after a path the app puts in front itself, and before its gems. A wrapper that unsets `RUBYLIB`, or a command that starts Ruby in a container, does not get them: pass `-I` inside the command there ([#580](https://github.com/davidteren/mutineer/issues/580)). The coverage cache key holds these directories in order and every file under them, such as Ruby, YAML or JSON, dot files too (1.11.0, [#548](https://github.com/davidteren/mutineer/issues/548); before, only `.rb` files). It leaves out the run's sources and tests (their own checks apply), a `.git` folder or file, Mutineer's own files (such as the cache file, the report and the baseline), and the files in a folder reached through a symlink, which the cache does not enter ([#602](https://github.com/davidteren/mutineer/issues/602)). So a reorder, a new file or an edit there captures every test again, also in a directory outside the project root or a file that git ignores. Mutineer reads and hashes those files on every run, also on a cache hit, so a large directory adds read time. A file that a test run or a tool writes there, such as `spec/examples.txt`, a report, `.DS_Store` or an editor swap file, makes the next run capture every test. When git ignores that file, or the directory is outside the project root, the stderr line says only that a run input such as the load paths differs (1.13.0, [#558](https://github.com/davidteren/mutineer/issues/558)); before, no line said why. Keep such output out of `load_path` directories ([#603](https://github.com/davidteren/mutineer/issues/603)). See [Coverage cache: what captures every test again](#coverage-cache-what-captures-every-test-again) |
| `matrix` | Boolean; runs every covering test per mutant; adds report kill matrix |
| `allow_empty` | Boolean; a run without mutants is expected, so it does not fail (exit 3) |
| `shared_databases` | File only. Test database names that parallel `--daemon` workers may share; needs Rails 7.1 or later (on Rails 7.0 every parallel mutant scores `error`). Listing the primary database exits 2. If the test environment registers a pool for a listed database, every parallel mutant scores `error`, except for a listed name for the primary file on a SQLite primary with Rails 7.1 or later, which follows the worker copy. A name that is not in `config/database.yml` gets a `shared_databases names no test database` warning and is ignored. A connection outside `config/database.yml` gives one worker when the app registers it at boot, or `error` for the parallel mutants whose tests open it; on a SQLite primary an inline SQLite connection to a file, or a `file:` name for a file, stops the run (a written `--daemon`; the default daemon takes the one-worker fallback) when registered at boot, or scores `error` (also with one worker) when a test opens it and it is still registered when the tests end. On a SQLite primary with Rails 7.1 or later, each worker copies every SQLite file that this key does not list. See [More than one database](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#more-than-one-database) |

With no boot file, an in-process run requires each source, then each `require` file.
A source that raises `NameError` while it loads cannot take the missing name from `require`.
With a boot file, `require` files load after that file, and the parent does not require the sources.
A test can load a source itself with `require` or `require_relative`. Reload and `--daemon` load each mutant in its own process
and record the source as loaded, so that `require` does not load the original over the mutant.
With `--strategy redefine`, the parent loads a source that the boot file left unloaded, after the boot file.
If that source raises while it loads, each of its mutants scores `error` with that exception (`--verbose` lists it):
make the boot file load what the source needs ([#753](https://github.com/davidteren/mutineer/issues/753)).
A test that loads its source with `load` still gets the original ([#752](https://github.com/davidteren/mutineer/issues/752)).
Point `boot` at an app entry point or a gem's entry file (`lib/<name>.rb`), or pass `--boot`.
Listing that file as an earlier source also loads it first.
A dry run does not load the sources, so it does not report this.
`--daemon` loads the boot file, then the `require` files, in the daemon.
`--test-command` does not load `require` files.

| Validation | Rule |
|------------|------|
| Invalid scalar values or blank `operators` list | Exit 2; message names file and key |
| Unknown keys or operator names | Exit 2 and suggest the closest valid name (Mutineer 2.0). An unknown name in a file `operators:` list that `--operators` replaces only warns |
| No known operator names remain | Exit 2 |
| `macro_removal` or `macro_option_removal` without `--test-command` and without `--daemon --strategy full_reload` | Exit 2, also on `--dry-run`; the message names where the operators came from ([#397](https://github.com/davidteren/mutineer/issues/397)). `--strategy full_reload` with `--no-daemon`, or on a run that has no daemon by default (such as `--boot`), exits 2 first with the message that `full_reload` needs `--daemon`. With RSpec it exits 2 with the message that `full_reload` supports only Minitest. A Minitest `--rails` run turns the daemon on by default, so `--strategy full_reload` alone does not hit that message. The macro check passes on `full_reload` alone, so a run that already fails the daemon check does not print the macro message |
| `--operators` | Replaces blank or unknown configuration lists |
| `require`, `ignore` | Empty lists allowed |
| `load_path` | Each entry must be a directory, or the run exits 2 with `mutineer: not a directory: <path> (<origin>)`, every bad path on one line. A blank entry, or a value that is not a string or a list of strings, exits 2. `load_path: []` is allowed. With `--test-command`, an entry that is not a directory, that cannot be resolved (such as `~nosuchuser/lib`), or that has the path separator (`:` on Linux and macOS) in its path exits 2 with `mutineer: --test-command cannot use these load_path entries: ...` (2.0, [#581](https://github.com/davidteren/mutineer/issues/581)). 1.11 skipped such an entry with a warning. A blank entry or a wrong shape still exits 2 there |
| Booleans | `true` or `false`, including quoted forms; not `"yes"` |
| `jobs` | Positive; strings contain digits only |
| `threshold`, CLI-only `--baseline-epsilon` | Strings use plain decimals: `90`, `0.5`; not `+2`, `1e2`, `1_0` |
| String options, including `only`, `baseline` | Cannot be null or boolean |
| `since` | Cannot be blank; use `since: false` to disable scoping |
| Malformed `tests:` map | Exit 2; message names file, entry number, and fault |
| `tests:` pattern that matches no file | Exit 2 on `mutineer run` and under `--dry-run`; not checked when `--test` is given |

CLI-only: `format`, `strategy`, `output`, `baseline_epsilon`, `dry_run`, `coverage_from`, `capture_only`.
Use `--format json`, not `format:`. Select RSpec with `framework: rspec`.

```yaml
# .mutineer.yml
operators: [arithmetic, comparison, boolean_connector, boolean_literal, statement_removal]
threshold: 90
# A Rails app: use `rails: true` (boots config/environment and sets the Rails defaults)
# instead of `require: config/environment`.
rails: true
```

### Extra tests for a source

Use a `tests:` map when convention cannot pair a source, such as a controller concern whose tests live with the controllers that include it.
A source at `app/<dir>/concerns/<rest>.rb` with no pairable test at its `concerns/` path already pairs with an exact or split name at its namespace path.
A source at `packs/<pack path>/app/` or `packs/<pack path>/lib/` with no test by the other rules already pairs by the same rules inside its pack, such as `packs/catalog/test/models/item_test.rb` for `packs/catalog/app/models/item.rb`. Other pack roots, such as `engines/`, need the map (#554). A map entry adds its tests to the convention tests, for a pack source too.
The map is for tests that are not named that way:

```yaml
tests:
  - sources: app/controllers/concerns/**/*.rb
    tests: [test/controllers/**/*_test.rb, test/integration/**/*_test.rb]
```

An entry adds its tests to the whole run when the run holds one of its sources.
When a run with `since_paired_tests` under `--since` narrows its tests, it keeps an entry's tests only when one of its sources has a mutant on a changed line.
A `tests:` glob that matches a directory expands that directory with the same
name filter as a typed `--test` directory (`*_test.rb`, `*_spec.rb`, `test_*.rb`).
A file the glob matches stays unfiltered. `--test` globs still drop directories,
and the run warns, names up to three directories it drops and counts the rest (#648).
Coverage picks the tests for each mutant.
A mapped test can thus also kill a mutant of another source in that run.
In a standalone run (no `--boot`, no `--rails`, no `--daemon`), a mapped test also runs the mutants on the lines of its source that run only while the source loads.
Under `--strategy redefine` it runs them and cannot kill them ([#467](https://github.com/davidteren/mutineer/issues/467)).
A `--baseline` gate therefore needs the sources of the run that wrote the baseline, as [CI](ci.md#baseline) already says.
Mutineer captures coverage for each test file in the run and checks it clean, also on a cache hit (#398).
A run of one mapped source loads every test of its entries.
`--test-command` runs every test in the run for every mutant.
A mutant that many test files cover can pass the time limit for one mutant.
The in-process limit is 10 seconds by default, and an in-process worker that hangs outside the test run is stopped 60 seconds after `--timeout` (#775); the daemon limit is the written `--timeout`, and at least 60 seconds for each mutant; a written value below 60 warns. On the daemon, a macro mutant gets the larger of that limit and three times the capture time of its test files. `--test-command` ignores `--timeout` (a written value warns, [#831](https://github.com/davidteren/mutineer/issues/831)).
Quote a pattern that starts with `*`.
Quote a pattern with braces inside a `[...]` list.
`--test` replaces pairing and the map.

### Coverage cache: what captures every test again

Coverage uses a digest-keyed cache at `.mutineer/coverage.json`. A change inside a method body, with no
added or removed line and no change to a method that ran while the file loaded, recaptures the tests that
cover that source, plus any test file that was added or edited. The map matches a full capture. A class-body
edit, an added or removed source line, a load-time method, a change to which test pairs with a source, a
`--require` file, or another project file the tests load still recaptures every test (#421).

A `--capture-only` run saves the map that a full run without `--since` saves for the same sources, tests and
settings. `--jobs` does not change the saved map. When every capture works but no test covers a source line, an
in-process capture exits 0 and saves an empty map, and a `--daemon` capture exits 3 with the reason `empty map`,
except under `--strategy full_reload`, which saves the empty map and exits 0.
When a capture failed and no test recorded coverage, both exit 3 and name the files whose capture failed.

The cache key holds, among other inputs, the sources, the tests, the boot file, the `--require` files, the project's Ruby files
that the tests load, and every file under each `load_path` directory (not only Ruby files). It also holds the test seed: the
Minitest seed, or for RSpec the pinned seed, `SPEC_OPTS`, and the project's `.rspec` and `.rspec-local` files.

A run does not reuse the saved map, in full or in part, and captures every test, when one of these changed
since the run that saved it:

- a source, other than the method-body edit above (an added or edited test recaptures only that test). In a `--daemon` run where the app's bundle has no `prism` gem, any changed source captures every test until you add `gem "prism"` to the app's Gemfile (1.13.0, [#777](https://github.com/davidteren/mutineer/issues/777)). A source that changes after that can still cause one full capture, because the saved map has no record of its shape;
- the boot file, a `--require` file, or a Ruby file that the tests loaded;
- a file under a `load_path` directory, Ruby or not, except the run's sources and tests (their own checks apply), a `.git` folder or file, Mutineer's own files, and the files in a folder reached through a symlink, which the cache does not enter, or the order of those
  directories (1.11.0, [#548](https://github.com/davidteren/mutineer/issues/548));
- the test seed;
- a Mutineer upgrade that changes what a capture records. Not every upgrade does. The fix for
  [#673](https://github.com/davidteren/mutineer/issues/673) does: a map saved before it may come from the base test
  database, not a worker database. The fixes for [#742](https://github.com/davidteren/mutineer/issues/742) (`redefine`
  with a boot file) and [#743](https://github.com/davidteren/mutineer/issues/743) do too: a map saved before them can
  hold the line of a one-line `module_function` method as not covered, and (`redefine` with a boot file) can credit a
  source's file-level lines to a test instead of to the load. The run prints one line that says why it captures every
  test, and `--coverage-from` refuses a capture saved before any of these fixes;
- the strategy of an in-process `--rails` or `--boot` run: `redefine` loads the class of every source before the
  capture and `reload` does not, so their maps differ (1.11.0, [#596](https://github.com/davidteren/mutineer/issues/596));
- any other file below the project root that git lists: a tracked file that differs from the commit, or an
  untracked file that git does not ignore. Examples are a view, a fixture, a data file and a lock file
  (1.11.0, [#595](https://github.com/davidteren/mutineer/issues/595)).

Git compares each file with the commit of the run that saved the map. An edit that was already there when
the map was saved does not capture every test again when you commit it. A file that changes while a run is in
progress counts as changed for the next run.

When a file of the last item, a file that changed during the last run, or a git problem captures every test,
Mutineer prints one line on stderr that says why. With more than three paths, the line names three and counts the rest; `--verbose` then adds one
line for each path (not for a `--coverage-from` refusal). Each line starts with `[mutineer] coverage cache: ` (an accepted `--coverage-from`
capture uses `[mutineer] --coverage-from: ` for the no-git line, which says `capture it again`).
Every other cause of a full capture prints one such line too, which names the cause, such as a loaded file that is not a source,
a class-body edit or another source list (1.13.0, [#558](https://github.com/davidteren/mutineer/issues/558); the common causes are in
[Reuse main's coverage map on pull requests](ci.md#reuse-mains-coverage-map-on-pull-requests)). A missing cache file prints no line.

| Line you see | What it means | What to do |
|---|---|---|
| `<path> changed since the saved map, and Mutineer cannot tell which tests it affects; capturing every test.` | A file changed that no other cache check covers. | Nothing. If a test or a tool changes this file on every run, add it to `.gitignore`, or every run captures every test ([#603](https://github.com/davidteren/mutineer/issues/603)). |
| `<path> changed while the last run was in progress; capturing every test.` | A source, a test or a loaded Ruby file changed while the last run captured coverage, so the saved map may hold its old text ([#604](https://github.com/davidteren/mutineer/issues/604)). | Nothing. The run captures it again. |
| `<path> cannot be fingerprinted (a folder, a nested repository, a changed submodule, an unreadable file or a name that is not UTF-8): add it to .gitignore or remove it; capturing every test.` | Mutineer cannot compare this path with the saved map. | Add it to `.gitignore` or remove it. Until then every run captures every test. |
| `the commit of the saved map is not in this clone (a shallow clone, or a commit that no branch holds now; fetch the full history, in GitHub Actions with fetch-depth: 0); capturing every test.` | Git cannot compare the files with the commit of the saved map. | Fetch the full history. |
| `git could not list the changed files (run git status in the project to see why; the check needs git 2.24 or later); capturing every test.` | A git command failed, or git is older than 2.24, which this check needs. | Run `git status` in the project. |
| `the saved map records no git commit, and the project has one now; capturing every test.` | The map was saved before the first commit, or where git gave no answer. | Nothing. The next run reuses the new map. |
| `git gives no commit for this project (it has no commit yet, or git failed), so the changed files cannot be listed; capturing every test.` | The repository has no commit yet. | Make the first commit. Until then every run captures every test. |
| `git gives no answer for this project (no repository, git is not installed, or git ignores or refuses the folder), so an edit to a view, a fixture or a lock file is not seen; after such an edit, delete .mutineer/coverage.json (https://github.com/davidteren/mutineer/issues/602).` | The map is reused, but only the other checks ran. This line prints on each run that reuses a map. | After an edit to a file that is not Ruby, delete `coverage.json` in the cache directory once. A file under a `load_path` directory needs no such step, except a file in a folder reached through a symlink ([#602](https://github.com/davidteren/mutineer/issues/602)). |

A map saved by a Mutineer older than 1.11.0 holds no git record. The first run after the upgrade captures
every test once, and the line says the saved map is from an older Mutineer or is malformed. A changed Ruby file that the tests
loaded and that is not a source also captures every test, and the line names that file.

For an in-process `--rails` or `--boot` run, `--coverage-from` applies the same checks to the capture.
Instead of a capture of every test, the run exits 2
with `mutineer: --coverage-from <file> cannot be reused: <reason>; capture it again`, where the reason is
one of the texts above with `the capture` in place of `the saved map`. A capture from a Mutineer older than
1.11.0 is refused with `it records no git state: an older Mutineer made it; capture it again with this version`.
A capture whose tests, `--require` files, boot file, load paths (and the files under them), framework, test seed or
strategy differ from this run is refused with `its tests, --require files, boot file, load paths, framework, test seed
or strategy (redefine or reload) differ, or an older version made it`. A `redefine` capture does not fit a `reload`
run, or the reverse (1.11.0, [#596](https://github.com/davidteren/mutineer/issues/596)).
While the project holds a path that cannot be fingerprinted, every capture is refused: ignore or remove the
path.

These changes are not seen, and the map is reused ([#602](https://github.com/davidteren/mutineer/issues/602)):

- a file that git ignores, such as `.env`, built assets or an ignored `Gemfile.lock`, unless the `load_path` rule
  below counts it;
- a file outside the project root that is not Ruby, unless the `load_path` rule below counts it. Every file under a
  `load_path` directory is part of the key, as the list above says, except the run's sources and tests (their own checks apply), a `.git` folder or file, Mutineer's own files, and the files in a folder reached through a symlink, which the cache does not enter;
- a change that git does not report: line endings or a clean filter, a rename that changes only letter case,
  or a submodule that `git submodule deinit` empties;
- any change to a file that is not Ruby and not under a `load_path` directory, in a project where git gives no answer;
- a file edited while a run captures coverage and changed back before that run saves its map
  ([#606](https://github.com/davidteren/mutineer/issues/606));
- Mutineer's own files: `.mutineer.yml` in the project root, any file below the `.mutineer/` folder in the
  project root (the cache, the baseline), the cache file in another `--cache-dir`, the `--output` report, the
  `--baseline` file, the `--coverage-from` file, the file-swap locks and `.mutineer-backup` files beside each
  source, the mutant temp files (`mutineer_mutant…` or `mutineer_daemon…`, ending in `.rb`) beside each source,
  the callback-growth log (`mutineer-callback-growth…`, ending in `.log`) when the temporary folder is in the project,
  the placement record of a reload mutant (`mutineer-placement…`, ending in `.log`), and the reach probe
  (`mutineer-reach-…`, ending in `.touch`) in the cache folder, including a custom `--cache-dir` (#781). A
  project whose tests read one of these files keeps the gap for it. The exception is such a file outside the
  root `.mutineer/` folder (the report, the baseline, the `--coverage-from` file, or the cache file in another
  `--cache-dir`) whose path is not UTF-8: git lists it and it cannot be fingerprinted, so every run captures
  every test, and `--coverage-from` refuses the capture. Give it a UTF-8 name or add it to `.gitignore`.

After such a change, if it changes which source lines a test reaches, delete `coverage.json` in the cache
directory once. The next run captures every test again.

The test list is part of the cache key, so a run with `since_paired_tests` under `--since` that narrows its
test list never gets a full cache hit on a full-run map. A narrowed run keeps its map in the `since` folder of
the cache directory, so the full-run map stays. A `--cache-dir` that you added only to keep the two apart is no
longer needed. A run with `--baseline` does not narrow, so it uses the full-run cache key.

Keep the cache folder writable while the mutants run. With either in-process strategy and with `--daemon`,
Mutineer can use a file there to check whether a test reached a mutation on a later line of a statement or
inside a block whose call ran at load. If Mutineer cannot create the file or cannot check it to decide a
survivor's verdict, the mutant scores `error` (#781). `--test-command` uses no reach probe.

Before the mutants run, Mutineer checks that the unchanged tests pass:

<a id="clean-check-since"></a>Under `--since`, "the test files that cover a source line" below means the test files that cover a
line of a source that holds a mutant of the run (#594). On a reused map (a cache hit, a partial recapture, or
`--coverage-from`), a red test outside that set does not stop the run, because no mutant runs it. A test
that is captured still runs alone, and a failure still stops the run: every test on a fresh capture, a test
whose last capture failed, and each test a partial recapture runs again (a new or edited test file, or a
test of a changed source). When no test covers any of those sources, the set is the same as without
`--since` (#718). A run with `--only`, or without `--since`, keeps the wider set (#719, #722). When the
narrowed set fails together (not by a timeout), the wider set runs together too, as before #594. If the wider set passes,
the run goes on with a warning: a mutant that runs several of the narrowed files together can count as
killed by mistake. In a JSON report, `summary.narrowed_clean_failed` lists those narrowed files. Otherwise the failure stops the run. If the wider set times out, the stop message
names the failure and the timeout. With `--daemon`, when the map build fails (for example, the `.mutineer`
folder is read-only), every mutant runs every `--test` file the run kept. The daemon first runs all of them
together, unmutated, so a red test stops the run rather than count as a kill (#729). When the daemon cannot
run that check, the run stops with exit 3. When the daemon fails to boot with an error, or dies during the
build, the first worker daemon runs that check before any mutant (#733). It also does so when no test recorded
coverage and the capture of a test file failed, because the build's own check leaves that file out (#758). When
`since_paired_tests` narrowed the test list, or under `--strategy full_reload`, that case stops the run at once. The check of every kept
`--test` file, in the daemon or on the worker, waits at least five times `--capture-timeout`, so a slow green
suite can finish. It waits longer when the build finished and the deadline from the measured tests is larger
(#736, #758).
A boot timeout stops the run. A test file that was
captured again in the run ran alone, so the count of files left out does not include it.

- **Fresh capture.** Every test file runs alone. A failure stops the run. The test files that cover a
  source line then run together. Mutineer prints how many files the together check left out. Under
  `--since`, the together check takes only the tests of the sources that hold a mutant.
- **Cache hit.** Only the test files that cover a source line run, alone and then together. A mutant runs
  only those files, so a red test outside them cannot change a result. Mutineer prints how many files it
  did not check. Under `--since`, only the tests of the sources that hold a mutant run. A test file whose
  last capture failed is captured again, which also runs it. When no test
  covers any source line, every test file runs. In a standalone run, a line that ran only while the sources
  loaded does not put every test file in this set (#426). The conventionally paired test for that source
  still covers the line. A test that a `tests:` map entry adds for that source covers the line too, when a conventionally paired test is in the run. `--test` turns the map off. When none of the run's tests are
  conventionally paired with the source, every test file stays in the set (#467). If a `ran_at_load` mutant has `tested: true` and a test outside that pair checks the value that the load built, add a `tests:` entry for that test. In a run with `--test`, the map is off: leave `--test` out, or confirm with `--test-command`. A line a test
  runs after the sources load covers that test, as on a boot or daemon run.
- **`--coverage-from`** (in-process `--rails` or `--boot` runs only; other runs ignore it). As on a cache hit: only the test files that cover a source line run, alone and then
  together, so a red test outside them does not stop the run. Mutineer prints how many files it did not check.
  Under `--since`, only the tests of the sources that hold a mutant run.
  The capture's test list must equal this run's, so `since_paired_tests` does not narrow a run with
  `--coverage-from`. A capture saved by a narrowed run does not fit a later full `--coverage-from` run (#552).
  A capture from a Mutineer older than 1.11.0, or one whose project files changed since, is refused with a
  reason (exit 2; see the coverage cache section above, #595).
- **`--test-command`.** No coverage map is built. The clean run runs every `--test` file.

Add the contents of `.mutineer/` and any in-project `--cache-dir` directory to `.gitignore`, but keep the baseline:

```gitignore
.mutineer/*
!.mutineer/baseline.json
**/.mutineer/file-swap-locks/
```

The last line ignores the locks that `--test-command` leaves beside source files in subfolders.
If your `.gitignore` has a `.mutineer/` line, replace it: git cannot re-include a file when its folder is ignored.

### Tests of the changed sources

From 2.0, `since_paired_tests` is on by default for a `--since` run with no `--threshold` above 0 and no
`--baseline`. The key has three values. Not set, a `--since` run narrows unless it has a `--threshold` above 0 or a
`--baseline`. `true` (`--since-paired-tests`) also narrows a `--threshold` run. `false`
(`--no-since-paired-tests`) runs every test, as 1.x did. On the Fizzy sample, a narrowed run missed 4 of the 44
kills of a full run (#553). A narrowed in-process or `--daemon` run uses only the test files
paired with the sources that have a mutant on a changed line: their convention tests and the tests of each
`tests:` map entry that holds them. The list keeps the order of the full list. Every source still loads, so a
source that another source loads keeps working. Stderr prints one line with the counts:

```text
[mutineer] --since: running 14 of 281 test files, the ones paired with the 8 of 120 paired sources that have a mutant on a changed line. A mutant that only another test reaches shows as survived or no_coverage, so a kill or a survivor can be missed. By default, a run with a --threshold above 0 or --baseline runs every test, so its score can differ. --no-since-paired-tests runs every test.
```

With `--since-paired-tests` and `--threshold`, the line instead ends: "no_coverage is outside the score, so
this --threshold gate can pass where a full run fails: gate on a full run, or add --baseline, which keeps
every test." The human report adds a `Tests: narrowed by since_paired_tests` line under the score.

In a JSON report, `summary.tests_narrowed` is `true` for such a run.

The run keeps its full test list when you give `--test`, `--test-command`, `--coverage-from` on an in-process
`--rails` or `--boot` run, or `--baseline` (flag or `baseline` key), and stderr says the setting has no
effect, naming the first of these that applies. This line prints only when you set the flag or the key to
`true`; the default says nothing. With the flags:

```text
[mutineer] --since-paired-tests has no effect when --baseline is given
```

When `since_paired_tests` or `baseline` comes from `.mutineer.yml`, the line names that key and the file
instead of the flag, for example `baseline in .mutineer.yml`. The other reasons always name the flag.

A run that ignores `--coverage-from` (no boot file, or `--daemon`) still narrows. A dry run runs no tests and prints nothing. When the tests of the sources
with a mutant on a changed line already make up the full list, no line prints: for example, every paired source
has such a mutant, or a `tests:` map entry adds every test. A library caller that builds
its own `Config` with no pairing rows also keeps the full list. When no changed line holds a mutant, the run
returns before it runs any test, with or without the setting.
Without `--since`, the setting does nothing, so the key can stay in a `.mutineer.yml` that full runs read.
A mutant that only a test of an unchanged source kills shows as `survived` or `no_coverage`. A mutant that
only such a test covers, and does not kill, shows as `no_coverage` instead of `survived`. `no_coverage` is
outside the score, so a narrowed `--threshold` gate can pass where a full run fails. That is why a run with a
`--threshold` above 0 keeps every test unless the key is `true`. A `--baseline` run keeps every test, so its new-survivor
check sees that mutant as `survived`.
When the kept tests cover no source line at all, a `--daemon` run says so on stderr.
To check one, run the same command with `--no-since-paired-tests`. If the mutant is killed there, add that test
to the `tests:` map for the changed source. If it survives there, it is a real survivor. The limits are in #552.
