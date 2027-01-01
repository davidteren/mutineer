---
name: mutineer
description: Mutation testing for Ruby (one runtime gem, prism). Mutates source one change at a time, runs the suite against each mutant, and reports the mutants tests fail to catch, with a versioned JSON contract and CI/agent gating. Use when checking whether a Ruby test suite would catch a change, finding weak or missing tests, gating CI on a mutation score, or acting on mutineer's JSON report.
---

# Mutineer

Mutation testing for Ruby, built for CI gates and AI coding agents. Line coverage tells
you which code *ran*; mutation testing tells you whether your tests would *notice if it
broke*.

## Install

```sh
gem install mutineer
```

## Run

```sh
mutineer run <source...> [--test <test>...] [options]   # no --test: pairs each source with its test by convention; unmatched sources are skipped and counted in the report; --dry-run needs no --test, also with --rails/--boot
```

Example — mutate `lib/calculator.rb`, gate CI below 90%:

```sh
mutineer run lib/calculator.rb --test test/calculator_test.rb --threshold 90
```

A source that raises `NameError` (including `NoMethodError`) while it loads, with no boot file, needs `--boot` or `boot:` pointed at an app entry point or a gem's `lib/<name>.rb`.
That file loads before the sources.
Without a boot file, `require:` files load after the sources, so a source cannot use them while it loads.
Listing the entry file as an earlier source also loads it first.

## Agent loop

1. Edit code and tests on a branch. Fetch `origin/main` before using it below.
2. Run diff-scoped, as JSON:
   ```sh
   mutineer run app/ --since origin/main --threshold 90 --format json --output .mutineer/run.json
   ```
3. Parse `survivors[]` — each carries a `diff` and an `id`. File moves, renames,
   project-root changes, and changes to repeated-name or repeated-mutation order can
   change ids; see [Mutant ids](https://github.com/davidteren/mutineer/blob/main/docs/results.md#mutant-ids). Review each change
   against the intended behaviour. If review finds a test gap, write or strengthen
   a test that fails under that change.
4. Re-run. Accept the result only when this run exits `0`, `summary.score` is not `null`,
   and `summary.score >= 90`. If every scored mutant must be killed, also require `summary.survived == 0`.
   Mutineer 1.7.0 and earlier gate on the rounded score, so a run just below the threshold can
   still exit `0`. On those versions, also require
   `summary.killed * 100 >= 90 * (summary.killed + summary.survived)`.

Stop after a few unsuccessful attempts and ask a person to review the survivor.
Failed attempts do not prove that a mutant is equivalent. To
suppress it, `mutineer triage .mutineer/run.json --reason TEXT --id ID` prints an
`ignore:` entry for `.mutineer.yml`, and one entry for each id in that
survivor's `copies`. Paste every entry. An entry ignores only its own id
(Mutineer 2.0 or later matches an id from a 2.0 report; `copies` is on reports from the version that
lists them). See
[Suppressing equivalent mutants](https://github.com/davidteren/mutineer/blob/main/docs/results.md#suppressing-equivalent-mutants).

Keep `fail_fast` disabled (the default). If the active `.mutineer.yml` sets it to
`true`, temporarily change that value to `false` for the loop. Restore the original
value when the loop ends, before committing. A fail-fast run is partial,
and its score and exit code do not cover the full scope.

Zero survivors alone is not success: an empty or fully suppressed scope, or a run
with no usable verdicts, also has zero survivors. If the score is null, stop and
report “no score”. Check `no_coverage[]` for test gaps and `no_verdict[]` for
harness failures, and fix them before starting a new run. Also check `summary.unpaired_mutants` (Mutineer 1.9.0 or later). Above 0, a source with no paired test was skipped. Its mutants are not in the score or in `no_verdict[]`, so they cannot fail `--threshold`. They count in the unrun-share warning on stderr, except under `--fail-fast`. `unpaired_sources[]` names each skipped source. Add a test for each entry whose `mutants` is above 0, then run again. `--test` replaces pairing, so if you pass it, list every test file, the new ones included. Under `--since`, an entry with `mutants` 0 has no mutant on a changed line. Also look for an entry whose `mutants` is `null`. That count failed, and `summary.unpaired_mutants` leaves it out. Report that run as incomplete. Do not accept it. Also check `summary.ran_at_load_tested` (Mutineer 2.0 or later). Above 0, that many mutants survived their tests and are not in the score. Each one has `tested: true` in `ran_at_load[]`. Check each one before you write a test: run its method with `--test-command` and `--only Class#method`. `--test-command` refuses a boot file (`--rails`, `--boot`, or a `rails:` or `boot:` key in `.mutineer.yml`) and `--strategy redefine`, so leave those out of that run. Add a test only if the mutant survives there. In 2.0 and later, all `ran_at_load` mutants count in the unrun-share warning on stderr. A positive threshold fails when nothing can be scored and something
broke, or when more than one mutant has no verdict and they exceed 10% of those
attempted; it does not require zero errors. Set the threshold to your target.
`--baseline` applies the same no-verdict completeness rule without a threshold. It does not cover a failed `unpaired_sources[].mutants` count: check that yourself, as above. When it
exits 1, `baseline.regressed` means new survivors or, on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists, a score drop. When it
exits 3, `baseline.incomplete` means the run failed completeness: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Read `no_verdict[]` and fix
the harness, not the tests. `baseline.unverified_survivors[]` are baseline
survivors this run did not decide (see each `status`); they are not fixed.

An empty run (`summary.total` is 0) exits 3 and says why on stderr, unless `--allow-empty` is set. Treat it as "no score". Pass `--allow-empty` only when an empty run is expected. A `--since` run whose changes hold no mutable code says "nothing to test in the changes since REF" and exits 0; that is a valid success. A `--since` run whose changed code is only in sources with no paired test exits 3. Warnings that start with `mutineer:` or `[mutineer]` also go to stderr: the empty-run message, "did you mean" hints, the old-format ignore id warning, the count of errored mutants, and a notice that a `PARALLEL_WORKERS` value you set was replaced with 1.

## Exit codes

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | No gate failed and no run failure. Score ≥ threshold (or no gate) **and** no baseline regression, **and** no incomplete run under an active `--threshold` or `--baseline` gate. With no gate, an incomplete run exits 0 and warns on stderr. |
| `1` | The tests are too weak: score below `--threshold`, OR a `--baseline` regression (a new survivor, or a score drop on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists). Also: `mutineer migrate` left an `ignore:` entry it could not map. |
| `2` | Usage or config error, including a mistyped flag, a bad path that Mutineer finds before the run starts (such as a missing `--boot` or `require:` file), an unreadable baseline, one whose `summary.id_format` is not 3, or one that a `--since`, `--only` or fail-fast run wrote, a `mutineer triage` report whose `summary.id_format` is not 3, `--baseline` with `--fail-fast` or `fail_fast: true`, an unknown operator or config key in `.mutineer.yml`, a bad `ignore:` value or entry, or a config file that is not a YAML mapping. |
| `3` | The run is not trustworthy: a red unmutated suite, a source it cannot read, a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them), a daemon or worker database failure, a `--capture-only` run that cannot build or save its map, another run that owns the files, a failure to filter stdout and stderr, a system error in the middle of a run (such as a report folder that is gone, a cache folder that cannot be made, or a `--test-command` program that cannot be started), an unexpected error, an empty run without `--allow-empty` (a `--since` run whose sources hold mutants but whose changes hold none passes), or an incomplete run under `--threshold` or `--baseline`: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Also: `mutineer migrate` could not read a source. |
<!-- /contract:exit-codes -->

## References

- Docs: https://davidteren.github.io/mutineer/
- Agent & CI guide: https://davidteren.github.io/mutineer/agentic-coding.html
- JSON schema: https://davidteren.github.io/mutineer/json-schema.html
- Ruby API: https://davidteren.github.io/mutineer/api/
- Source: https://github.com/davidteren/mutineer
