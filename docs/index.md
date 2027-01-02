# Mutineer

Your tests pass. Would they catch a bug? Mutineer makes small changes to your
Ruby code, runs your Minitest or RSpec tests, and shows you the changes they miss.
This is **mutation testing**.

Each changed version of the code is a **mutant**. A test that fails against it
has **killed** it. If the tests still pass, it **survived**. Read the survivor
to decide whether a better test is needed or the change leaves the behaviour unchanged.

For example, changing `qty >= 10` to `qty > 10` removes the discount at exactly
10 items. Tests for quantities 1 and 50 still pass. A test for quantity 10
catches it. Line coverage can be 100% and still miss this case.

The mutation score is `killed / (killed + survived)`. A run with 24 killed
changes and one survivor scores 96%. Only killed and survived mutants count.
100% means every scored change was caught; changes that could not run are
excluded. A run with nothing scored has an empty score (`null` in JSON), not 0%.
A score of 100% does not mean the code is bug-free.

[New to mutation testing? Run the complete example](learn.html).
This is the Markdown twin of the [HTML landing page](https://davidteren.github.io/mutineer/).

## Start with one file

Use Ruby 3.4 or later on Linux or macOS. Pick a small file with passing tests.
Mutation testing repeats test runs, so it takes longer than a normal test run.

```sh
gem install mutineer
mutineer run lib/discount.rb --test test/discount_test.rb
```

Replace both paths with files in your project. For RSpec, pass a spec file to
`--test`. In a Bundler project, add the gem to the test group in your `Gemfile`:

```ruby
gem "mutineer", group: :test, require: false
```

Then install it and run through the bundle:

```sh
bundle install
bundle exec mutineer run lib/discount.rb --test test/discount_test.rb
```

For Rails, follow the [one-model guide](rails.html#one-model).

Read one entry under **Surviving Mutants**. Add a test that passes with the
original code and fails with the change, then run again. If the change leaves
the behaviour unchanged, record why you ignore it. The
[beginner guide](learn.html#what-to-do-with-a-survivor) explains this step.
Start without a score target. Add [CI checks](agentic-coding.html) once you
understand the results. Mutineer 1.7+ can create a starter configuration with
`mutineer init`.

Preview changes without running tests:

```sh
mutineer run --dry-run lib/discount.rb
```

<!-- site:production-ready -->
<!-- /site:production-ready -->

## CLI essentials

| Flag | Meaning |
|------|---------|
| `--test PATH` | Test file, directory, or quoted glob (repeatable) |
| `--threshold FLOAT` | Exit 1 when the score is below FLOAT; exit 3 when the run is incomplete (default: 0 = off) |
| `--since REF` | Only mutate lines changed since git `REF` |
| `--baseline FILE` | Exit 1 on new survivors / score drop versus a prior JSON run; exit 3 on an incomplete run (score drop is skipped under `--since` and `--only`, and for a run with other operators, or one that does not select a source file of the prior run that still exists: those scores have a different denominator). Not with `--fail-fast` (exit 2). |
| `--format human\|json\|html` | Report format (default: human) |
| `--output FILE` | Write the report to FILE instead of stdout |
| `--jobs N` | Parallel worker count; forced to 1 by `--test-command`, `--fail-fast`, or an in-process `--rails` run |
| `--rails` | Boot `config/environment` once. Minitest uses the daemon, `reload`, and one worker per CPU. `--no-daemon`, RSpec without a written `--daemon`, `--matrix`, `--coverage-from`, and a written `--strategy redefine` with no written daemon stay in-process: `redefine` unless `--strategy` is written, one worker. A written `--daemon` forces `reload` over `redefine`, for Minitest and RSpec |
| `--boot FILE` | Require this file once before the sources. An app entry point, or a gem's `lib/<name>.rb` |
| `--daemon` | Persistent daemon + per-worker DB isolation. Needs `--rails` or `--boot`; not with `--test-command`. Minitest `--rails` turns it on. A default daemon that cannot set up worker databases falls back to one daemon worker on the test database, with one warning; a written `--daemon` exits 3 |
| `--timeout SECONDS` | Per-mutant time limit (default: 10 in process, 60 on the daemon, which uses at least 60; not with `--test-command`); raise it for a slow suite |
| `--dry-run` | List candidate mutations without executing |
| `--matrix` | Run every covering test for each mutant and name the blind and redundant tests; the JSON report also lists each mutant's killers (in-process only; RSpec 3.3+) |

Typed flags override `.mutineer.yml`. Every flag with its default: [CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md), `mutineer --help`, or the [README](https://github.com/davidteren/mutineer/blob/main/README.md).

Runs that Mutineer starts share one seed.
Minitest uses `SEED` or `1`.
A random RSpec order uses seed `1` unless the suite sets one.
See [Test order](https://github.com/davidteren/mutineer/blob/main/docs/cli.md#test-order).

`--test-command` forces one Mutineer worker. It also sets `PARALLEL_WORKERS=1`
for Rails tests. A script that sets this variable again can start Rails test
workers. The command must run the tests in a fixed order: put `SEED=1` before
the `mutineer` command for Minitest, or add `--order defined` to an RSpec
command and keep `--order rand` out of `SPEC_OPTS`. Otherwise an order-dependent suite can give false kills.

## Exit codes

<!-- contract:exit-codes -->
| Code | Meaning |
|------|---------|
| `0` | No gate failed and no run failure. Score ≥ threshold (or no gate) **and** no baseline regression, **and** no incomplete run under an active `--threshold` or `--baseline` gate. With no gate, an incomplete run exits 0 and warns on stderr. |
| `1` | The tests are too weak: score below `--threshold`, OR a `--baseline` regression (a new survivor, or a score drop on a run without `--since` or `--only`, one that selects the operators of the baseline run and each of its source files that still exists). Also: `mutineer migrate` left an `ignore:` entry it could not map. |
| `2` | Usage or config error, including a mistyped flag, a bad path that Mutineer finds before the run starts, a missing `--boot` or `require:` file that the run needs, an unreadable baseline, one whose `summary.id_format` is not 3, or one that a `--since`, `--only` or fail-fast run wrote, a `mutineer triage` report whose `summary.id_format` is not 3, `--baseline` with `--fail-fast` or `fail_fast: true`, an unknown operator or config key in `.mutineer.yml`, a bad `ignore:` value or entry, or a config file that is not a YAML mapping. |
| `3` | The run is not trustworthy: a red unmutated suite, a source it cannot read, a boot, source or `require:` file that raises while loading (except an in-process `--since` run with no mutant on a changed line, which checks that those files exist but does not load them), a daemon or worker database failure, a `--capture-only` run that cannot build or save its map, another run that owns the files, a failure to filter stdout and stderr, a system or argument error in the middle of a run (such as a report folder that is gone or a `--test-command` program that cannot be started), an unexpected error, an empty run without `--allow-empty` (a `--since` run whose sources hold mutants but whose changes hold none passes), or an incomplete run under `--threshold` or `--baseline`: nothing could be scored and something broke, or more than one mutant produced no verdict and they exceed 10% of those attempted. Also: `mutineer migrate` could not read a source. |
<!-- /contract:exit-codes -->

## Operators

Default (Tier 1): `arithmetic`, `comparison`, `boolean_connector`, `boolean_literal`,
`statement_removal`.

Tier 2 (off until `--operators`): `return_nil`, `literal_mutation`, `condition_negation`,
`string_literal`, `regex`, `collection_method`, `safe_navigation`, `range`,
`negation_removal`, `chain_link`, `call_to_receiver`, `operand_removal`,
`array_literal`, `condition_true`, `condition_false`, `operator_assignment`,
`rescue_body`.

Tier 3 (off until `--operators`, and only with `--test-command` or `--daemon --strategy full_reload` on Minitest): `macro_removal`,
`macro_option_removal`. They change a class-body macro, such as `has_many` or
`validates`. See "Class-body macros" in the README.

`mutineer --list-operators` prints the live set.

## Mutineer and Mutant

Mutineer was written from scratch. It contains no code from
[Mutant](https://github.com/mbj/mutant) or any other mutation-testing tool.
Mutineer's own code is licensed under MIT.

| Aspect | Mutineer | Mutant 0.17 |
|---|---|---|
| License | MIT, for every use | Free for open source; commercial use needs a paid subscription |
| Runtime dependencies | `prism` only (installed with Mutineer) | `parser`, `unparser`, `sorbet-runtime` and others |
| Ruby | 3.4 and later (older app Rubies via `--test-command`) | 3.3 and later |
| Test frameworks | Minitest and RSpec | RSpec, Minitest and Test::Unit |
| What you mutate | Files, or one method with `--only` | Subjects named by expression |

Mutant is the established tool, with a deeper operator set. Mutineer trades
that depth for an MIT license, one runtime dependency, and a JSON contract
built for CI gates and AI agents. Checked against Mutant 0.17 on 2026-10-06.
Full comparison:
[comparison guide](https://github.com/davidteren/mutineer/blob/main/docs/comparison.md#mutineer-and-mutant).

## More docs

- [Quick start](https://github.com/davidteren/mutineer/blob/main/docs/quick-start.md)
- [First run to steady state](https://github.com/davidteren/mutineer/blob/main/docs/getting-started.md)
- [Reading results](https://github.com/davidteren/mutineer/blob/main/docs/results.md)
- [Rails setup](https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md)
- [CI: changed code and baselines](https://github.com/davidteren/mutineer/blob/main/docs/ci.md)
- [CLI reference](https://github.com/davidteren/mutineer/blob/main/docs/cli.md)
- [Comparison](https://github.com/davidteren/mutineer/blob/main/docs/comparison.md)
- [Agent & CI guide](https://davidteren.github.io/mutineer/agentic-coding.html) · [Markdown](https://davidteren.github.io/mutineer/agentic-coding.md)
- [JSON report schema](https://davidteren.github.io/mutineer/json-schema.html) · [Markdown](https://davidteren.github.io/mutineer/json-schema.md)
- [Ruby API (YARD)](https://davidteren.github.io/mutineer/api/)
- [Sample HTML report](https://davidteren.github.io/mutineer/sample-report.html)
- [Full docs (`llms-full.txt`)](https://davidteren.github.io/mutineer/llms-full.txt)
- [Agent skill](https://davidteren.github.io/mutineer/skill.md)
- [Docs index (`llms.txt`)](https://davidteren.github.io/mutineer/llms.txt)
