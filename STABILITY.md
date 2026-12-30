# Stability contract

This file says what a Mutineer release promises not to break.
Mutineer uses Semantic Versioning.
A breaking change waits for the next major version.
This file describes Mutineer 1.8.0.
The latest published version is on [RubyGems](https://rubygems.org/gems/mutineer).

## What SemVer covers

| Contract | Version field today | A minor release keeps |
| --- | --- | --- |
| Commands | `run`, `init`, `triage`, `migrate`, `matrix merge` | the command and its meaning |
| CLI flags | the flags in `mutineer --help` | the flag and its meaning |
| Exit codes | `0`, `1`, and `2` | which result uses which code |
| JSON schema | `schema_version` `1.14` (1.8.2 reports `1.9`; 1.9.0 reports `1.10`; 1.10.0 reports `1.11`; 1.11.0 reports `1.12`; 1.12.0 reports `1.13`; 1.13.0 reports `1.14`) | existing keys and their meaning |
| Mutant ids | `summary.id_format` `2` | the same id for the same mutant |
| Config keys | the `.mutineer.yml` keys below | the key and what a value means |
| Action inputs | the `action.yml` inputs below | the input and its meaning |

A minor release may add a command, a flag, a key, an input, or a JSON key.
It does not remove one or change what an existing one means.
A fix to how Mutineer names a method can change the ids of mutants in that
method, and of a method with the same name in the same file.
The CHANGELOG names each such fix.
When an operator starts or stops declining a swap, the ids of later swaps of the same name in that method can change.
A saved `ignore:` entry or baseline for an old id can then match a different mutant.
Check saved ignores and baselines after an upgrade whose CHANGELOG names such a change.
The CHANGELOG names each such change.
Issue #508 tracks the fix, which is planned for 2.0.
The JSON rules are in [docs/json-schema.md](docs/json-schema.md).
The JSON `schema_version` is not the gem version.
Each number moves on its own.

### Exit codes

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | Score ≥ threshold (or no gate) **and** no baseline regression. |
| `1` | Score below `--threshold`, OR nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted, OR a `--baseline` regression, OR a runtime error, including a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them). |
| `2` | Usage / invalid-flag error, including a mistyped flag, a bad path (such as a missing `--boot` or `require:` file), or an unreadable baseline. |
<!-- /contract:exit-codes -->

Exit code 3 does not exist in 1.x.

### Config keys

These keys are accepted in `.mutineer.yml` in 1.10.0:

`operators`, `jobs`, `threshold`, `only`, `require`, `boot`, `rails`, `since`,
`framework`, `verbose`, `ignore`, `baseline`, `fail_fast`, `matrix`,
`test_command`, `daemon`, `timeout`, `capture_timeout`, `cache_dir`,
`allow_empty`, `since_paired_tests`, `shared_databases`, `tests`, `load_path`.

`since_paired_tests` is new in 1.10.0. It is off by default. An older version warns that the key is unknown and ignores it.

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
It exits 1 when the capture of a test file fails (a load error, a timeout or a crash), because the map would lack the lines that file covers. It then deletes the map it saved.
A failed clean check or a map that cannot be built or saved exits 1, and a usage error exits 2.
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

The `@v1` Action runs only mutineer 1.x.
Without `use-bundler`, a blank `version` input installs the newest 1.x gem.
With `use-bundler: true`, the Gemfile picks the gem and `version` is not used.
A 2.x gem from the `version` input, or from the Gemfile with `use-bundler`,
stops the step with exit 2. Mutineer 2.0 uses the `@v2` Action.
On a self-hosted runner, a 2.x gem that is already installed does not stop the step when the Action can pin the 1.x gem: without `use-bundler`, the Action runs the newest installed 1.x gem that satisfies the `version` input (issue #693).
A range that fits both 1.x and 2.x, such as >= 1.8, runs a 1.x gem that is already installed there.
When no installed 1.x gem fits the range (a hosted runner, or a self-hosted runner that starts empty), the install step installs the newest gem that fits, so after 2.0 is published such a range stops the step (issue #789).
If the Action cannot pin an installed 1.x gem, it runs the plain mutineer command, as before 1.15.0.
A 2.x gem then stops the step, and the message says what to do.

From 1.9.0, the --test flag accepts a directory or a quoted glob.
The Action test input accepts a directory.
Mutineer 1.8.2 and earlier reject a directory in the Action test input.

## 2.0 changes

Each item below is a planned break.
It is not the behaviour of 1.8.0.
Each item says whether a 1.x release warns about it, and names that release.
Where it prints no warning, the item says documented only.

- **Strict operator names and config keys.** 1.8.0 warns.
  Today an unknown operator name warns and is skipped.
  An unknown config key warns and is ignored.
  The warning names the closest valid name.
  A `.mutineer.yml` warning says that 2.0 makes it an error.
  In 2.0 both become errors.
  A `.mutineer.yml` that is not a YAML mapping is also a config error in 2.0 (exit 2).
  1.x warns and uses no setting from that file. 1.15.0 adds the 2.0 phrase to its warning.
- **Empty full scans fail.** 1.8.0 warns.
  When a full scan generates no mutants, 1.8.0 and later 1.x releases warn on stderr and 2.0 fails the run.
  Pass `--allow-empty` (or `allow_empty: true`) when an empty run is expected.
  It stops the "no mutants were generated" warning and avoids that failure in 2.0.
  An empty `--since` run stays a success when the sources had mutants before filtering and every source with no paired test reports zero mutants on changed lines.
  Before filtering, Mutineer counts mutants in paired and unpaired sources, including ignored mutants.
- **Exit code 3.** Documented only, except for one case that 1.15.0 warns about.
  1.x has no exit 3.
  When a run has no results, check the mutant counts for sources with no paired test.
  If any count is positive or unavailable, 1.15.0 explains why no mutant ran and warns that 2.0 exits 3.
  In this case, `--allow-empty` or `allow_empty: true` keeps the explanation, omits the 2.0 warning and avoids that failure in 2.0.
  In 2.0 an untrustworthy run exits 3.
  Exit 1 stays the code for tests that are too weak.
- **Old ids stop matching.** 1.8.0 warns.
  An old `ignore:` entry that matches a mutant warns that it uses the old id format, which did not include the file path.
  An old baseline whose ids match this run warns that the baseline uses the old id format.
  In 2.0 those old ids stop matching.
  Run `mutineer migrate` to rewrite old `ignore:` entries.
  Regenerate a baseline with `--format json`.
- **JSON `schema_version` 2.0.** Documented only.
  No run warns about this bump.
  The schema page already says a breaking change bumps the major version.
  1.8.2 reports `schema_version` `1.9`; 1.9.0 adds `killed[]` and dry-run JSON as `1.10`; 1.10.0 adds report keys as `1.11`; 1.11.0 adds `summary.tests_narrowed` as `1.12`; 1.12.0 adds the merged kill matrix of `mutineer matrix merge` as `1.13`; 1.13.0 adds `summary.narrowed_clean_failed` as `1.14`.
- **`--baseline` refuses `--fail-fast`.** 1.15.0 warns.
  In 1.x a `--baseline` run under `--fail-fast` stops at the first survivor. It can exit 0 with a new survivor that it did not reach.
  In 2.0 that run exits 2 before it starts, also with `--dry-run`.
  Turn fail-fast off in the job that uses the baseline: remove `--fail-fast`, or pass `--no-fail-fast` when `.mutineer.yml` sets `fail_fast`.
- **Parallel `--rails` by default, with the `reload` strategy.** 1.8.0 warns.
  Today `--rails` without `--daemon` is serial and uses `redefine`.
  A Minitest `--rails` run that 2.0 moves to the daemon prints a notice when no `daemon` value is written.
  A run with `--matrix`, `--coverage-from`, `--dry-run` or a written `redefine` strategy prints none, because 2.0 does not move it.
  Pass `--no-daemon` (or `daemon: false`) to keep the run serial and stop the notice.
  In 2.0, Minitest `--rails` runs in parallel with `reload`.
  RSpec stays serial.
- **A written `timeout` on a Minitest `--rails` run.** 1.15.0 warns.
  2.0 runs this run in the daemon, unless `--no-daemon`, `--strategy redefine`, `--matrix`, `--coverage-from` or `--dry-run` keeps it in-process.
  The daemon times each mutant itself.
  So a written `timeout` can act in another way than in 1.x.
  Read this section again in the 2.0 docs before you upgrade.
- **Provisioning failure moves from exit 1 to exit 3.** Documented only.
  1.8.0 does not warn about that move.
  Today a daemon that fails to boot exits 1.
  A worker database that cannot be provisioned scores those mutants as `error`.
  With `--threshold`, that run can also exit 1.
  In 2.0 a provisioning failure exits 3.
- **A `load_path` entry that `--test-command` cannot use fails the run.** 1.11.0 warns.
  From 1.11.0, the run skips an entry that is not a directory, or that has the path separator in its path, and continues.
  In 2.0 it exits 2 (#581).
- **`since_paired_tests` is on by default.** 1.15.0 warns.
  In 1.x a `--since` run uses every paired test unless `since_paired_tests` is on.
  In 2.0 a `--since` run with no `--threshold` above 0 and no `--baseline` uses only the tests paired with the sources that have a mutant on a changed line.
  It keeps the full test list with `--test`, with `--test-command`, or with a `--coverage-from` capture that the run reuses.
  A mutant that only another test kills then shows as `survived` or `no_coverage`.
  Pass `--no-since-paired-tests` (or `since_paired_tests: false`) to keep the 1.x run.
  Pass `--since-paired-tests` to get the 2.0 run now.

## Release rhythm

There is no weekly release pull request.
A maintainer opens one by hand when they want a release.
Pushing a tag leaves the gem unpublished until a maintainer approves the publish.

## Release rhythm after 2.0

Patch releases ship when a fix needs them.
At most one minor release ships per month.
The owner still has to confirm that number.
