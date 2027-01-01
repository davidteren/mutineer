# Mutineer for AI agents & CI pipelines

Line coverage shows which code ran. Mutation testing checks whether tests catch
a change to that code. Use Mutineer to give an AI coding agent concrete test gaps
to review, or to check test quality in CI.

Mutineer provides [JSON reports](./json-schema.md), exit codes, checks on changed
lines (`--since`), a minimum score (`--threshold`), and comparison with a saved
report (`--baseline`). This guide shows how to use them with agents and CI.

## The agent inner loop

An agent can use surviving mutants to find tests that need work. Review each
change against the intended behaviour before asking the agent to add a test:

1. Edit code and tests on a branch. Fetch `origin/main` before using it below.
2. Run Mutineer on the diff, as JSON:

   ```sh
   mutineer run app/ --since origin/main --threshold 90 --format json --output .mutineer/run.json
   ```

3. Parse `survivors[]`. Each entry carries a ready-made `diff` and an `id`. Unrelated edits can preserve the id; file moves, renames, project-root changes, and changes to repeated-name or repeated-mutation order can change it. See [Mutant ids](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids). For each survivor, feed
   the agent a prompt like:

   > This change to `{subject}` (`{file}:{line}`) was **not** caught by any test:
   > ```diff
   > {diff}
   > ```
   > Write or strengthen a test so it fails under this change.

4. Re-run. Accept the result only when this run exits `0`, `summary.score` is not `null`,
   and `summary.score >= 90`. If every scored mutant must be killed, also require `summary.survived == 0`.
   Mutineer 1.7.0 and earlier gate on the rounded score, so a run just below the threshold can
   still exit `0`. On those versions, also require
   `summary.killed * 100 >= 90 * (summary.killed + summary.survived)`.

Keep `fail_fast` disabled (the default). If the active `.mutineer.yml` sets it to
`true`, temporarily change that value to `false` for the loop. Restore the original
value when the loop ends, before committing. A fail-fast run is partial,
and its score and exit code do not cover the full scope.

```yaml
# .mutineer.yml, during the loop
fail_fast: false
```

Or turn it off for one run without editing the file:

```sh
mutineer run lib --no-fail-fast
```

Zero survivors alone is not success: an empty or fully suppressed scope, or a run
with no usable verdicts, also has zero survivors. If the score is null, stop and
report “no score”. Check `no_coverage[]` for test gaps and `no_verdict[]` for
harness failures, and fix them before starting a new run. Also check `summary.unpaired_mutants` (Mutineer 1.9.0 or later). Above 0, a source with no paired test was skipped. Its mutants are not in the score or in `no_verdict[]`, so they cannot fail `--threshold`. They count in the unrun-share warning on stderr, except under `--fail-fast`. `unpaired_sources[]` names each skipped source. Add a test for each entry whose `mutants` is above 0, then run again. `--test` replaces pairing, so if you pass it, list every test file, the new ones included. Under `--since`, an entry with `mutants` 0 has no mutant on a changed line. Also look for an entry whose `mutants` is `null`. That count failed, and `summary.unpaired_mutants` leaves it out. Report that run as incomplete. Do not accept it. Also check `summary.ran_at_load_tested` (Mutineer 2.0 or later). Above 0, that many mutants survived their tests and are not in the score. Each one has `tested: true` in `ran_at_load[]`. Check each one before you write a test: run its method with `--test-command` and `--only Class#method`. `--test-command` refuses a boot file (`--rails`, `--boot`, or a `rails:` or `boot:` key in `.mutineer.yml`) and `--strategy redefine`, so leave those out of that run. Add a test only if the mutant survives there. In 2.0 and later, all `ran_at_load` mutants count in the unrun-share warning on stderr. A
positive threshold fails when nothing can be scored and something broke, or when
more than one mutant has no verdict and they exceed 10% of those attempted; it
does not require zero errors. Keep the threshold in the command equal to your target.

An empty run (`summary.total` is 0) exits 3 and says why on stderr, unless `--allow-empty` is set. Treat it as "no score". Pass `--allow-empty` only when an empty run is expected. A `--since` run whose changes hold no mutable code says "nothing to test in the changes since REF" and exits 0; that is a valid success. A `--since` run whose changed code is only in sources with no paired test exits 3. Warnings that start with `mutineer:` or `[mutineer]` also go to stderr: the empty-run message, "did you mean" hints, the old-format ignore id warning, the count of errored mutants, and a notice that a `PARALLEL_WORKERS` value you set was replaced with 1.

Progress lines go to **stderr**; do not merge streams (`2>&1`) when parsing JSON from
stdout — prefer `--output FILE` and read the file.

`--since` limits each run to changed lines. Review equivalent mutants as described
in **Avoiding infinite loops** below.

## CI gate: fail a PR only when it makes things worse

Save a full JSON report from the default branch as a baseline. Compare pull
requests with that report to catch new survivors while you improve existing tests.
For this workflow, leave `baseline:` and `only:` unset in `.mutineer.yml`.
Pass the baseline only in the pull request command or Action input. This keeps
refreshes independent of the old report and prevents a hidden subject filter.
Keep the source, test, and operator settings the same in both runs.
The examples use `app/` and the default cache directory, `.mutineer`. Use the
same sources, explicit test files, and operators as your CI gate. If `cache_dir`
is different, replace `.mutineer` in every example path with that directory:

```sh
# On main, write a candidate without replacing the saved baseline:
mutineer run app/ --no-since --no-fail-fast --format json --output .mutineer/baseline-candidate.json
```

Use a separate output path to preserve the saved report for review. An output
path that names a baseline being compared exits `2` before a real run.

Keep the saved baseline if the command exits `1`, `2`, or `3`. Before replacing it,
require exit `0`, a non-null `summary.score`, and no `no_verdict[]` entries.
Confirm the full intended scope ran, with `fail_fast` disabled and neither
`--only` nor an `only:` configuration filter. Review the candidate's survivors, then copy it and commit or cache the
saved baseline:

```sh
cp .mutineer/baseline-candidate.json .mutineer/baseline.json
```

Leave `only:` unset throughout these checks. On a pull request, compare against
the saved file:

```sh
mutineer run app/ --since origin/main --baseline .mutineer/baseline.json --no-fail-fast --format json
```

`--baseline` exits `1` if it finds a new survivor or, on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists, a lower score, and `3` if the run is incomplete.
`baseline.regressed` and `baseline.incomplete` in the JSON report say which. For an incomplete run, read
`no_verdict[]`, fix the harness, and re-run; do not change the tests. `baseline.unverified_survivors[]`
lists baseline survivors this run did not decide (each with its `status`). They are not fixed, and they do
not fail the run on their own, so a run that exits `0` can still list them.
It matches survivors by `id`, and through the ids in `copies`, so a dropped repeat of an edit is the same survivor; file moves and renames can change ids.
`--baseline-epsilon` allows a small score difference. With `--since`, only new
survivors and an incomplete run fail the baseline check: a score for changed
lines is not comparable to a full-run score. Add `--threshold` to enforce a minimum score as well.

Run a full scan on the pull request whenever tests change, including when source
code changes too. A scoped check cannot detect weaker tests for unchanged source
lines. Compare the PR's full run with the full baseline:

```sh
mutineer run app/ --no-since --baseline .mutineer/baseline.json --no-fail-fast --format json
```

Keep a full scan on the default branch to refresh the baseline. That scan does
not check a pull request's changed tests before merge.

### GitHub Action

The GitHub Action runs Mutineer and reports the result. This example requires
`.mutineer/baseline.json` from a full run on the default branch. Commit that file
or restore it before the Mutineer step. Omit `baseline` until it exists.

```yaml
# .github/workflows/mutation.yml
name: Mutation testing
on: pull_request

jobs:
  mutineer:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: "3.4"
          bundler-cache: true
      - uses: davidteren/mutineer@v1
        with:
          sources: app/
          since: none
          baseline: .mutineer/baseline.json
          extra-args: "--no-fail-fast"
          threshold: "90"
          output: .mutineer/pr.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: mutineer-report
          path: .mutineer/pr.json
```

This workflow runs a full scan on every pull request, so it checks test changes
without a workflow edit for each PR. A full scan can take longer than a scan of
changed source lines.

On `pull_request` events, omitting `since:` normally scans changed source lines
against the PR's base commit. The Action tries the base branch tip if needed. If
neither base resolves, it warns and supplies no `--since` override; any `since:`
setting in `.mutineer.yml` can still apply. `since: none` forces a full scan.

For a Rails app, add `rails: true` and `use-bundler: true` (boot mode needs the app's own bundle):

```yaml
      - uses: davidteren/mutineer@v1
        with:
          sources: app/models/order.rb
          rails: true
          use-bundler: true
          extra-args: "--no-fail-fast"
          since: none
```

See `action.yml` for all inputs (`operators`, `framework`, `strategy`, `jobs`, `extra-args`, …) and the
`exit-code` / `report` outputs.

## Avoiding infinite loops: equivalent mutants

An equivalent mutant has the same behaviour as the original for all valid inputs.
No test can catch it. After review, ignore it and record the reason:

- **Inline:** `# mutineer:disable-line arithmetic -- count is an integer` suppresses every arithmetic mutant on that source line. Review all of them before adding the marker. To ignore only one reviewed mutant, use its `id` in the configuration instead.
- **Config:** add the survivor's `id` (printed in the JSON report; it includes the file path) to `.mutineer.yml`:

  ```yaml
  ignore:
    - id: 9f2a1c4b7e0d
      reason: "count * 1 and count / 1 are equal for integer counts"
  ```

Replace the required `id` with the survivor's id from your report. The `reason`
is optional; write your own explanation or omit that field. Ignore mappings and
`mutineer triage` require Mutineer 1.7 or later in every environment that reads
the configuration. For the GitHub Action, check the resolved gem version selected
by `version:`. With `use-bundler: true`, check Mutineer in `Gemfile.lock` instead. An id from a 2.0 report needs Mutineer 2.0 or later in each of them.
Older versions do not apply mapping entries and do not warn, so the named mutant
is not ignored. When a survivor lists `copies`, add an entry for each of
those ids too. On a later run that mutant is in `ignored[]`, and `copies`
there names the same ids. Add any of them that are still missing. An entry
ignores only its own id. Ignored mutants are excluded from the score and
listed in `ignored[]`. Set an attempt limit for the agent, then ask a person to review
unresolved survivors. Failed attempts alone do not prove that a mutant is equivalent.

## Reading exit codes in a pipeline

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | No gate failed and no run failure. Score ≥ threshold (or no gate) **and** no baseline regression, **and** no incomplete run under an active `--threshold` or `--baseline` gate. With no gate, an incomplete run exits 0 and warns on stderr. |
| `1` | The tests are too weak: score below `--threshold`, OR a `--baseline` regression (a new survivor, or a score drop on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists). Also: `mutineer migrate` left an `ignore:` entry it could not map. |
| `2` | Usage or config error, including a mistyped flag, a bad path that Mutineer finds before the run starts (such as a missing `--boot` or `require:` file), an unreadable baseline, one whose `summary.id_format` is not 3, or one that a `--since`, `--only` or fail-fast run wrote, a `mutineer triage` report whose `summary.id_format` is not 3, `--baseline` with `--fail-fast` or `fail_fast: true`, an unknown operator or config key in `.mutineer.yml`, a bad `ignore:` value or entry, or a config file that is not a YAML mapping. |
| `3` | The run is not trustworthy: a red unmutated suite, a source it cannot read, a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them), a daemon or worker database failure, a `--capture-only` run that cannot build or save its map, another run that owns the files, a failure to filter stdout and stderr, a system error in the middle of a run (such as a report folder that is gone, a cache folder that cannot be made, or a `--test-command` program that cannot be started), an unexpected error, an empty run without `--allow-empty` (a `--since` run whose sources hold mutants but whose changes hold none passes), or an incomplete run under `--threshold` or `--baseline`: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Also: `mutineer migrate` could not read a source. |
<!-- /contract:exit-codes -->

Branch on these directly; never scrape the human report. The JSON `summary` and `baseline` blocks carry
the same facts for dashboards.
