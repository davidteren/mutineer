# Mutineer JSON report — schema reference

`mutineer run --format json` emits a single JSON object (one line, newline-terminated) describing the
whole run. Use it for CI checks, dashboards, and AI coding agents. Arrays have a
fixed sort order, independent of `--jobs` worker completion order. For the same
inputs and results, JSON output is byte-identical, except as noted at the end of this
paragraph. Results can still vary if
the tests or environment change. `survivors[]` sorts by
`(file, line, operator)`; `killed[]`, `no_coverage[]`, `uncapturable[]`, `ignored[]` and `baseline.new_survivors`
add `id`, as does `matrix.mutants`; `baseline.fixed_survivors` sorts by `(file, line, operator)`; `baseline.unverified_survivors` by
`(file, line, operator, id)`;
`no_verdict[]` by `(file, line, id, status, details)`; `per_source[]` by `file`;
`unpaired_sources[]` by `file`; `unmutated_subjects[]` by `(file, line, subject)`. Two exceptions:
`details` of an errored mutant can quote run-specific text (see `no_verdict[]`), and the
wall-clock values `timing` and each entry's `seconds` change from run to run (schema `1.11`, #495).

## Versioning contract

The top-level `schema_version` (a string, e.g. `"2.0"`) follows these rules:

- **Additive changes** (new keys on existing objects, new top-level keys) bump the **minor** version
  (`1.0` → `1.1`). Existing keys keep their meaning. Consumers MUST ignore unknown keys.
- **Breaking changes** (renaming/removing a key, changing a value's type or meaning) bump the **major**
  version (`1.x` → `2.0`).

A consumer should accept documents from each schema major that it supports and read only the keys it knows.

Schema `2.0` narrows `baseline.fixed_survivors`: a survivor without a verdict
is now listed in `baseline.unverified_survivors` instead. Consumers that accept
only schema `1.x` must support this new major before reading a current report.
Other existing keys keep their meaning. A saved 1.x report is not a valid
baseline. From 1.3.0 its ids are format 2. A report from before 1.3.0 has no
`summary.id_format` and uses the pre-path id. Run `mutineer migrate` on the
last 1.x release for those ids before 2.0. The steps are the Upgrade from 1.x
list in the CHANGELOG. A baseline with no `summary.id_format`, or with a value
other than `3`, exits 2. Reports written with `--since` remain invalid
baselines and exit 2. So do reports written with `--only` or `--fail-fast`
(`summary.partial`, #652). Id format 3 changes every mutant id (#508).
`baseline.unverified_survivors[].status` adds the value `foreign_path`.
`baseline.score_dropped` now compares the exact scores from the counts of
both reports, so it can differ from a comparison of the rounded scores.
Schema `2.0` also adds `summary.ran_at_load_tested` and `ran_at_load[].tested` (#286).
Schema `2.0` also adds `summary.partial` (#652), `summary.sources`, `summary.operators` and `baseline.selection_gap` (#651).
`summary.legacy_id_matches` is removed. A baseline with no `summary.id_format`, or with a value other than `3`, exits 2 (#508).

Compare `schema_version` as two integers, major then minor, so `1.10` follows `1.9`.

Mutant `id` values are opaque identifiers. How an id is derived is versioned by
`summary.id_format`, not by `schema_version`: when `id_format` changes, every id
value can change while the key keeps its type and meaning. Compare ids only
between reports with the same `id_format`. A missing key is the pre-path format, from before 1.3.0.

The stability contract lists every versioned surface.
This schema is one of them.
See [STABILITY.md](https://github.com/davidteren/mutineer/blob/main/STABILITY.md).

## Top-level shape

```jsonc
{
  "schema_version": "2.0",
  "summary":      { /* run totals, see below */ },
  "survivors":    [ /* mutants the suite failed to catch; review for test gaps or equivalent behaviour */ ],
  "killed":       [ /* mutants a test caught; ids for joining runs (#361) and the diff (#498) */ ],
  "no_coverage":  [ /* mutants on lines no test exercises, or a continuation whose sentinel the tests did not write (#254, #289, #345) */ ],
  "uncapturable": [ /* mutants whose would-be test errored during coverage capture */ ],
  "unplaceable":  [ /* mutants the strategy cannot load where the tests call them; not run, or run and then found not placed (reload, #712); with the diff (#498) */ ],
  "ran_at_load":  [ /* mutants on a line that ran while the app or class loaded, or in a block whose call did (#493); no verdict; with the diff (#498) */ ],
  "no_verdict":   [ /* mutants that were attempted and produced no verdict; with the diff (#526) */ ],
  "ignored":      [ /* mutants the user suppressed (equivalent mutants) */ ],
  "per_source":   [ /* per-file roll-up */ ],
  "unpaired_sources": [ /* sources with no paired test, sorted by file */ ],
  "unmutated_subjects": [ /* methods the selected operators did not mutate */ ],
  "timing":       { /* wall-clock seconds of the run and its phases (#495) */ },
  "matrix":       { /* present ONLY with --matrix: which tests kill which mutants */ },
  "baseline":     { /* present ONLY with --baseline: the delta vs a prior run */ }
}
```

### `summary` (object)

| Key | Type | Meaning |
|-----|------|---------|
| `total` | int | Classified results included in this report, across all statuses. With `--fail-fast`, unscheduled candidates are omitted, so this is not the full generated candidate count. Mutants in sources with no paired test are not in `total`. |
| `killed` | int | Mutants a test caught (suite went red). |
| `survived` | int | Mutants no test caught. Review each for a missing test or equivalent behaviour. |
| `no_coverage` | int | Mutants on a line no test exercises (excluded from score). Under `--strategy full_reload`, a test that called a method of a named class from before the reload gets no credit for that source file. A class with no name from before the reload is treated the same. The run prints the stale-reach line. A test that runs old code only through a stored block gets no stale-reach line, and its mutants can be `no_coverage`: set that reference in `config.to_prepare`, or run without `--strategy full_reload` to compare. A test that calls a source's method on a module with no name that the reload does not build again (a gem or boot code made it) loses real credit for the whole file, and it does not run for the file's macro mutants, so one can be a false `survived`: run without `--strategy full_reload` to compare. The run does not see old code when boot code gave a class with no name a constant, or when a test calls a method defined on one object kept from boot: a mutant there can be a false `survived` (#668). Also a mutant on a later line of a multi-line statement (#254, #289) — the right side of `a &&` on its own line, or a call inside a one-line block — when the tests of that statement did not kill it and the probe did not see the mutated expression return during a test (#345), or when reload did not place it (#712, see `unplaceable[]` below). The probe is a sentinel the child writes the first time that expression returns during a test; a load-time call and a raise inside the expression do not write it. Mutineer ran the tests that ran the statement's other lines (for a one-line block, the first or last line, never the `def` line). A survivor the probe saw return is `survived` and counts in the score. The probe covers a trailing operator, a method chain, a multi-line argument, a hash entry, and a heredoc interpolation. |
| `uncapturable` | int | Mutants whose covering test errored during capture — a broken harness, not a gap (excluded). |
| `unplaceable` | int | Mutants the strategy cannot load where the tests call them, so they have no verdict (excluded). These were not run: under `--strategy redefine`, a method whose class or module cannot be named statically, or any method in a concern's `included` or `prepended` block; under `--strategy reload`, some methods in such a block, and the methods of the reload cause table under `unplaceable[]` below (#492, #504, #528, #529, #543). The one exception is the last cause of that table: reload finds it only when the mutant runs, so those mutants ran their tests (#712). Under `--strategy full_reload`, only a method or a class-body macro in code that a second load skips (#529, #573, see below), and a source the reloading autoloader does not manage. An older Zeitwerk with no `cpath_expected_at` cannot name that source, and the daemon then reports `error` instead of `unplaceable`. `full_reload` places the other reload causes (a hook block, a superclass block, a kept builder block, a `define_callbacks` def and a load-time skip). See `docs/rails-setup.md`, Full reload. Not part of `no_verdict`, so they do not fail `--threshold`. Additive key (schema `1.7`). Counted in the unrun share: when `unplaceable + skipped_invalid + ran_at_load + unpaired_mutants` is more than 1 and more than 10% of `attempted + unplaceable + skipped_invalid + ran_at_load + unpaired_mutants`, stderr warns on every format. `--fail-fast` leaves `unpaired_mutants` out of that sum. The warning does not change the exit code (schema `1.9`, #291). |
| `ran_at_load` | int | Mutants on a method-body line that ran while the app booted or the class loaded, before the mutant was applied (excluded). A test can check a value the original code computed then, so a survivor there is not trusted, and a line that only ran at load is not a coverage gap. A kill stays a kill. After 1.9.0, an in-process or `--daemon` run also counts a survivor in a block or lambda literal here when the call that holds the block ran at load and the mutated expression did not return during a test. The line of such a mutant need not have run at load (#493). Not part of `no_verdict`, so they do not fail `--threshold`. `--test-command` re-runs the load and verifies them. Counted in the unrun share (see `skipped_invalid`). The warning names how many of them survived their tests (#286). Additive key (schema `1.7`). |
| `ran_at_load_tested` | int | The `ran_at_load` mutants that the run scored `survived` with their tests before a load rule moved them. Each can hide a test gap. The other `ran_at_load` mutants had no test selected and never ran. Excluded from the score, from `attempted` and from `no_verdict`, as `ran_at_load` is. To get a verdict, see `ran_at_load[]` below. New in schema `2.0` (#286). |
| `skipped_invalid` | int | Mutants that didn't re-parse and were never run (excluded). Counted in the unrun share: when `unplaceable + skipped_invalid + ran_at_load + unpaired_mutants` is more than 1 and more than 10% of `attempted + unplaceable + skipped_invalid + ran_at_load + unpaired_mutants`, stderr warns on every format. `--fail-fast` leaves `unpaired_mutants` out of that sum. The warning does not change the exit code (schema `1.9`, #291). |
| `declined` | int | Candidates the operators found and did not mutate, so they are not in `total`: a heredoc the edit would split, a string with no quotes of its own (a heredoc line, a `%(...)` part, a `%w[]` element, a regex, backtick or interpolated-symbol part) that `literal_mutation` cannot empty (#469), or an equivalent skip listed on the [equivalent-skips page](equivalent-skips.md). Counted per operator, so a candidate two operators decline counts twice. Counted before `# mutineer:disable-line` and `ignore:` apply. `--only` narrows it; `--since` does not. Additive key (schema `1.9`, #291). |
| `declined_by_operator` | object | The same count per operator name, operator name => int, only operators above zero, keys sorted. `{}` when none. Additive key (schema `1.9`, #291). |
| `subjects` | int \| null | Methods found in the run's sources, each counted once. Methods, not mutants, so not in `total`. `--fail-fast` does not narrow it: it counts every method found, while `total` omits unscheduled mutants, so the two are not one denominator. `--since` keeps methods whose `def` intersects the diff, matching `unmutated_subjects` (#420). `null` only when a program calls the reporter without both method counts (one alone counts as none); the CLI always fills both. Additive key (schema `1.10`, #386). |
| `unmutated_subjects` | int \| null | Methods the selected operators gave no mutant, an empty method included. `unmutated_subjects[]` below lists them. Decided before the run, so `--fail-fast` does not narrow it. `--since` keeps methods whose `def` intersects the diff (#420). `null` when `subjects` is `null`. Additive key (schema `1.10`, #386). |
| `errored` | int | Mutants whose run crashed, whose first failed Minitest test or RSpec example had a database connection or lock error, or whose reach probe file Mutineer could not create or check when needed (#781). Excluded from the score. Each one is in `no_verdict[]` with `status` `"error"`. |
| `timeout` | int | Mutants whose run exceeded the per-mutant timeout, or whose in-process worker hung outside the test run and was stopped (excluded). |
| `ignored` | int | Mutants suppressed via `# mutineer:disable-line` or `.mutineer.yml` `ignore:` (excluded). Under `--since`, only those on changed lines. |
| `dropped` | int | Repeats of a kept mutant that were not run (#159, #275). Two edits on one line that produce the same source count once. The same mutated source on two start lines stays as two mutants, and `--since` keeps each by its own start line. Not in `total` and not in the score. Each id is on the kept mutant's `copies`. Count each dropped copy once. The same `copies` list is repeated when one mutant is in two arrays: an uncapturable mutant is in `uncapturable[]` and `no_verdict[]`, and a new baseline survivor is in `survivors[]` and `baseline.new_survivors[]`. Summing `copies` across every array counts those ids twice. `--since` and `--only` narrow the count. `--fail-fast` counts only copies of mutants in this report. A mutant that did not re-parse has no row, so its repeats are not counted. Additive key (schema `1.10`, #374). |
| `attempted` | int | `killed + survived + no_verdict`. This includes a failure to create the reach probe file before the tests start (#781). It excludes `skipped_invalid`, `ignored`, `ran_at_load`, `no_coverage` and `unplaceable`. A later-line mutant (#254, #289) can run its statement's tests and still count as `no_coverage` if the probe did not see the mutated expression return during a test (#345). A mutant that reload did not place can also run tests and count as `no_coverage` or `unplaceable` (#712). A `ran_at_load` mutant is not in `attempted`, also when it survived its tests first. |
| `no_verdict` | int | Attempted mutants that produced no verdict: `errored + timeout + uncapturable`. The completeness gate is `no_verdict / attempted`. |
| `score` | float \| null | `killed / (killed + survived) * 100`, rounded. **`null`** when the denominator is empty (no covered mutants) — never `0.0`. |
| `scoped` | bool | `true` when the run was diff-scoped (`--since`): the score covers only the changed-line mutants, so it is not comparable to a full-run score. A scoped CURRENT run skips `--baseline`'s score-drop check (new-survivor detection still applies); a scoped report is REFUSED as a baseline (exit 2) because survivors outside its diff would read as new regressions. Additive key (absent in reports from older versions; treat absent as `false`). |
| `partial` | bool | `true` when the run had `--only` or fail-fast on, so it can leave out survivors. Such a report is not a valid baseline (exit 2). It follows the flags, not the result: a fail-fast run that found no survivor is also `true`. Treat an absent key as `false`. Additive key, schema `2.0`, #652. |
| `tests_narrowed` | bool | `true` when `since_paired_tests` gave this run fewer test files than pairing found (see "Tests of the changed sources" in `cli.md`). A mutant that only a dropped test reaches shows as `survived` or `no_coverage`, so do not compare the score with a full run's. From 2.0 this is the default for a `--since` run with no gate. It marks only this cut of the test file list: an explicit `--test` list, a `--test-command` run, and the choice of covering tests for each mutant leave it `false`. It is `true` only in a run where `scoped` is also `true`. Absent in older reports: treat absent as unknown, because 1.10.0 (schema `1.11`) could narrow a run without this key. Additive key (schema `1.12`, #552). |
| `narrowed_clean_failed` | array of string \| null | The test files of a `--since` clean check that failed when they ran together, while the test files of every source then passed together, so the run went on (#722). The stderr warning `[mutineer] clean check: the N test files of the sources that hold a mutant failed together, …` names the same case. A mutant that runs several of these files together can count as `killed` by mistake, so a kill of such a mutant, and the score, can be too high. Project-relative paths, sorted. `null` when that did not happen: the narrowed set passed, the run was not narrowed, or the run stopped on a red clean check. It is also `null` when a program calls the reporter without it; the CLI always passes it. It changes no verdict, score or exit code. Additive key (schema `1.14`, #728). |
| `backend` | string \| null | The path that made the verdicts: `daemon`, `in_process` or `test_command`. A default-daemon run that took the one-worker fallback still says `daemon`. `null` when the caller did not say. A dry run has no such key. Additive key (schema `2.0`). |
| `strategy` | string \| null | The strategy of that path: `reload`, `redefine` or `full_reload`, and `null` for `test_command`, which uses neither. Some verdicts differ between strategies, so compare a baseline only with a run of the same strategy (the run warns when they differ). `null` when the caller did not say. Additive key (schema `2.0`). |
| `sources` | array of string \| null | The source files that the run selected, as project-relative paths, sorted. A source outside the project is an absolute path. When Mutineer pairs the tests, a source with no paired test is not in the list (`unpaired_sources` counts those). With `--test` there is no pairing, so the list has every source. `--since` and `--only` do not narrow the list: `scoped` and `partial` mark those runs. A `--baseline` run reads it in the baseline to see if both runs cover the same code (`baseline.selection_gap`). `null` when the caller did not say. Additive key (schema `2.0`, #651). |
| `operators` | array of string \| null | The operator names of the run, sorted, the default ones included when no list was given. A `--baseline` run reads it as it reads `sources`. `null` when the caller did not say. Additive key (schema `2.0`, #651). |
| `id_format` | int | The mutant id format. `3` means the hash starts with the format number, and a declined candidate keeps its occurrence, so no id equals a 1.x id (#508). **Read this key, not `schema_version`, to learn the id format.** A baseline with no `summary.id_format`, or with a value other than `3`, exits 2. From 1.3.0 the key is `2`. A report from before 1.3.0 omits it and uses the pre-path id. Additive key (schema `1.4`). |
| `unmatched_ignores` | array of string | `ignore:` ids that matched no mutant in this run's sources and operators, in file order, each id once. A dropped repeat of an edit counts as matched. An old-format id matches nothing in 2.0, so it is listed (stderr names `mutineer migrate` for it). Empty when every loaded entry matched, or when `ignore:` is empty. Under `--only` the list holds only old-format ids that hit a mutant of the run: `--only` narrows methods before matching, so an empty list there does not mean every entry matched. `--since` does not add ids: matching happens before the diff narrows the run. A run of some files lists entries those files and operators do not match. A source that was passed and then skipped for lack of a paired test still counts, so `run` and `run --dry-run` agree. stderr says the list covers only that run. The exit code stays 0. `mutineer migrate --dry-run` over every source lists the same kind of entry and exits 1. Additive key (schema `1.10`, #377). |
| `unpaired_sources` | int | How many sources had no paired test. `--only` and `--since` can leave a source at 0. The source stays in this count. Additive key (schema `1.10`, #381). |
| `unpaired_mutants` | int | Non-ignored scheduled mutants in those sources. A failed count is left out of the sum. These mutants are excluded from the mutation score and are not in `no_verdict`, so they cannot fail `--threshold`. The human share is this count over `total - ignored + unpaired_mutants`. `--fail-fast` omits that percentage. `0` can mean no mutant, or no changed line under `--since`. Additive key (schema `1.10`, #381). |
| `callback_growth` | array of object \| null | The classes the stderr warning `[mutineer] after a reload, …` names (#479): one `{ class, file }` row for each class whose own callback count grew after a reload, and the file whose reload grew it, sorted by `(file, class)`. For a source inside the project root given by its real path, `file` has the form of `file` in `killed[]` and `survivors[]`, so match on equal `file`. The row resolves symlinks, so a source given through a symlinked folder, or one outside the root (an absolute real path), can have a different `file`. A test that counts callback runs or errors can kill mutants of that file falsely. To check those kills, run the file with `--no-daemon --strategy redefine` or with `--test-command`. `[]` means that the run logged no growth. Under `--strategy full_reload` the array is `[]`, because each class is built once. It is not proof that no class grew: a check that fails inside a mutant's child prints a stderr line and logs nothing (#531). A run that never reloads (`--strategy redefine` without `--daemon`, or `--test-command`) has `[]`. `null` means that a `--strategy reload` or `--daemon` run could not create its log, so it checked nothing, and a stderr line says so. It is also `null` when a program calls the reporter without the rows; the CLI always passes them. It changes no verdict, score or exit code. Additive key (schema `1.11`, #505). |

### `survivors[]` (array of object)

Each surviving mutant — the records an agent or reviewer acts on:

| Key | Type | Meaning |
|-----|------|---------|
| `subject` | string | Fully-qualified subject, e.g. `Calculator#add`. A method in a `class_methods` block in the body of a module that ran `extend ActiveSupport::Concern` earlier in the same file (or of a `Module.new` block assigned to a constant that did) is named on the module the includer extends, e.g. `Billing::ClassMethods#rate`. Any other `class_methods` method keeps its enclosing name, e.g. `Billing#rate` (`Billing.rate` in `class << self`), and is `unplaceable` under redefine. A class-body macro is named with its first argument, e.g. `Card.has_many(:entropies)`, or `Card.before_save()` when that argument is not a symbol. That name is a call with parentheses after a `.`, not a method name, so do not parse it as `Class.method`. |
| `file` | string | Source file path, relative to the project root for a file inside the project (`./lib/x.rb` and an absolute path both report `lib/x.rb`); a file outside the project keeps the path as passed. |
| `line` | int | 1-based line of the mutation. |
| `operator` | string | Operator name, e.g. `arithmetic`, `comparison`. The opt-in macro operators add `macro_removal` and `macro_option_removal`, here and as keys of `summary.declined_by_operator`. |
| `id` | string | **Offset-free id** (12 hex chars). Includes the file path relative to the project root (a source outside the root uses its absolute real path, so its ids differ between machines). Unrelated edits preserve it when the path, qualified method name, mutated token, and repeated-name/mutation order stay the same. File moves, renames, and root changes can change it. See [Mutant ids](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids). Paste into `.mutineer.yml` `ignore:`, or diff between runs (this is what `--baseline` matches on). |
| `token` | string | The code the operator replaces, with whitespace collapsed, e.g. `+`. A token of only whitespace shows as one space (before schema `2.0` it was empty, #688). A token over 50 characters is cut to 47 characters and ends in `...`. |
| `diff` | string | A unified diff with no context lines: `-original` / `+mutant` lines under a hunk header that gives each side's start line and, when it is not 1, its line count (`@@ -3,2 +3 @@`). For a `file` given relative to the project root, `git apply --unidiff-zero` run from that root accepts it. An absolute or `../` path needs `git apply --directory`/`-p` or an edit. The diff is UTF-8. To apply the change of any entry, follow these steps: 1. If `git check-attr working-tree-encoding -- <file>` names an encoding, apply `diff` as it is: Git converts that file itself. When the changed line of such a file holds an invalid byte or a lossy character, no field gives a patch that applies (#532). The same holds when that file's path is not valid UTF-8: `diff` prints the path as `\xNN`, and Git wants `diff` there. 2. Else, if `diff_base64` is present, decode it and apply the bytes. 3. Else apply `diff` as it is. 4. `diff: null` means that the entry has no change to apply. `diff_encoding` is for a consumer that prefers to transcode the text. Ready to hand to an agent as "write a test that fails under this change." |
| `diff_encoding` | string | Present only when the source file is valid in an encoding other than UTF-8 and ASCII, for example `EUC-JP`, `Shift_JIS` or `ISO-8859-1` (from its magic comment, such as `# encoding:`). It is the Ruby name of that encoding. JSON text is UTF-8, so `diff` is the UTF-8 form of the change, and `git apply` rejects it for a changed line with non-ASCII text. To apply it, transcode every line after the two `---` / `+++` header lines from UTF-8 to `diff_encoding` and write the result as bytes (in Ruby, `hunk.encode(diff_encoding)`). Leave the header lines as they are: they hold the path, which is UTF-8. A source path that is not valid UTF-8 is the exception: `diff` prints it as `\xNN`, so use `diff_base64` (step 2 of the recipe in the `diff` row). `git apply --unidiff-zero` then accepts the patch for that file. The exception is a file with a `working-tree-encoding` Git attribute (`.gitattributes`): Git applies the UTF-8 form there, so use `diff` as it is (step 1 of the recipe in the `diff` row). Absent for a UTF-8 or ASCII source, whose `diff` applies as it is, for a `binary` source, whose bytes are read as UTF-8, and for a source whose bytes are not valid in its encoding, whose bad bytes print as `\xNN` in `diff` and cannot be restored. Also absent when the change may hold a credential (see `diff_base64`, #540). Also absent when a changed block does not convert back to its own bytes (Windows-31J byte pair `0xFA4A` reads as U+2160, which encodes back as `0x8754`), because the lines could not be restored. In those last three cases (invalid, binary-tagged with non-UTF-8 bytes, lossy), `git apply` rejects the diff when the changed lines hold the bytes that cannot be restored. Such an entry carries `diff_base64`, the exact patch. Bytes outside the changed lines are not in the diff, so a diff whose lines are all ASCII still applies. The same key is on a `killed[]`, `unplaceable[]`, `ran_at_load[]` or `no_verdict[]` entry, which carries `diff`, when its source qualifies. Additive key (schema `1.11`, #510). |
| `diff_base64` | string | Present only when the bytes of `diff` are not the exact patch for the file's bytes: a non-ASCII changed line in a source whose magic encoding is not UTF-8 or binary (with or without `diff_encoding`), an invalid byte or a byte with no Unicode mapping (such as `0xA5` in ISO-8859-3) on a changed line, or a `binary` source whose changed line is not UTF-8, or a source path that is not valid UTF-8 (#532). Absent, together with `diff_encoding`, when the change may hold a credential: redaction would change `diff` or the patch bytes (a `DATABASE_URL` password or a URL password), or a credential is configured and the patch bytes are not valid UTF-8, so they cannot be checked. Both keys would carry the bytes past the stdout redaction. They are absent under `--output` too, where `diff` is not redacted. Such an entry has no exact patch (#540). It is standard base64, on one line, of that exact patch: the two header lines (the path in its own bytes, see below) and the hunk header as in `diff`, and each `-` and `+` line in the file's own bytes. Decode it, write the bytes to a file, and run `git apply --unidiff-zero` (in Ruby, `row["diff_base64"].unpack1("m")`). Follow the recipe in the `diff` row: a file with a `working-tree-encoding` Git attribute takes `diff`, not these bytes. A source path that is not valid UTF-8 prints as `\xNN` in `diff`; the header of `diff_base64` names the file by the path's own bytes. The same key is on a `killed[]`, `unplaceable[]`, `ran_at_load[]` or `no_verdict[]` entry, which carries `diff`. Additive key (schema `1.11`, #518). |
| `copies` | array of string | Present only when at least one other copy of this edit was dropped. Each string is that copy's id. The copies are the same change: same line, same mutated source, from this operator again or from another. Order is the order they were dropped, which follows `mutineer --list-operators` and then position in the method. An `ignore:` entry still ignores only its own id, so paste every id to ignore the edit. `mutineer triage` prints one entry per id. Absent when there are none. The same key appears on `killed[]`, `no_coverage[]`, `uncapturable[]`, `unplaceable[]`, `ran_at_load[]`, `no_verdict[]`, `ignored[]` and `baseline.new_survivors[]` when that row's mutant has a dropped copy. Additive key (schema `1.10`, #374). |
| `seconds` | float \| null | Wall-clock seconds of this mutant's run step, rounded to 3 decimals. `null` when no time was measured: a verdict made without a run, or a worker that crashed or was stopped before it reported. The run step differs by backend: in process, the fork, the load of the mutant and its tests; with `--daemon`, the request round trip, including a daemon respawn (an app boot) after a crash; with `--test-command`, the whole command, including its app boot. So values do not compare across backends. Under `--jobs` above 1 mutants run at the same time, so the sum of `seconds` can exceed `timing.mutants_seconds`. A timeout of the test run shows the time until the kill. The same key is on `killed[]` and `no_verdict[]` entries. Not byte-stable. Additive key (schema `1.11`, #495). |

### `killed[]` (array of object)

Additive key (schema `1.10`, #361). Every killed mutant as
`{ subject, file, line, operator, token, id, diff, seconds }`, sorted by
`(file, line, operator, id)`.
`killed.length` equals `summary.killed`. Use this to join two runs by id
(for example Minitest vs RSpec on the same source) without subtracting every
unscored category from a full id list.

`diff` is the same text a `survivors[]` entry gives for that mutant, so a
consumer can match a killed mutant by its change, for example against a
declared equivalent mutant. It is `null` only on an entry with no subject, whose `subject`, `file`, `line`,
`operator` and `token` are `null` too. Additive key (schema `1.11`, #498). `diff_encoding` and `diff_base64`
are there under the rules of `survivors[]`; follow the recipe in its `diff` row to apply the change.
A report whose mutants are mostly killed is about twice as large with it:
on Mutineer's own self-check run, 233 killed diffs added 52,242 bytes to a 53,464-byte report.

### `no_coverage[]`, `uncapturable[]`, `unplaceable[]` and `ran_at_load[]` (array of object)

Each entry is `{ subject, file, line, operator, token, id }`, sorted by
`(file, line, operator, id)`. `unplaceable[]` and `ran_at_load[]` entries also carry `diff`, as
`killed[]` does, so a consumer can run those mutants itself (additive key, schema `1.11`, #498).
`no_coverage[]` and `uncapturable[]` entries have no `diff`. An uncapturable mutant's `no_verdict[]` entry has it, with `diff_base64` when the source needs it (#526, #518). `no_coverage` is a coverage gap: no test runs the line, or (#254, #289, #345) the tests that run a later line's statement did not kill the mutant and the probe did not see the mutated expression return during a test, so only a return of that expression that survives, or a test that kills it, clears the entry (under reload, not when the mutant load did not define its method, #712: the last cause in the table below); `uncapturable` means the test that
should cover the line errored while capturing coverage (fix the harness, not the test). `unplaceable` (schema
`1.7`) means a `--strategy redefine` run did not run the mutant because its method's class or module cannot be
named statically (an anonymous `Class.new`, a relative path such as `User::Permission` inside a namespace,
a class or module opened or assigned in `class << self`, a `self::X` opened in a block or assigned in one
that does not build a class, a method in an `included` or `prepended` block, which ActiveSupport runs in each
includer, or a method in a `class_methods` block that is not in the body of a module known as a concern (see
`subject` above), such as one inside Rails' `concerning` or an unassigned `Module.new`); `--strategy reload`
runs these, except some methods in an `included` or `prepended` block, and a method inside the block of a
class statement's superclass call, such as `class X < Struct.new(:a) do ... end` (#492). When such a class is
already loaded, reload reopens it with the superclass it already has, so the same class object keeps its
instances and subclasses, and the superclass call and its block do not run again. A class that is not loaded yet
runs its superclass call as written. A `Data.define`, `Struct.new`, `Class.new` or other call
superclass with no method in its block reloads as usual. So does a plain local write of such a call,
`class Q < (base = Struct.new(:a))`: the local is set to the live superclass (#512). A superclass that
sets a local in another way (`||=`, multiple assignment, a write deeper in the expression), or that is a
bare variable read such as `class Q < base`, keeps its text and still errors on reload when it builds a new
class (#527). A superclass call also keeps its text in each of these cases:

- it reads a local variable, other than a parameter of a block inside it, such as `class Row < Class.new(base)`;
- it uses an instance, class or global variable;
- it reads a constant that the same file builds again with a value that reload does not keep, or writes
  with `const_set`. When a `const_set` name is computed, every constant counts, with the same core
  constant exemption as for a kept builder (see the list below). The builder's own `Struct` or `Class`
  counts when that `const_set` may write that name;
- it calls a method that the same file defines, with any receiver, such as `class Point < point_base`, also
  through `send(:point_base)` or `method(:point_base).call`. A `send` or `method` call with a computed
  name counts in a file that defines a method (#533). The `Struct.new`, `Data.define` or `Class.new`
  call itself does not count.

A constant whose value holds only data, such as `FIELDS = %i[a b].freeze`, does not count. A local variable counts even when it holds only literals. When that
call builds a new class, every mutant of the file that loads scores `error` with
`superclass mismatch` (#527), instead of keeping a stale parent and giving false survivors. Run that file
with `--strategy redefine`, or assign the class to a constant with a builder whose arguments are
literals or constants (`Fields = Struct.new(:v)`), which reload keeps (#575). A superclass that reaches a rebuilt class through another
file or a registry keeps the old parent, so a mutant in that class can survive falsely (#574).

Under `--strategy reload` and `--daemon`, a method is `unplaceable` for one of these causes. Each row is
explained below.

| Under `--strategy reload` and `--daemon`, a method is `unplaceable` when it is | Why reload cannot place it | What runs it |
|---|---|---|
| in the block of a class statement's superclass call, such as `class X < Struct.new(:a) do ... end` (#492) | Reload keeps the live superclass, so that block does not run again (#576). Redefine has no named owner for it. | `--test-command` |
| in the value of a constant set with `\|\|=` (#529) | The first load set the constant, so a second load skips the code. | `--strategy redefine`, `--test-command` |
| in the value of an instance, class or global variable set with `\|\|=`, such as `@row \|\|= begin def x; end end`, inside a method body too (#573) | Reload cannot know if code set the variable before the mutant load. When it did, the load skips the code. Redefine also cannot place a method in a builder with no name, such as `@row \|\|= Struct.new(:v) do ... end`. | `--strategy redefine` (a method it can name), `--test-command` |
| in code that a guard skips once `X` is defined, when that code defines `X` (#529, #573). The guard is `unless defined?(X)`, `if !defined?(X)`, the `else` branch of `if defined?(X)` (a ternary too), `defined?(X) \|\| ...`, `!defined?(X) && ...`, or the same forms with `const_defined?(:X)` or `const_defined?("A::X")`. The code defines `X` with a class, module or constant write, or with `const_set(:X, ...)` | The first load defined `X`, so a second load skips the code. | `--strategy redefine`, `--test-command` |
| in or after a top-level statement that runs a `return` once `X` is defined, such as `return if defined?(X)`, `defined?(X) and return` or `!defined?(X) or return`, when the other branch of that statement or a later statement of the file defines `X` (#573, #712). The `return` may sit at any depth of that statement, also in a nested `if`, a `begin ... rescue` group or a block, because it may run; not in a `def`, a lambda, or a class, module or `class << x` body. A method in the other branch of that statement counts too | The first load defined `X`, so a second load stops at the `return`. | `--strategy redefine`, `--test-command` |
| in the block of `X = Struct.new(...) do`, `Data.define(...) do`, `Class.new do` or `Module.new do` that reload keeps (see below), when the block has a statement that reload does not run twice (#528) | Reload keeps the class. It runs the block again only when the block has no parameter and each statement is a method definition on the class or `self` other than a hook such as `method_added` or `inherited`, a constant assignment whose value is a builder with literal arguments only or reads nothing of the class and builds no new object, `attr_reader`, `attr_writer`, `attr_accessor`, a visibility call, or a `class`, `module` or `class << self` statement with such a body. One other statement, such as `alias_method`, `include` or `delegate`, keeps the whole block from running again (#576). | `--strategy redefine`, `--test-command` |
| a method that calls `skip_callback` or a `skip_*_action` when the file calls such a method outside every method, or that gives a skip that runs at load its filter or condition (#543) | The reload drops a conditional skip that the first load already applied, so the mutated call would not reach Rails (#578). | `--strategy redefine`, `--test-command` |
| a method that calls `define_callbacks` or `define_model_callbacks` (#504) | Reload skips a chain the class already has, with the options the call gives. | `--strategy redefine`, `--test-command` |
| some methods in a concern's `included` or `prepended` block (#256, #297) | The block runs only when a class first includes the concern. See the list below. | `--test-command` |
| a method that no run of the file or of a test defined again: a guard, a `\|\|=` or a `return` that the rows above do not name skipped it (#712) | The first load set what the guard reads. Reload cannot see that in the text. It sees it when the mutant runs: the mutated `def` never ran, so the tests ran the original method. A mutant on a later line of a statement, whose tests are a guess (#254), is `no_coverage` instead. | `--strategy redefine` (a method it can name), `--test-command` |

Reload keeps the class of a constant that a class builder sets, such as
`Point = Struct.new(:x) do ... end` (#503, #528) or `AppError = Class.new(StandardError)` (#575). It no longer builds a new class on each mutant load, so a
subclass, an instance and a constant in another file still point at the class the mutant reaches, and a class
statement of the same file that inherits from it (`class Row < Point`) reopens with the same parent. Reload
keeps such a value only when all of these hold, and otherwise leaves the text as written, so the file builds
the class again on each load (#699):

- the value is `Struct.new`, `Data.define`, `Class.new` or `Module.new`, with or without a block, and each
  argument is a literal (symbols, strings, numbers, `true`, `false`, `nil` and keyword pairs of those), a
  constant (`Class.new(StandardError)`, `Class.new(A::B)`), or a splat of a constant
  (`Struct.new(*FIELDS)`) (#575). A variable or a call in an argument (`Class.new(base)`,
  `Struct.new(*fields)`) and a builder method of the file (`Point = build_point`) are left as written;
- no argument names a constant that the file builds again: a constant whose value this rule does not keep,
  a constant that `const_set` writes, or a constant whose builder reads such a constant, along the whole chain
  (`Base = make_base; Row = Class.new(Base)` leaves `Row` as written). Each part of a path counts
  (`Class.new(NS::Error)` reads `NS`). A `send`, `public_send` or `__send__` with a computed method name,
  three arguments and a literal constant name second (`send(m, :Base, v)`, #699) counts as a `const_set`
  of that name. A `const_set` with a computed name may write any constant. Then
  a builder that reads a constant is not kept, other than a core constant such as `StandardError` read as
  `::StandardError`, `Object::StandardError`, `::Object::StandardError` or a bare name outside a class or
  module body (inside one, the body's own `const_set` may write that name). A read through another
  parent, such as `IO::EOFError`, is not exempt. No core constant counts as safe when that `const_set` may
  write into `Object`: it has no receiver or `self` outside a class or module body (a top-level
  `class Object` body, a `class ::Object` body, a `class_eval`, `module_eval`, `class_exec`, `module_exec`,
  `instance_eval` or `instance_exec` block on `Object` or on a value that is not a constant, and the body
  of a `def` on such a receiver count as outside), or its receiver is `Object` or not a constant
  (`klass.const_set`). A `Struct.new`, `Data.define` or `Class.new` with literal arguments only is still
  kept, as before #575. Any other builder is left as written when that `const_set` may write the
  builder's own name: into `Object`, into the builder's namespace, or into a namespace it cannot name.
  A receiverless `const_set` in a builder block writes into the new class, which may have any name but
  `Object`, so then a builder written into any namespace other than `Object` is left as written
  (`::Row` and `Object::Row` stay kept). A constant with a data literal
  value (`FIELDS = %i[a b].freeze`), a constant that a `class` or `module` statement opens, and a constant
  from another file name the same object on each load, so they do not count (#575). An argument that
  names a constant the file changes or uses in another way than as a builder argument (`FIELDS << :c`)
  counts;
- the builder's receiver is the core class: a file that opens or rebuilds a constant named `Struct`,
  `Class`, `Module` or `Data` (`module Struct` in another body) keeps no builder that calls it. A
  top-level `class Struct`, `class Class`, `class Module` or `class Data`, or a `class ::Struct`, `class ::Class`,
  `class ::Module` or `class ::Data` anywhere, reopens the core class itself and does not count;
- it is not a `Class.new(Parent)` whose `inherited` hook the file can change: when the file defines an
  `inherited` method, or opens the class `Parent` with a body that runs a statement other than a method
  definition (`@children = []`), the child is left as written, because a kept child
  would skip the hook on each load;
- the assignment is a plain `=` of a bare name (`Point = ...`) or of a path (`Billing::Point = ...`) with
  no parent (`::Point = ...`), or a parent that is a constant path or `self`;
- the file assigns that name only once, with any kind of assignment. A kept first assignment would get the
  value of the last one;
- no assignment of that name is in code that can run again, at any depth: a lambda, a block other than the
  block of a `Struct.new`, `Data.define`, `Class.new` or `Module.new` call (or such a block that its own `redo`
  restarts, not a `redo` inside a def, block, lambda or loop in it, other than in a block's or lambda's
  parameter default, a def's receiver, or a `for` collection or index, #643), the condition or body of a
  `while` or `until` loop, the index or body of a `for` loop, or the body and rescue of a
  `begin` or a `rescue` modifier whose own rescue has a `retry` (not its `else` or `ensure`), or the
  parameters or body of a def, not its receiver (#664). Such code can
  run after the load, once on each call, or more than once in one load, and builds a new class each time,
  so a kept class would make each run after the first return the first class (#614). A block that runs
  once while the file loads, such as `tap`, counts too (#622);
- the file names it nowhere else than in `Point.new`, `Point[...]`, `Point::NAME`, a class builder argument
  (`Class.new(Point)`), a superclass (`class Row < Point`), or a `class Point`, `module Point` or
  `class << Point` statement whose body passes the safe list below, anywhere in the file, defs included.
  Any other use could change the class in a way that is not safe to repeat (`Point.freeze`,
  `Point.class_eval`, `Alias = Point`, or `alias_method` in a `class Point` or `class Point::Inner`
  statement). A file keeps none of its constants, because such code can reach the class without its name, when it
  has any of these: a call of `alias_method`, `class_eval`, `class_exec`, `module_eval`, `module_exec`,
  `instance_eval`, `instance_exec`, `define_method`, `const_get`, `include`, `prepend` or `extend` with a
  receiver; a call of `eval`,
  `instance_eval`, `class_eval` or `module_eval` with an argument, with or without a receiver; a `send`,
  `public_send` or `__send__` whose literal method name is one of those, or whose method name is computed
  (anywhere, since it may run `eval`); a `method`, `public_method` or `instance_method` call with a
  receiver whose literal method name is one of those, or one with a computed method name (anywhere; `request.method` with no argument does not count); or a `class << expr` statement with an unsafe body
  whose expression is not a constant or `self`. A kept class would get that change a
  second time: an `alias_method` chain would make the method call itself, a false kill. Names match by their
  last part. This rule reads only the same file. When the block of a kept class runs again and undoes a
  change that another file made to the class, a class or module statement in the block, or the singleton
  class of either (a method it defined or aliased, a visibility it set, or a method it removed), the mutant scores
  `error`, because that change would be lost (#585). A constant that another file assigns again in such a
  class is not checked (#585). When a class statement of
  the same file inherits from a constant that this rule does not keep, every mutant of the file that loads
  scores `error` with `superclass mismatch` (#527, #699). Run such a file with `--no-daemon --strategy redefine` or
  `--test-command`.

When the builder has a block, reload runs that block again on the kept class, so a mutant of a method in it
gets a real verdict. It does that only when the block is safe to run twice: it has no block parameter
(`|k|`, `_1` or `it`), and each statement is a method definition on the class or `self` (not
`def Other.m`) other than a hook Ruby calls while a class body runs (`method_added`, `inherited`, `included` and similar); `attr_reader`, `attr_writer`,
`attr_accessor`, `private`, `public`, `protected`, `private_class_method` or `public_class_method` with
literal or method-definition arguments; a constant assignment whose value is such a builder with literal
arguments only (a builder with a constant argument may name a class the file builds again, so its block
stays as written, and its methods are `unplaceable`, #699) or reads
nothing of the class (no `self`, no call without a receiver, no instance or class variable, and no `new` or class
builder call, so a second run gives the same value); or a `class`, `module` or `class << self`
statement with such a body. Any other statement can read the state the first run left: `alias_method`
renames a method the first run already wrapped, and Ruby runs a module's `included` hook again on each
`include`. So a block with such a statement does not run again, and each method in it is `unplaceable`
under reload (#576). In 744 gems, 303 of 330 such blocks run again. `--strategy redefine` runs these
methods.

Reload also does not place a method that calls `define_callbacks` or `define_model_callbacks` anywhere in
its body (with any receiver), or that calls such a method of the same file by name (with any receiver) or
through `super`, through any chain of such calls (#504). During the mutant load, reload skips a chain that the class already has, with the options the call
gives, so that a concern's callbacks stay. A mutant that changes the names or options in such a method
therefore never reaches Rails. The match is by name and fails closed: the whole method is marked, so its
other lines lose their verdicts under reload too, and so do such a method that only a test calls, a
same-named method in another class of the file, and such a method in a project without ActiveSupport, where
no guard runs. A mutant on a later line of a multi-line statement there stays `no_coverage`, as for the other
causes. Still not marked, so a mutant there can survive unapplied (#530): a method that only computes the
names or options (`define_callbacks :save, **opts`), a call through `send`, `public_send`, `__send__` or
`method`, and a caller in another file. `--strategy redefine` does not run the class body again, and its
verdicts are unchanged. `--test-command` boots the app with the mutant file, so it applies these mutants.

A class body that skips a callback from a concern or a parent under a condition, such as
`skip_callback :save, :before, :stamp, if: :quiet?` or `skip_before_action :check, only: :index`, runs that
skip again on each mutant load. Rails adds the condition to the callback, so a repeat would add it a second
time. During the mutant load, reload drops such a skip when the class, and each subclass that has the
callback, still has the callback it had before the load (#543). A skip of a name with no callback in the
class still reaches Rails, so a typo still raises. When a subclass in the reloaded file adds the callback
again before the skip, Rails runs the skip, and a class that kept its callback gets the condition a second
time (#578). Because the dropped call would not carry a mutant, reload does not place a method that calls
`skip_callback`, `skip_before_action`, `skip_after_action` or `skip_around_action` (any receiver), or such a
method of the same file, when the file calls one of those methods outside every method; nor a method whose
name a skip call that runs at load has in its arguments, such as `quiet_condition` in
`skip_callback :save, :before, :stamp, if: quiet_condition` (a block or a lambda there runs later and is not
counted). A file that runs no such skip while it loads, such as a concern that only defines
`allow_unauthenticated_access`, keeps its verdicts. Still not marked (#578): a skip made through `send`,
`public_send`, `__send__` or `method`, and a method that only a caller in another file runs at load.

Reload also does not place a method that a second load of its file does not define again (#529): a method
inside the value of a constant set with `||=` (`Cell ||= Struct.new(:x) do ... end`), and a method inside
the statements of `unless defined?(Cell)` or `if !defined?(Cell)` (also as a modifier) when those statements
write the constant `Cell` or open `class Cell` or `module Cell`. The first load set the constant, so the
mutant text there never runs. A `||=` inside a `->` lambda that the file stores in a constant, in a file
that names none of its stored lambdas anywhere else (`FACTORY = -> { Cell ||= Struct.new(:x) do ... end }`), in a statement whose value nothing
reads, does not run while the file loads, so its methods reload as usual (#615), when the file's code
outside its stored lambdas calls only `require`, `require_relative`, `attr_*`, a visibility method,
`private_constant`, `freeze` or a class builder, and has no `alias`. Otherwise they stay `unplaceable`. When another file or
boot code called the lambda before the mutant loads, the constant is already set to a truthy value and the
mutated class is never built. The mutant text checks this where it stores the lambda, for each `||=` that
holds the mutant, the inner ones too (#714, #715). A constant with an autoload that has not run counts
as set, and the check does not run that autoload (#714). Such a mutant scores `error`
with a message that names the constant and the lambda and says to run the file with
`--no-daemon --strategy redefine`, or with a `--test-command` that boots the app itself (the run names a flag
it refuses; a `.mutineer.yml` key of the same name can also set it) (#655). `--strategy full_reload` makes the same check, because Rails does not remove a constant
that no file is named after. Like the #585 `error`, it is listed in `no_verdict` and left out of the score.
With a positive `--threshold`, the run exits 3 when more than one mutant has no verdict and they are more
than 10% of the mutants attempted (`Reporter::BROKEN_SHARE_LIMIT`). When no mutant was killed or survived,
one such `error` is enough to exit 3. The check sees the constant only at
the scope of the lambda store, so a `||=` under a `class`, `module` or `class << x` statement in the
lambda, or one whose target has a parent that is not a constant (`m::Cell ||=`), stays `unplaceable`, as
does one in a lambda or block inside the stored lambda (#715), as
does a store under a `rescue` clause, a `rescue` modifier or an `ensure`, which could swallow the check. The nested lambda and block case marks no method in 49,837 Ruby files of installed gems; no Rails app count was measured. Names match by their last part, so `defined?(A::Cell)` matches a write of
`B::Cell`; that fails closed, to a counted `unplaceable`. A guard whose statements do not define the tested
name (`unless defined?(Rails)`) runs again on each load, and its methods reload as usual, as does the
branch that runs once the name is defined. Any other guard is not marked from the text. Reload finds it when
the mutant runs (#712): a mutant that would be `killed` or `survived`, but whose `def` did not run in the
mutant load or in a test, is `unplaceable`. That covers `unless defined?(X)` that defines `X` only through
`require`, `H[:k] ||=` and `x.y ||=`, a `const_defined?` call whose name is not a literal, a method guard such
as `unless method_defined?(:m)` or `respond_to?`, a compound predicate such as `unless defined?(X) && y`, and
`defined?(@x)`. A local variable `||=` runs again on each load, so its methods reload as usual.
`--strategy redefine` runs a method there that it can name. When the `def` runs again but on another object
than the tests use, the mutant can still survive falsely (#699 below, and #779). When Mutineer cannot write
or read the file that records if the `def` ran (it tries the cache folder, then the temp folder), or a test deletes
that file, the verdict stays, and one warning on stderr says how many scored mutants it could not check.
In 48,153 Ruby files of installed gems, outside a method body, 392 method guards hold at most 717
methods and 140 compound predicates hold at most 333 methods (both branches counted). Reload marks only a
method that the mutant load skips, so these are upper bounds. A computed
`const_defined?`, `defined?(@x)` and a local variable `||=` guard no method there. The `require`,
`H[:k] ||=` and `x.y ||=` forms were not counted. Mutineer's `lib/` has none of the counted forms.

One constant shape can still give a false survivor. A constant whose value reload does not keep, such as
`Config = Class.new(base) do ... end` or `Row = Struct.new(*build_fields)`, is built again on each load, so a
subclass, an includer or an instance in another file keeps the old one (#699). Run such a file with
`--no-daemon --strategy redefine` or `--test-command`.

Under `--strategy reload`, ActiveSupport runs a concern's `included` or `prepended` block only when a class first
includes or prepends the concern, so loading the file again does not reach a class that already has it (#256).
For a method directly in the block, Mutineer loads the mutated method into each host that already has it, and a
host that includes the concern later gets it from the reloaded block (#297). Nothing else in the block runs
again. Two methods in one block can therefore get different verdicts. `unplaceable` under reload means the
mutant's method is inside the block of a class statement's superclass call (#492, see above), is inside
a kept builder block that does not run again (#528, #492, see above), is not defined again by a second load (#529, #712, see
above), calls `define_callbacks` (#504, see above), makes or feeds a skip the file runs while it loads
(#543, see above), or is a
hook-block method that is one of these:

- a method in a class, module, `Module.new`, `Struct.new`, `Class.new` or `Data.define` block inside the block;
- a method inside another method, or inside a block that does not build a class (such as `[1].each do`);
- a method with an explicit receiver other than `self` (such as `def base.tag` in `included do |base|`),
  because extracting the definition does not keep a receiver bound inside the hook;
- a hook-block method whose name and first line match another definition in the same file, including a
  collision between an instance and a singleton definition. The check reads all parsed `def`s, even when
  they are not selected as subjects, and explicit `define_method`, `define_singleton_method`, `attr_reader`,
  `attr_writer`, `attr_accessor` and `attr` calls. A positional lambda uses its own source line. When a
  callable body comes through a variable or another expression, the check includes possible block and
  lambda source lines in that file, including stored hook blocks. A matching-name or unknown-name
  indirect creator can therefore conservatively exclude a one-line hook. A dynamic name blocks only those
  possible body lines; a dynamic attribute name or writer flag blocks the attribute creation line.
  Ruby's source location cannot distinguish which definition an existing host has;
- every method in a block that uses `alias` or `alias_method`;
- a method the block itself calls outside a method body (a bare call, `self.name`, `method(:name)`,
  `instance_method(:name)` or `send(:name)`, `public_send` and `__send__` too, also inside a nested block or
  lambda); a symbol such as `before_save :name` is fine;
- every method in a block that passes a name computed at runtime to one of those calls (such as `send(pick)`);
- every method in a block whose `included` or `prepended` call is not a plain statement of the module body, for
  example `x = included do`, a call inside `if`, `unless` or `case`, a module under `unless defined?`, or a call
  inside `class << self`, a method or a block;
- every method in a file with a `return` outside any method or block;
- a method that `module_function` makes a module function.

For an otherwise placeable hook-block method, an `alias` made outside the block keeps the original body and
makes the mutant score `error`. This includes a wrapper that replaces the original name and calls the saved
alias, even when no host keeps the original at its current name. The methods listed as `unplaceable` above
keep that verdict and are not run. A live `Method` or `UnboundMethod` for the original definition also makes
an otherwise placeable mutant score `error`: a wrapper can keep and call that handle after the method was
redefined. A discarded reflection result does not trigger this error. `--test-command` runs every kind.
`ran_at_load` (schema `1.7`) means the mutant's
line ran while the app booted or its class loaded (for example a class body that calls the method to build a constant). Neither strategy re-runs that load in full, so a survivor there, or a line that ran
only at load, gets this status instead of `survived` or `no_coverage`, under both strategies (`reload` runs the
file's class body again, but not an initializer or another file's code); run `--test-command` to verify these.
A one-line or endless `def` keeps its body on the `def` line, which counts when the method is defined, so its method call
count at load is used instead. A block on that `def` line is not classified from the line (#669).
A `define_method` or `define_singleton_method` whose line ran at load counts too, including the block that call
stores (#435). `each` with an empty array can count the line without running
its block. When that `each` shares the line with `define_method`, the call can still be `ran_at_load` (#588).
Code that runs only sometimes, such as the body of `x if c`, does not (#589).
A mutant that replaces a whole conditional statement that ran at load, such as removing all of `x if c`, follows the rule above like any other statement, under both strategies (#589).
A mutant inside a conditional branch of a method that ran at load, such as `x` in `x if c`, still does not (#589).

Each `ran_at_load[]` entry also has `tested` (boolean, new in schema `2.0`, #286). It is `true` when the run scored
the mutant `survived` with its tests and a load rule then moved it: the line rule above, or the block rule of #493
below. Such a mutant can be a missing test or a kill that this run cannot see. It is `false` when no test was
selected for the line, so the mutant never ran. `summary.ran_at_load_tested` counts the `true` entries. To get a
verdict, run the load again with the mutant in place. `--test-command` does that for every case: for the file, or
with `--only Class#method` for one method. It refuses a boot file (`--rails`, `--boot`, or a `rails:` or `boot:` key in
`.mutineer.yml`), because the test command boots the app itself, and it refuses `--strategy redefine`. Three coverage-guided runs can kill such a mutant: `--strategy reload` with no boot file, when the
class body of the mutated file made the call. In such a run, a conventionally paired test and any test that a `tests:` map entry adds judge a line that runs only at load (#467); when no conventionally paired test is in the run, every selected test keeps the line. Map the test that checks the value. The second run is `--daemon` with eager load off, when another class made the call
after the mutant loaded. The third is a Rails Minitest daemon run on MRI Ruby 3.2 or later with `--strategy full_reload`, when another class made the call: it builds that class again with the mutant in place. A mutant that a test still exercises after that rebuild can be `survived` or `killed`. A mutant that no test exercises after the reload stays `ran_at_load`, so only `--test-command` confirms a
survivor of that kind.

After 1.9.0, an in-process or `--daemon` run also gives this status to a survivor in another block or lambda literal
(#493). Two conditions apply: the call that holds the block ran at load, and the mutated expression did not return
during a test. A class macro stores such a block when the class that calls it loads. That class keeps the original
block, so its tests do not run the mutant. Mutineer adds a probe to such a mutant. The probe counts when the mutated
expression returns during a test. A raise inside the expression does not count. A run while the mutant loads, before
the tests start, does not count. When the probe counted, the survivor stays `survived`: an `each` block that a test
ran is still scored. A kill, an error and a timeout stay what they are. When each scored mutant of a run moves, the
score is `null`. `--threshold` passes a `null` score when no mutant broke. The rule has these limits:

- A mutated expression in such a block that no test reaches, on a line that tests cover, is `ran_at_load`. In
  1.9.0 it was `survived`, unless its own line ran at load. The cases are a block that no test runs, a branch in the
  block that no test takes, and the right side of `&&` or `||` that no test reaches. Each such mutant has
  `tested: true` (#588).
- A mutant whose expression raises or throws in each test that reaches it is `ran_at_load` when the code rescues or
  catches it and the tests pass. Each such mutant has `tested: true` (#588).
- A test can run a new copy of the block and check the result of the old copy. The probe counts, so that mutant
  stays `survived`, and it can be a false survivor (#589, #669).
- The probe writes its file with `IO.sysopen`. A test that replaces it, or replaces the file system (FakeFS), stops the
  probe. The probe ignores any error from that write, so the test sees no change. A survivor that this test ran is then
  `ran_at_load` (#507).
- An expression that passes control to a block, which leaves early (`break`, or `first` on an `enum_for`), does not
  return. A survivor that such a test ran is then `ran_at_load` (#507).
- A line such as `if c then call { ... } end`, `elsif c then call { ... }` or `when 1 then call { ... }` counts when
  the condition is checked. So the rule can apply when that call did not run at load (#507).
- The rule leaves these mutants with the status they had in 1.9.0. Four kinds are in #507. The first is a
  mutant whose expression cannot hold the probe inside the block. The second is a mutant whose probe cannot speak or is not placed: the probed
  expression holds `next`, `break`, `return`, `redo`, `retry` or a call of `raise`, `fail`, `throw`, `exit`,
  `exit!` or `abort`, or the expression is in the operand of `defined?`. The third is a block whose call is the body of a modifier
  (`validate { ... } if strict`) or of `&.`. The fourth is a `def` that reload places from a concern's `included` or
  `prepended` block. The other kinds are a mutant whose tests are the tests of another line of its statement
  (#254, #289), and a block in a one-line or endless `def` (#669).
- An in-process `redefine` run with a boot file loads the class of each method in the sources before the mutants,
  also with `--only` (1.11.0, #596). A class that only calls the macro and defines no method still loads after
  the mutant. When the macro and
  the class that calls it are both sources, a mutant that only the stored block runs is `ran_at_load` there.
  `--daemon` with lazy loading can kill it, and so can a daemon run with `--strategy full_reload` (#507). The same in-process `redefine` run with a boot file also loads
  each source file that the boot file left unloaded, after the boot file (#742). A source that raises while it loads
  stays unloaded, and its mutants report `error` with that load failure in `details`.

Several mutants can share a line, so `operator` and `token` name the change and `id` identifies the mutant.
The `id` is the value that `.mutineer.yml` `ignore:` takes. Before schema `1.6` these entries were
`{ subject, file, line }`.

### `no_verdict[]` (array of object)

Every mutant that was attempted and produced no verdict:
`{ subject, file, line, operator, token, id, status, details, diff, seconds }`.
`seconds` is as in `survivors[]` (additive key, schema `1.11`, #495).
`diff` is the same text a `survivors[]` entry gives for that mutant, and `diff_encoding` is present
under the same rule, so a consumer can run an errored, timed-out or uncapturable mutant again itself.
`diff_base64` is there under the same rule (see the recipe in the `survivors[]` `diff` row). `diff` is `null` on an entry with no mutation (see below), and `diff_encoding` and `diff_base64` are then absent. Additive key (schema `1.11`, #526).
`status` is `"error"`, `"timeout"` or `"uncapturable"`, and its length equals `summary.no_verdict`.
Filter on `status` `"error"` for the errored mutants: their count equals `summary.errored`.
`operator` and `token` name the change, as in `no_coverage[]` (additive keys, schema `1.10`, #388).

`details` carries the cause where there is one. For `"error"` that is the failure. For
`"timeout"` and `"uncapturable"` it is `null`, because the status is the whole story.

In coverage-guided runs, both in-process strategies and `--daemon` can use a reach probe for a mutant
on a later line of a statement (#345) or in a block whose call ran at load (#493). `--test-command` uses no
reach probe. The parent reports `"error"` for either of these probe failures (#781).

- If Mutineer cannot create the probe file before the fork or daemon request, `details` starts with
  `could not create the reach probe in the cache folder` and `seconds` is `null`.
- If the parent cannot check the file for a survivor whose verdict needs it, `details` starts with
  `could not check the reach probe in the cache folder`. The mutant keeps its run time. A kill needs no
  check. A stored-block survivor needs the check only when its probe is conclusive.

When the mutant's child raised (under `reload`, `redefine` or the daemon), `details` is one line:
`Class: first non-blank line of the message`, or the class alone when the message is blank, at
most 500 characters (a longer line is cut and ends in `...`). Example:
`"ArgumentError: enum declared twice"` (schema `1.10`, #388). A Minitest or RSpec database connection or
lock error gives `a test failed with a database error: Class: message`. An RSpec error outside
examples gives
`RSpec reported an error outside its examples, for example a spec file that raised while it loaded`.
Under `--daemon`, a `LoadError: cannot load such file` line gets a note after it when you set
`RUBYLIB`, or a `RUBYOPT` with `-I`, because the daemon does not pass them to the app (#491). The 500-character limit caps the
cause line only, so with the note `details` can be longer. The note names the variable, never its value,
and points to the `load_path` setting and the `-I DIR` flag that put a directory on the daemon's `$LOAD_PATH`.
A `--matrix` early end after a serial database error gives
`a test failed with a database error, then the child ended before the suite finished`
(schema `1.10`, #417). Other errors keep their fixed text, such as
`child exited with status 2`, `daemon verdict: error` or `worker crashed: Class: message`.
A daemon that died or did not reply in time gives `daemon crashed` or `daemon stopped answering`
(schema `1.10`, #388). A `--test-command` error adds the command's last non-blank output line:
`<reason>; last output line: <line>`. That line is redacted and cut at 500 characters (#480).
The HTML report lists each errored mutant with its `details`, and so does the human report under
`--verbose` (#480).

`details` is redacted. Redaction replaces the password of `DATABASE_URL` from the environment and from
these dotenv files: `.env`, `.env.local`, `.env.development`, `.env.development.local`, `.env.test`,
and `.env.test.local`. A double-quoted value may span lines. A backslash before `$` is a literal
dollar. An invalid byte does not stop that read. A Ruby process that `--test-command` starts
hides a password that process assigns itself. It also replaces the password in any
`scheme://user:password@host` URL.
A one-character password, a password equal to the username, the host, or the database name, and a
common word such as `password` or `test` stay visible outside a URL and outside a `password=` parameter.
Any other form longer than one character is hidden only as a whole token, with no ASCII letter, digit,
or underscore touching either edge, when it has at most three characters or is made only of ASCII
letters, digits, and underscores. A longer form that contains another character is hidden wherever it
appears. A password from another setting stays visible. An exception message can hold
other secrets too, so treat the report like a log. A message
can also hold an object address or a temporary file name, so `details` of an errored mutant can differ
between two runs with the same verdicts.

A probe creation error keeps the mutant's subject, location, `id` and `diff` (#781). When a result has
neither a subject nor a mutation, `subject`, `file`, `line`, `operator`, `token` and `diff` are `null`.
The entry still counts toward `summary.no_verdict`. A missing `id` is `null`, so `id` is not a reliable
join key here, unlike in `survivors[]` and `ignored[]`.

Uncapturable mutants appear both here and in `uncapturable[]`, which stays for consumers that already
read it.

Read this array when the score looks better than you expect: these mutants are excluded from the score's
denominator, so a broken harness raises the score rather than lowering it. That is why `--threshold`
gates on completeness as well (see Exit codes).

### `ignored[]` (array of object)

Suppressed (equivalent) mutants, so you can audit what's silenced: `{ subject, file, line, operator, token, id }`. `reason` (string) is present only when the user wrote one, on an inline `# mutineer:disable-line ... -- reason` marker or on an `ignore:` mapping. Added in schema `1.8`. Under `--since`, only those on changed lines. `copies` (schema `1.10`, #374) lists ids dropped as repeats of this mutant. An `ignore:` entry for one of those ids matches no row on its own. It is not a dead entry: removing it brings the edit back, because an entry ignores only its own copy.

### `timing` (object)

Wall-clock seconds of the run and its phases, each rounded to 3 decimals. Additive key (schema `1.11`, #495).
The values change from run to run, so two reports of the same run differ here.
`timing` is `null` only when a program calls the reporter without timing; the CLI always fills it.
A phase the run did not have is `null`, never `0.0`.

| Key | Type | Meaning |
|-----|------|---------|
| `total_seconds` | float | From the start of the run step, after the options, the `--test` files and the `--baseline` file are checked, to just before the report is rendered. The unpaired-source count, job collection, the `--since` scope and the baseline diff are inside it. It leaves out Ruby and gem load, those checks, and rendering and writing the report, so it is less than a shell `time` of the same command. |
| `boot_seconds` | float \| null | Loading the app before any test: the boot file or the sources, then `require:` files. With `--daemon`, every daemon boot at the start of the run, the worker daemons and the copy of the worker databases included; a daemon restart after a crash counts in that mutant's `seconds` instead. `null` with `--test-command`, where each command boots the app itself. |
| `coverage_seconds` | float \| null | Building the coverage map, minus `clean_check_seconds`. On a cache miss each test file runs alone here, and that run is also its clean check. `null` with `--test-command`. |
| `clean_check_seconds` | float \| null | The separate clean checks of the unmutated suite: each covering test alone on a cache hit or with `--coverage-from`, then the covering tests together. With `--test-command`, the clean run of the command. `null` when no such check ran a test, for example a cache miss with one covering test file, and with `--daemon` when the daemon's coverage build fails and no check of every `--test` file ran after it. That check counts here: the daemon's own check after a failed build (#729), and the check before any mutant when the daemon fails to boot with an error or dies during the build (#733), or when no test recorded coverage and a capture failed (#758). In the last case the value also holds the checks the build ran. So this value and `coverage_seconds` shift between a cold and a warm cache. |
| `mutants_seconds` | float \| null | Running the mutants, across all workers. `null` when no mutant was scheduled. |

The phases do not add up to `total_seconds`: the unpaired-source count, job collection, the `--since` scope and the baseline diff count only in the total.
`--threshold` and `--baseline` do not read `timing`.

### `per_source[]` (array of object)

Per-file roll-up: `{ file, total, killed, survived, no_coverage, score }` (`score` is `float | null` as above).
`total` counts classified results for that file. A `--fail-fast` report is partial:
unscheduled candidates are omitted from these counts and from the top-level totals.

### `unpaired_sources[]` (array of object)

Each source pairing skipped. Sorted by `file`.

| Key | Type | Meaning |
| --- | --- | --- |
| `file` | string | The source path, as the run stored it. |
| `mutants` | int \| null | Scheduled mutants in that file. `null` when the count failed. `0` can mean no mutant, or no changed line under `--since`. |

The human report shows `unpaired_mutants / (total - ignored + unpaired_mutants)`.
Ignored rows are not in that denominator.
`--fail-fast` omits the percentage.
A run with no result rows does not put these mutants in the unrun-share warning.

### `unmutated_subjects[]` (array of object)

The array is `null` when `summary.unmutated_subjects` is `null`. Otherwise each entry is `{ subject, file, line }`: a method the selected operators gave no mutant, and the line of its
`def`. `subject` and `file` read as in `survivors[]`. An empty method is listed too. The list is made before
`# mutineer:disable-line` and `ignore:` apply, so a method whose mutants are all ignored is not listed. A method
whose candidates were all declined is listed, and `summary.declined` counts those candidates. `--only` narrows
the list; `--since` keeps methods whose `def` range intersects a changed line (#420). Without `--test`, a real
run skips a source with no paired test, so its methods are not listed (#381); a dry run does not skip such
sources, so its count can be larger. Additive key (schema `1.10`, #386). `mutineer run --dry-run --verbose`
prints the same list as `no mutants:` lines.

### `matrix` (object, only with `--matrix`)

Which tests kill which mutants. With `--matrix`, each mutant's covering files determine which tests to
run. A complete row names every test that killed the mutant. Coverage is per file, and a test that never runs
the mutated line cannot kill the mutant. Added in schema `1.5` and absent without the flag. The block never
changes `summary`, the score or the exit code.

A test has a `file` (relative to the project root: the file that defines the test), a `name`
(`CalculatorTest#test_add` under Minitest, the example's full description under RSpec) and an `id`. The `id`
tells apart tests that share a file and name: under RSpec it is the example id
(`./spec/calc_spec.rb[1:2]`; `--matrix` needs RSpec 3.3 or later, and an older RSpec leaves every row
incomplete), and under Minitest it equals `name`. A test of an anonymous Minitest class is named
`(anonymous)#test_x`, and its `id` adds the line of the method (`(anonymous)#test_x@7`).
A test is identified by its `file` and `id`. An example without a description of its own is worded from its
matcher, so its `name` can change with the mutant; the report keeps the name the first mutant gave it.

| Key | Type | Meaning |
|-----|------|---------|
| `complete` | bool | True when every row is complete. When false, a test in `blind[]` may have killed a mutant whose row is incomplete. |
| `tests[]` | array | Every test that ran against at least one mutant: `{ file, name, id, kills }`, sorted by `file`, `name`, then `id`. `kills` counts the mutants the test killed. Rows refer to a test by its index here. |
| `mutants[]` | array | Each row has the form `{ subject, file, line, operator, id, status, killed_by, ran, complete }`, sorted by `(file, line, operator, id)`. `killed_by` holds indexes into `tests[]`, and `ran` counts the tests that ran against the mutant. No-coverage, uncapturable, unplaceable, skipped and ignored mutants have no row: they never ran, or they ran and have no verdict (a `no_coverage` or `unplaceable` found after the run, #254, #712). A `ran_at_load` mutant has a row when it ran (a survivor reclassified after the run), and none when it was classified before. |
| `blind[]` | array | `{ file, name, id }`: tests that ran in at least one complete row and killed no mutant in any row. |
| `redundant[]` | array | `{ file, name, id }`: tests that killed at least one mutant, where each mutant they killed has another killer. |

If the parent cannot create a reach probe file, the row has `status: "error"`, `ran: 0`, `killed_by: []`
and `complete: false` (#781). If the parent cannot check the file after the tests, the status is also
`"error"`, but the row keeps the test count and `complete` can be `true`.

A row is complete (`complete: true`) only when the mutant's whole covering set ran and the suite returned
normally before the per-mutant timeout, every line the child sent was read and arrived in order, and the row
agrees with the verdict: a killed mutant names a killer and a survivor names none. Under Minitest the
recorder also counts: it must have seen every test its classes run, so an `Interrupt` that Minitest caught and
returned from leaves the row incomplete; under RSpec, every planned example must have reported, so a run that
RSpec stopped early does too. A test that exits the process, a crash, the timeout, a failed write to the
channel, or a test framework Mutineer could not hook each leave the row incomplete too. A row whose lines
arrived out of order names no tests (`killed_by` and `ran` are empty).

`status` is the verdict a run without `--matrix` gives. After the first failing test, that run skips every
later test, test class and example group, so an exit, a crash or the timeout in one of those leaves the status
`"killed"` for an ordinary test failure, or `"error"` for a Minitest or RSpec database connection or lock failure.
A database failure is not a killer and leaves the row incomplete, even when an earlier assertion
already killed the mutant. It still runs the code around the failing test (the rest of its Minitest class `run` wrapper, the
`after(:all)` hooks of its RSpec groups) and the suite's own cleanup (RSpec `after(:suite)`), so an end there
keeps the exit status (or `"timeout"`). A failure in the tests of a Minitest `parallelize_me!` class keeps it
too: those run after every serial class and cannot be stopped once queued, while a failure in a serial class
still stops the run, even in a suite that also has a parallel class. The database-error choice among those
queued tests follows the queue order, not the order the threads finish (#347).

Each redundant test is judged on its own. Two redundant tests can be the only killers of one mutant, so
delete them one at a time and re-run after each. Every answer covers this run's mutants only. To get the
answers for several runs over different sources, merge their reports (see "Merged kill matrix" below).

### `baseline` (object, only with `--baseline`)

The delta versus the prior `--format json` report, matched by `id`. A merged kill matrix (see below) is refused with exit 2: it lists no survivors. A dropped repeat of an edit names the same mutant: a stored survivor also matches through an id in its own `copies` list, and through an id that this run lists in `copies` on a current mutant (#566). Such a link counts only when the stored `diff` equals the current one, its `@@` line included, so a line shift above the edit reads as a new survivor. A baseline whose `summary.id_format` is not `3` exits 2 (2.0, #508):

| Key | Type | Meaning |
|-----|------|---------|
| `regressed` | bool | True if there are new survivors OR, on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists, a score drop. **Drives exit 1.** An incomplete run exits 3; read `incomplete`. A run that is both exits 3. |
| `incomplete` | bool | True when the run fails the completeness rule: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. It is the no-verdict rule only: a run that is partial by design (`--only`) is not incomplete for that reason. **Drives exit 3** under `--baseline`, without `--threshold`. New in schema `2.0`. |
| `score_before` | float \| null | Baseline score. |
| `score_after` | float \| null | This run's score. |
| `score_dropped` | bool | True when the exact score fell by more than epsilon. The exact score is `killed / (killed + survived)` from the counts of both reports. `score_before` and `score_after` are rounded to one decimal, so `score_dropped` can be true when they are equal. A stored report with no integer `summary.killed` and `summary.survived` is compared on its rounded `summary.score`. |
| `score_comparable` | bool | True when the two scores share a denominator: neither side was diff-scoped, the run was not narrowed by `--only`, and both scores are non-null. False means the score-drop check was skipped: do not render the scores as a comparison. Also false when this run uses other operators than the baseline run, or does not select a source file of the baseline run that still exists (#651); `selection_gap` gives the cause. A baseline without `summary.sources` and `summary.operators` gets no such check. It stays true when one of the two runs used `--test-command` and the other did not (#815), or when the runs used other test files (#816). Changed in `2.0`: false under `--only` (#570). |
| `selection_gap` | string \| null | Why the score-drop check was skipped for this run's selection: the two operator lists, or the number of baseline source files that this run does not select, with the first path. A project file that no longer exists does not count, and a file with no paired test (`unpaired_sources`) does not. A file outside the project that this run does not select always does. `null` in each other case, also under `--since` and `--only`. A missing score does not clear it. New in schema `2.0` (#651). |
| `new_survivors[]` | array | Survivors present now but absent in the baseline under each of their ids (`id` and `copies`): `{ subject, file, line, operator, token, id }`. |
| `fixed_survivors[]` | array | Baseline survivors that this run killed or ignored, or that it no longer has within the selected source/operator scope: `{ subject, file, line, operator, id }`. A source file actually removed from this project counts as removed; an existing file omitted from the selected sources does not. A known matching kill or ignore counts as fixed even if the stored file/operator metadata differs. Under `--only`, only known kills and ignores count; absent ids were not verified. Empty when this run has no results, or under a diff-scoped side: an out-of-scope survivor was never re-tested, so absence does not mean fixed. Changed in `2.0`: a baseline survivor without a decision this run is no longer listed here (see `unverified_survivors`). |
| `unverified_survivors[]` | array | Baseline survivors whose result this run is not `killed`, `survived` or `ignored` (for example `error`, `timeout`, `ran_at_load` or `no_coverage`): `{ subject, file, line, operator, id, status }`. `status` is the current result status: one of `error`, `timeout`, `uncapturable`, `ran_at_load`, `no_coverage`, `unplaceable` or `skipped`. A stored id omitted by `--only`, source selection, operator selection, or an empty unscoped run uses `not_run`. An absent stored id whose `file` is outside the project root and does not exist on this machine (a baseline written in another checkout) uses `foreign_path`: this run cannot check it, so write a new baseline from this checkout (#343; the limit is tracked in #567). Only a stored path outside the project root gets it, which the current CLI writes only for a source outside the root. `not_run` and `foreign_path` are baseline-only labels, not mutant Result statuses; they add nothing to aggregate counts or the completeness gate. These survivors are not fixed and do not set `regressed`. Current undecided results are included under a diff-scoped side too; omitted ids under `--since` remain absent from the list. New in schema `2.0`. |

`--baseline` with `fail_fast` on exits 2 before the run: a fail-fast run stops at the first survivor and can miss a new one (#570). A report that a `--fail-fast` or `--only` run wrote exits 2 as a baseline (`summary.partial`, #652).

## Exit codes

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | No gate failed and no run failure. Score ≥ threshold (or no gate) **and** no baseline regression, **and** no incomplete run under an active `--threshold` or `--baseline` gate. With no gate, an incomplete run exits 0 and warns on stderr. |
| `1` | The tests are too weak: score below `--threshold`, OR a `--baseline` regression (a new survivor, or a score drop on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists). Also: `mutineer migrate` left an `ignore:` entry it could not map. |
| `2` | Usage or config error, including a mistyped flag, a bad path that Mutineer finds before the run starts, a missing `--boot` or `require:` file that the run needs, an unreadable baseline, one whose `summary.id_format` is not 3, or one that a `--since`, `--only` or fail-fast run wrote, a `mutineer triage` report whose `summary.id_format` is not 3, `--baseline` with `--fail-fast` or `fail_fast: true`, an unknown operator or config key in `.mutineer.yml`, a bad `ignore:` value or entry, or a config file that is not a YAML mapping. |
| `3` | The run is not trustworthy: a red unmutated suite, a source it cannot read, a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them), a daemon or worker database failure, a `--capture-only` run that cannot build or save its map, another run that owns the files, a failure to filter stdout and stderr, a system or argument error in the middle of a run (such as a report folder that is gone or a `--test-command` program that cannot be started), an unexpected error, an empty run without `--allow-empty` (a `--since` run whose sources hold mutants but whose changes hold none passes), or an incomplete run under `--threshold` or `--baseline`: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Also: `mutineer migrate` could not read a source. |
<!-- /contract:exit-codes -->

Under a positive `--threshold`, or under `--baseline`, a run is gated on being complete as well as on its score. Mutants with no
verdict are excluded from the score's denominator, so a broken harness inflates the score instead of
lowering it. Past 10% of attempted mutants — and never for a single one, however small the run — the
score is treated as covering too little of the run to gate on. The floor applies only when there *is* a
score: a run where nothing could be scored at all fails on a single broken mutant, because there is no
score to weigh it against. Read `no_verdict[]` to see what failed.
A run where *nothing* was scored and something broke also exits 3.

`--threshold` and `--baseline` are independent gates (the highest code wins: 3 beats 1); usage errors (2)
exit before the run. Exit 2 means "you invoked me wrong". Exit 3 means the run did not complete, so it
says nothing about the tests. Exit 1 covers two situations, tests too weak or a baseline regression,
which the exit code alone does not tell apart. Tell them apart from the JSON: check `baseline.regressed`, and compare the exact score against your
threshold. When `summary.killed + summary.survived > 0`, check
`summary.killed * 100 >= threshold * (summary.killed + summary.survived)`, with decimal or rational
arithmetic for a fractional threshold (`summary.score` is rounded, and the gate does not use it).

An incomplete run under a gate exits 3, not 1, also when its score is too low or its baseline regressed.
`baseline.incomplete` names that cause. Without a baseline, the run is incomplete when `summary.no_verdict` is
above 0 and `summary.score` is `null`, or when `summary.no_verdict` is above 1 and above 10% of `summary.attempted`.
Such a run is worth a retry: do not blame the tests.

## Dry-run JSON (`--dry-run --format json`)

Additive (schema `1.10`, #362). The dry-run document reports schema `2.0`; it gained no key in `1.11`, `1.12`, `1.13`, `1.14` or `2.0`. It has no `callback_growth`.
`mutineer run … --dry-run --format json` prints a candidate list
instead of the human breakdown. `--output` writes that document the same way a completed run's
report does. `--format html` under `--dry-run` stays human and warns that the format is unused.

```jsonc
{
  "schema_version": "2.0",
  "summary": {
    "id_format": 3,
    "total": 0,
    "skipped_invalid": 0,
    "ignored": 0,
    "unmatched_ignores": [],
    "dropped": 0,
    "declined": 0,
    "declined_by_operator": {},
    "by_operator": { /* operator name => valid candidate count */ }
  },
  "mutants": [ /* { subject, file, line, operator, token, id }, sorted like killed[] */ ]
}
```

`mutants[].id` values match a later real run of the same sources, operators, and ignore rules
(both paths use `JobPlan.collect_jobs`). `summary.id_format` is `3`, the same marker a completed
report carries, so a consumer that joins by id does not treat a missing key as the old format.
`summary.total` equals `mutants.length`.
`summary.unmatched_ignores` is the same list a completed run records (#377): ids that matched no mutant in these sources and operators. Under `--only` it holds only old-format ids that hit a mutant of the run.

`summary.dropped` (schema `1.10`, #374) counts repeats of a kept mutant, as in a finished report.
`mutants[].copies` lists the ids for a candidate this document prints. The count also includes a
repeat of an ignored mutant, which has no row here. A finished run lists that id on `ignored[].copies`.
A candidate that did not re-parse has no row, and its repeats are not in the count.

## Merged kill matrix (`mutineer matrix merge`)

Added in Mutineer 1.12.0 as schema `1.13` (#690). In 2.0 the merged document reports `2.0`. `mutineer matrix merge REPORT.json...` reads the `--format json` reports of
`--matrix` runs over different sources, such as CI jobs that each mutate part of the project, and prints
one document on stdout. It writes no file.

```jsonc
{
  "schema_version": "2.0",
  "merged_matrix": true,
  "summary": { "id_format": 3 },
  "matrix": { /* complete, tests[], mutants[], blind[], redundant[], as in `matrix` above */ }
}
```

These four keys are the whole document. `merged_matrix` is `true` only in a merged document. `summary`
holds only `id_format`: the document has no run totals, no score and no survivor lists, so read those in each
run's own report.

`matrix` has the keys, sort orders and meanings of a run's `matrix` block, over the mutants of every
report. It gives the tests, kill counts, killers, `blind[]`, `redundant[]` and `complete` that one
`--matrix` run over all those mutants would give:

- `tests[]` lists each test once, by `file` and `id`. When the reports name one test differently (an RSpec
  example worded from its matcher, say), the merge keeps the name that sorts first.
- `mutants[]` holds every report's rows. `killed_by` holds indexes into the merged `tests[]`, and `kills`
  and `redundant[]` are worked out again from those rows. A test that is redundant in one report can be the
  only killer of a mutant in another, and then it is not redundant.
- `blind[]` lists the tests that are blind in at least one report and kill no mutant in any report.
- `complete` is `true` only when every row is complete. Kills in an incomplete row still count.

For the same reports, the output is the same bytes in any argument order.

The reports must come from runs of the same code and the same tests. A report does not record its commit,
so Mutineer cannot check this yet ([#732](https://github.com/davidteren/mutineer/issues/732)): merging
reports from different code gives a matrix that matches no run.

A report whose matrix has no rows comes from a run in which no mutant ran, such as a `--since` run whose
diff touches none of its sources. A run writes such a matrix with empty lists and `complete` set to `true`.
It adds nothing: the output is the same bytes as without it. Merging only such reports gives that same
empty matrix.

`matrix merge` exits 0 on success. It exits 2, writes nothing on stdout, and names the problem when:

- no report is given, or a report is missing, cannot be read or is not JSON.
- a mutant `id` is in two reports, or twice in one. The message names the id and the two files, or the
  one file that lists it twice.
- a report has no `matrix` block (run it with `--matrix --format json`).
- a report is itself a merged document. Merge the reports it came from instead.
- a report's `schema_version` is not `2.x`, or its `summary.id_format` is not `3`. A report from Mutineer 1.x
  is refused: run that job again with 2.x.
- a report's matrix is malformed: a field has the wrong type, a `killed_by` index is outside `tests[]` or
  names one killer twice, a test is listed twice in `tests[]`, or a `blind[]` or `redundant[]` entry is not
  in `tests[]`.
- a report's matrix does not follow from its rows: `complete` is `true` while a row is incomplete, or
  `false` while no row is, or `tests[]` lists a test although `mutants[]` has no rows.

`--baseline` and `mutineer triage` refuse a merged document with exit 2: it lists no survivors.
