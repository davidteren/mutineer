# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "rbconfig"
require "stringio"

class ReporterTest < Minitest::Test
  SRC = "class Pricing\n  def total(price)\n    if price >= 100\n    end\n  end\nend\n"
  FILE = "pricing.rb"

  # #593: the file requires what it uses, so it loads on its own. The child
  # builds a dry-run document (AggregateResult) and a survivor diff (Parser,
  # MutantId) with nothing else loaded.
  def test_reporter_loads_alone_and_runs_its_own_constants
    lib = File.expand_path("../lib", __dir__)
    script = <<~'RUBY'
      require "mutineer/reporter"
      require "mutineer/subject" # test data only: the reporter takes a subject, it never builds one
      require "stringio"
      src = "def f(a) = a + 1\n"
      node = Prism.parse(src).value.statements.body.first
      subject = Mutineer::Subject.new(file: "f.rb", namespace: [], name: :f, singleton: false, def_node: node)
      mutation = Mutineer::Mutation.new(start_offset: 13, end_offset: 14, replacement: "-", operator: :arithmetic)
      Mutineer::Reporter.dry_run_json([[subject, mutation, "id1"]], { "f.rb" => src })
      survived = Mutineer::Result.survived.with(subject: subject, mutation: mutation)
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([survived]), { "f.rb" => src })
                        .report(out: out, err: StringIO.new, format: "json")
      print Mutineer::MutantId.name
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)
    assert status.success?, err
    assert_equal "Mutineer::MutantId", out
  end

  def survivor_result
    def_node = Mutineer::Parser.parse_string(SRC).value.statements.body.first.body.body.first
    subject = Mutineer::Subject.new(file: FILE, namespace: ["Pricing"], name: :total,
                                  singleton: false, def_node: def_node)
    off = SRC.index(">=")
    mutation = Mutineer::Mutation.new(start_offset: off, end_offset: off + 2,
                                    replacement: ">", operator: :comparison)
    Mutineer::Result.survived.with(subject: subject, mutation: mutation)
  end

  def aggregate(results) = Mutineer::AggregateResult.new(results)

  # #275: mutants at one offset list in the same order whatever order they ran in.
  def test_same_offset_survivors_list_in_a_fixed_order
    base = survivor_result
    other = base.with(mutation: base.mutation.with(replacement: "<", operator: :arithmetic))
    outs = [[base, other], [other, base]].map do |results|
      out = StringIO.new
      Mutineer::Reporter.new(aggregate(results), { FILE => SRC }).report(out: out, err: StringIO.new)
      out.string
    end
    assert_equal outs[0], outs[1]
    assert_operator outs[0].index("arithmetic"), :<, outs[0].index("comparison")
  end

  # --- AggregateResult contract ---

  def test_empty_score_is_nil
    agg = aggregate([])
    assert_nil agg.mutation_score
    assert_equal 0, agg.total
  end

  def test_score_excludes_no_coverage
    agg = aggregate([Mutineer::Result.killed, Mutineer::Result.survived,
                     Mutineer::Result.no_coverage, Mutineer::Result.no_coverage])
    assert_equal 50.0, agg.mutation_score
  end

  def test_score_excludes_errored_and_skipped
    agg = aggregate([Mutineer::Result.killed, Mutineer::Result.killed, Mutineer::Result.killed,
                     Mutineer::Result.survived, Mutineer::Result.no_coverage,
                     Mutineer::Result.no_coverage, Mutineer::Result.error, Mutineer::Result.skipped])
    assert_equal 75.0, agg.mutation_score
    assert_equal 8, agg.total
  end

  def test_all_no_coverage_score_nil
    assert_nil aggregate([Mutineer::Result.no_coverage]).mutation_score
  end

  # #9: uncapturable is counted but excluded from the denominator, exactly like
  # no_coverage — adding it must not move the score.
  def test_score_excludes_uncapturable
    agg = aggregate([Mutineer::Result.killed, Mutineer::Result.survived,
                     Mutineer::Result.uncapturable, Mutineer::Result.no_coverage])
    assert_equal 50.0, agg.mutation_score
    assert_equal 1, agg.uncapturable_count
    assert_equal 4, agg.total
  end

  def test_all_uncapturable_score_nil
    assert_nil aggregate([Mutineer::Result.uncapturable]).mutation_score
  end

  # --- exit_code ---

  def test_exit_code_threshold_off
    assert_equal 0, reporter([Mutineer::Result.survived]).exit_code(threshold: 0)
  end

  def test_exit_code_below
    assert_equal 1, reporter([Mutineer::Result.killed, Mutineer::Result.survived]).exit_code(threshold: 80.0)
  end

  # 2.0: an incomplete run is not trustworthy (3); a score below the
  # threshold means the tests are too weak (1). The stderr line names exit 3.
  def test_exit_code_is_three_for_an_incomplete_run_and_one_below_the_threshold
    incomplete = reporter([Mutineer::Result.killed] + Array.new(3) { Mutineer::Result.error("boom") })
    assert_equal 3, incomplete.exit_code(threshold: 50.0)
    err = StringIO.new
    incomplete.report(out: StringIO.new, err: err, threshold: 50.0)
    assert_includes err.string, "the --threshold gate fails (exit 3)"

    weak = reporter([Mutineer::Result.killed, Mutineer::Result.survived, Mutineer::Result.survived])
    assert_equal 1, weak.exit_code(threshold: 50.0)
  end

  def test_exit_code_at_threshold_inclusive
    r = reporter([Mutineer::Result.killed, Mutineer::Result.killed,
                  Mutineer::Result.killed, Mutineer::Result.killed, Mutineer::Result.survived])
    assert_equal 0, r.exit_code(threshold: 80.0) # 80.0 >= 80.0
  end

  # The score is rounded for display. The gate must not read it: 1999 of 2000
  # shows 100.0 and used to pass --threshold 100 with a survivor (#280).
  def test_the_gate_compares_the_unrounded_score
    {
      [1999, 1, 100.0] => 1, # shows 100.0
      [1599, 400, 80.0] => 1, # shows 80.0
      [57, 43, 57.0] => 0, # 57.0 / 100 * 100 is 56.99999999999999 as a float
      [161, 89, 64.4] => 0, # 64.4 * 250 is 16100.000000000002 as a float
      [2, 1, 66.66666666666667] => 1 # rationalize would read this as 200/3
    }.each do |(killed, survived, threshold), expected|
      r = reporter(Array.new(killed) { Mutineer::Result.killed } + Array.new(survived) { Mutineer::Result.survived })

      assert_equal expected, r.exit_code(threshold: threshold), "#{killed} killed, #{survived} survived at #{threshold}"
    end
  end

  # When the rounded score points the other way, the verdict line must give the
  # exact counts, or it states a false inequality.
  def test_verdict_names_the_exact_counts_when_the_rounded_score_disagrees
    out = StringIO.new
    reporter(Array.new(1999) { Mutineer::Result.killed } + [survivor_result]).human_report(out, StringIO.new, 100.0)

    refute_match(/PASSED/, out.string)
    assert_match(/FAILED: 1999 of 2000 killed is below threshold 100.0% \(the 100.0% score is rounded\)/, out.string)

    out = StringIO.new
    r = reporter(Array.new(2001) { Mutineer::Result.killed } + Array.new(499) { survivor_result })
    r.human_report(out, StringIO.new, 80.04) # exactly 80.04, shows 80.0

    assert_equal 0, r.exit_code(threshold: 80.04)
    assert_match(/PASSED: 2001 of 2500 killed meets threshold 80.04% \(the 80.0% score is rounded\)/, out.string)
  end

  # A score over a slice of the run is not this suite's score: 90 errored and 10
  # run (9 killed) reads 90% and used to exit 0, so CI could not tell a complete
  # run from a broken one.
  def test_exit_code_fails_when_most_attempted_mutants_produced_no_verdict
    results = Array.new(90) { Mutineer::Result.error("daemon worker crashed") } +
              Array.new(9) { Mutineer::Result.killed } + [Mutineer::Result.survived]
    r = reporter(results)

    assert_equal 90.0, r.instance_variable_get(:@agg).mutation_score
    assert_equal 3, r.exit_code(threshold: 80.0)
  end

  # The report's verdict line and the exit code must come from one rule, or a run
  # that exits 3 prints PASSED — and with --output that is what gets archived.
  def test_verdict_line_agrees_with_the_exit_code
    results = Array.new(90) { Mutineer::Result.error("crash") } +
              Array.new(9) { Mutineer::Result.killed } + [survivor_result]
    out = StringIO.new
    r = reporter(results)
    r.human_report(out, StringIO.new, 80.0)

    assert_equal 3, r.exit_code(threshold: 80.0)
    refute_match(/PASSED/, out.string, "the report said PASSED on a run that exits 3")
    assert_match(/FAILED: 90 of 100 attempted/, out.string)
  end

  # --format json is the documented CI path, so the reason must not live only in
  # the renderer a person reads.
  def test_the_gate_explains_itself_on_every_format
    results = Array.new(90) { Mutineer::Result.error("crash") } +
              Array.new(9) { Mutineer::Result.killed } + [survivor_result]

    %w[json human].each do |format|
      err = StringIO.new
      reporter(results).report(out: StringIO.new, err: err, threshold: 80.0, format: format)

      assert_match(/90 of 100 attempted mutants produced no verdict/, err.string, "#{format}: no reason given")
      assert_match(/limit 10%/, err.string, "#{format}: never states the rule")
    end
  end

  # A --since PR run can yield a handful of mutants, where one timeout is over 10%.
  # One bad mutant must never fail the gate on its own, at any run size.
  def test_a_single_broken_mutant_never_fails_the_gate
    assert_equal 0, reporter([Mutineer::Result.timeout] + Array.new(4) { Mutineer::Result.killed })
      .exit_code(threshold: 80.0)
  end

  # The flip side: a couple of flaky mutants in a large run must not turn CI red.
  def test_exit_code_tolerates_a_few_broken_mutants
    results = Array.new(3) { Mutineer::Result.error("flake") } +
              Array.new(900) { Mutineer::Result.killed } +
              Array.new(97) { Mutineer::Result.survived }

    assert_equal 0, reporter(results).exit_code(threshold: 80.0)
  end

  # Timeouts and uncapturable count toward the same limit — all three mean the
  # mutant was attempted and no verdict came back.
  def test_exit_code_counts_timeouts_and_uncapturable_as_broken
    results = Array.new(5) { Mutineer::Result.timeout } +
              Array.new(5) { Mutineer::Result.uncapturable } +
              Array.new(10) { Mutineer::Result.killed }

    assert_equal 3, reporter(results).exit_code(threshold: 50.0)
  end

  def test_exit_code_does_not_count_unplaceable_toward_the_no_verdict_limit
    results = Array.new(5) { Mutineer::Result.unplaceable } +
              Array.new(9) { Mutineer::Result.killed } + [Mutineer::Result.survived]

    assert_equal 0, reporter(results).exit_code(threshold: 80.0)
  end

  # #187: ran_at_load is not a broken harness, so it never fails --threshold.
  def test_exit_code_does_not_count_ran_at_load_toward_the_no_verdict_limit
    results = Array.new(5) { Mutineer::Result.ran_at_load } +
              Array.new(9) { Mutineer::Result.killed } + [Mutineer::Result.survived]

    assert_equal 0, reporter(results).exit_code(threshold: 80.0)
    assert_equal 0, reporter([Mutineer::Result.ran_at_load]).exit_code(threshold: 80.0)
  end

  def test_exit_code_nil_score_all_unplaceable_skips_gate
    assert_equal 0, reporter([Mutineer::Result.unplaceable]).exit_code(threshold: 80.0)
  end

  def test_exit_code_nil_score_pure_no_coverage_skips_gate
    assert_equal 0, reporter([Mutineer::Result.no_coverage]).exit_code(threshold: 80.0)
  end

  def test_exit_code_nil_score_all_ignored_skips_gate
    assert_equal 0, reporter([Mutineer::Result.ignored]).exit_code(threshold: 80.0)
  end

  def test_exit_code_nil_score_with_errors_fails_gate
    assert_equal 3, reporter([Mutineer::Result.error("boom")]).exit_code(threshold: 80.0)
  end

  def test_exit_code_nil_score_with_timeouts_fails_gate
    assert_equal 3, reporter([Mutineer::Result.timeout]).exit_code(threshold: 80.0)
  end

  def test_exit_code_nil_score_with_uncapturable_fails_gate
    assert_equal 3, reporter([Mutineer::Result.uncapturable]).exit_code(threshold: 80.0)
  end

  # --- rendering / streams ---

  # Errors are out of the score, so a run that no gate fails on completeness
  # exits 0 however many mutants errored. Say so, and name the flags
  # (--threshold, --baseline) that fail CI on them.
  def test_errors_without_a_threshold_point_at_the_threshold_flag
    results = [Mutineer::Result.error("boom"), Mutineer::Result.error("boom"), Mutineer::Result.killed]
    err = StringIO.new
    reporter(results).report(out: StringIO.new, err: err)
    assert_includes err.string, "2 mutants errored. Errors are not in the score, so they do not fail a run on their own. " \
                                "With a positive --threshold, or with --baseline, the run fails"
    assert_includes err.string, "more than one mutant has no verdict and they exceed 10% of those attempted"

    err = StringIO.new
    reporter([Mutineer::Result.error("boom"), Mutineer::Result.killed]).report(out: StringIO.new, err: err)
    assert_includes err.string, "1 mutant errored."

    err = StringIO.new
    reporter(results).report(out: StringIO.new, err: err, threshold: 50.0)
    refute_includes err.string, "Errors are not in the score"

    err = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: StringIO.new, err: err)
    refute_includes err.string, "errored"
  end

  # A Baseline::Delta for the stderr-note tests; only `incomplete` matters to them.
  def delta(incomplete:)
    Mutineer::Baseline::Delta.new(new_survivors: [], fixed_survivors: [], score_before: nil, score_after: nil,
                                  score_drop: false, score_comparable: false, regressed: false,
                                  incomplete: incomplete)
  end

  def half_errored = [Mutineer::Result.error("boom"), Mutineer::Result.error("boom"),
                      Mutineer::Result.killed, Mutineer::Result.killed]

  # #283: --baseline alone fails an incomplete run, so stderr must say which gate.
  def test_baseline_without_threshold_explains_an_incomplete_run
    err = StringIO.new
    reporter(half_errored).report(out: StringIO.new, err: err, threshold: 0, baseline: delta(incomplete: true))
    assert_includes err.string, "2 of 4 attempted mutants produced no verdict"
    assert_includes err.string, "so the --baseline gate fails"
    refute_includes err.string, "do not fail a run on their own"
  end

  def test_threshold_and_baseline_name_both_gates
    err = StringIO.new
    reporter(half_errored).report(out: StringIO.new, err: err, threshold: 80, baseline: delta(incomplete: true))
    assert_includes err.string, "so the --threshold and --baseline gates fail"
  end

  def test_baseline_names_its_gate_when_nothing_could_be_scored
    err = StringIO.new
    reporter([Mutineer::Result.error("boom")])
      .report(out: StringIO.new, err: err, threshold: 0, baseline: delta(incomplete: true))
    assert_includes err.string, "nothing could be scored (1 errored), so the --baseline gate fails"
  end

  # AE4: a complete --baseline run still gets the errored-count note.
  def test_baseline_on_a_complete_run_keeps_the_errored_count_note
    results = [Mutineer::Result.error("boom"), *Array.new(50) { Mutineer::Result.killed }]
    err = StringIO.new
    reporter(results).report(out: StringIO.new, err: err, threshold: 0, baseline: delta(incomplete: false))
    assert_includes err.string, "1 mutant errored."
    assert_includes err.string, "With a positive --threshold, or with --baseline"
    refute_includes err.string, "gate fails"
  end

  # #570: the skipped-check line names each cause, as the delta does not say
  # which one applied.
  def test_a_skipped_score_check_names_its_causes
    line = "score-drop check skipped (scores not comparable: a --since or --only run scores part of the baseline, " \
           "or a score is missing)"
    skipped = delta(incomplete: false)
    compared = skipped.with(score_comparable: true)
    %w[human html].each do |format|
      out = StringIO.new
      reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, format: format, baseline: skipped)
      assert_includes out.string, line, format
      out = StringIO.new
      reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, format: format, baseline: compared)
      refute_match(/^score-drop check skipped/, out.string, format)
    end
  end

  # #651: a selection gap has its own line. Its text holds strings from the
  # baseline file, so a control character is escaped.
  def test_a_selection_gap_is_the_cause_of_the_skipped_score_check
    gap = delta(incomplete: false).with(selection_gap: "this run uses other operators (baseline: a\eb; this run: a)")
    %w[human html].each do |format|
      out = StringIO.new
      reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, format: format, baseline: gap)
      assert_includes out.string, "score-drop check skipped: this run uses other operators (baseline: a\\eb; " \
                                  "this run: a). To compare scores, ", format
      assert_includes out.string, "make a baseline for this selection", format
      refute_includes out.string, "\e", format
      refute_includes out.string, "scores not comparable", format
    end
  end

  # The CLI explains an empty run (see CLI.warn_empty_run), once, for every
  # format; the human report adds nothing of its own.
  def test_zero_mutations_report_is_empty
    out = StringIO.new
    err = StringIO.new
    reporter([]).report(out: out, err: err)
    assert_empty out.string
    assert_empty err.string
  end

  def test_survivor_diff_and_grouping
    out = StringIO.new
    reporter([survivor_result]).report(out: out, err: StringIO.new)
    s = out.string
    assert_includes s, "Pricing#total"
    assert_includes s, "comparison  (>= -> >)"
    # indentation is preserved (conventional diff fidelity)
    assert_includes s, "-     if price >= 100"
    assert_includes s, "+     if price > 100"
    assert_includes s, FILE
  end

  # Regression: a mutation whose byte range spans multiple lines (e.g.
  # statement-removal of a multi-line statement) must render every original line
  # as `-` and the spliced replacement as `+`, with a single-line token label —
  # not a fragment of two lines mashed together.
  def test_multiline_statement_removal_diff_is_not_mangled
    src = "class Foo\n  def bar(x)\n    log(x,\n        y)\n    x + 1\n  end\nend\n"
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subject = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                  singleton: false, def_node: def_node)
    start = src.index("log")
    finish = src.index(")", start) + 1 # end of `y)`
    mutation = Mutineer::Mutation.new(start_offset: start, end_offset: finish,
                                    replacement: "nil", operator: :statement_removal)
    result = Mutineer::Result.survived.with(subject: subject, mutation: mutation)

    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([result]), { "foo.rb" => src })
                    .report(out: out, err: StringIO.new)
    s = out.string

    assert_includes s, "Operator: statement_removal  (log(x, y) -> nil)" # token single-lined
    assert_includes s, "-     log(x,"   # first original line, indentation kept
    assert_includes s, "-         y)"   # second original line shown too
    assert_includes s, "+     nil"      # spliced replacement
    refute_match(/lonil|nilx|eminil/, s) # no fragment mashing
  end

  # #163: a control byte in a surviving line prints as an escape, not raw, in
  # the human report. A tab stays. JSON keeps the raw character.
  def test_human_survivor_escapes_control_characters
    src = "class Foo\n  def bar(x)\n    \"\e[2J\x7F\r\u009B\" if x >= 1\t# t\n  end\nend\n"
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subject = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                    singleton: false, def_node: def_node)
    at = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: at, end_offset: at + 2, replacement: ">", operator: :comparison)
    agg = Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subject, mutation: mutation)])

    out = StringIO.new
    Mutineer::Reporter.new(agg, { "foo.rb" => src }).report(out: out, err: StringIO.new)
    refute_includes out.string, "\e"
    assert_includes out.string, %(-     "\\e[2J\\x7F\\r\\u009B" if x >= 1\t# t)
    assert_includes out.string, %(+     "\\e[2J\\x7F\\r\\u009B" if x > 1\t# t)

    # A source read under LANG=C is tagged US-ASCII; UTF-8 after the token
    # still prints as UTF-8, not as `??`.
    ascii_src = "class Foo\n  def bar(x)\n    x >= 1 # caf\u00e9\n  end\nend\n".dup.force_encoding(Encoding::US_ASCII)
    ascii_at = ascii_src.byteindex(">=")
    ascii_mutation = Mutineer::Mutation.new(start_offset: ascii_at, end_offset: ascii_at + 2, replacement: ">",
                                            operator: :comparison)
    ascii_agg = Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subject, mutation: ascii_mutation)])
    out = StringIO.new
    Mutineer::Reporter.new(ascii_agg, { "foo.rb" => ascii_src }).report(out: out, err: StringIO.new)
    assert_includes out.string, "+     x > 1 # caf\u00e9"

    # A file name and a method name with a control character are escaped too.
    named = Mutineer::Subject.new(file: "f\eoo.rb", namespace: ["Foo"], name: :"b\u009Bar",
                                  singleton: false, def_node: def_node)
    named_agg = Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: named, mutation: mutation)])
    out = StringIO.new
    Mutineer::Reporter.new(named_agg, { "f\eoo.rb" => src }).report(out: out, err: StringIO.new)
    refute_includes out.string, "\e"
    assert_includes out.string, "f\\eoo.rb"
    assert_includes out.string, "Foo#b\\u009Bar"

    json = StringIO.new
    Mutineer::Reporter.new(agg, { "foo.rb" => src }).report(out: json, err: StringIO.new, format: "json")
    assert_includes JSON.parse(json.string)["survivors"].first["diff"], "\e[2J"
  end

  # #163: the token and replacement on the Operator line are escaped too, and
  # an invalid UTF-8 byte after the token does not crash the report.
  def test_human_operator_line_escapes_and_survives_invalid_utf8
    src = "class Foo\n  def bar\n    \"\e[2J\" # caf\xE9\n  end\nend\n".b.force_encoding(Encoding::UTF_8)
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subject = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                    singleton: false, def_node: def_node)
    at = src.byteindex("\"")
    mutation = Mutineer::Mutation.new(start_offset: at, end_offset: at + 6, replacement: "\"\e\"",
                                      operator: :string_literal)
    agg = Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subject, mutation: mutation)])

    out = StringIO.new
    Mutineer::Reporter.new(agg, { "foo.rb" => src }).report(out: out, err: StringIO.new)
    refute_includes out.string.b, "\e".b
    assert_includes out.string, %(string_literal  ("\\e[2J" -> "\\e"))
    # PR #196 review: a byte that is not UTF-8 (Latin-1 é) shows as an escape, not as U+FFFD.
    assert_includes out.string, "# caf\\xE9"
    refute_includes out.string, "\uFFFD"
  end

  # #9: the human report distinguishes uncapturable (broken harness) from
  # no_coverage (genuine gap), in both the summary block and the score breakdown.
  def test_uncapturable_reported_separately_from_no_coverage
    out = StringIO.new
    reporter([Mutineer::Result.killed, survivor_result,
              Mutineer::Result.uncapturable, Mutineer::Result.no_coverage])
      .report(out: out, err: StringIO.new)
    s = out.string
    assert_includes s, "Uncapturable: 1"
    assert_includes s, "tests failed to run"
    assert_includes s, "No coverage:   1"
    assert_includes s, "1 uncapturable"      # listed as excluded in the score line
    assert_includes s, "Mutation score: 50.0%"
  end

  def test_unplaceable_reported_on_its_own_line_apart_from_uncapturable
    out = StringIO.new
    reporter([Mutineer::Result.killed, survivor_result, Mutineer::Result.unplaceable])
      .report(out: out, err: StringIO.new)
    s = out.string
    assert_includes s, "Unplaceable:  1"
    assert_includes s, "Uncapturable: 0"
    assert_includes s, "1 unplaceable"
    assert_includes s, "Mutation score: 50.0%"
  end

  def test_ran_at_load_reported_on_its_own_line_pointing_at_test_command
    out = StringIO.new
    reporter([Mutineer::Result.killed, survivor_result, Mutineer::Result.ran_at_load])
      .report(out: out, err: StringIO.new)
    s = out.string
    assert_match(/^Ran at load:  1 .*--test-command/, s)
    assert_includes s, "1 ran at load"
    assert_includes s, "Mutation score: 50.0%"
  end

  # #286: the human report has a tested row under Ran at load, at 0 too.
  def test_human_report_counts_ran_at_load_that_survived_their_tests
    tested = Mutineer::Result.survived.with(status: :ran_at_load, tested_at_load: true)
    out = StringIO.new
    reporter([Mutineer::Result.killed, tested]).report(out: out, err: StringIO.new)
    assert_match(/^  tested:     1 +\(of those: survived their tests before the load rule moved them/, out.string)

    out = StringIO.new
    reporter([Mutineer::Result.killed, Mutineer::Result.ran_at_load]).report(out: out, err: StringIO.new)
    assert_match(/^  tested:     0 /, out.string)
  end

  def test_html_counts_tested_ran_at_load
    tested = Mutineer::Result.survived.with(status: :ran_at_load, tested_at_load: true)
    out = StringIO.new
    reporter([Mutineer::Result.killed, tested]).report(out: out, err: StringIO.new, format: "html")
    assert_includes out.string, "<span><strong>1</strong> ran_at_load (tested)</span>"
  end

  # #286 (R7): the mark changes no score, attempted count, no_verdict count or exit code.
  def test_tested_ran_at_load_changes_no_score_or_exit_code
    [true, false].each do |tested|
      results = [Mutineer::Result.killed, Mutineer::Result.survived] +
                Array.new(3) { Mutineer::Result.survived.with(status: :ran_at_load, tested_at_load: tested) }
      rep = reporter(results)
      assert_equal 50.0, aggregate(results).mutation_score, "tested=#{tested}"
      assert_equal 0, rep.exit_code(threshold: 50.0), "tested=#{tested}"
      assert_equal 1, rep.exit_code(threshold: 51.0), "tested=#{tested}"
      # The JSON summary writes these two counts as they are.
      assert_equal [2, 0], [aggregate(results).attempted_count, aggregate(results).no_verdict_count],
                   "tested=#{tested}"
    end
  end

  def test_na_score_warns_on_stderr
    out = StringIO.new
    err = StringIO.new
    reporter([Mutineer::Result.no_coverage]).report(out: out, err: err)
    assert_includes out.string, "Mutation score: N/A"
    assert_includes err.string, "threshold check is skipped"
  end

  # #553: a narrowed run says so under the score, with a score and with N/A.
  def test_tests_narrowed_line_follows_the_score
    [[Mutineer::Result.killed], [Mutineer::Result.no_coverage]].each do |results|
      out = StringIO.new
      reporter(results).report(out: out, err: StringIO.new, tests_narrowed: true)
      assert_match(/^Mutation score: .*\n#{Regexp.escape(Mutineer::Reporter::TESTS_NARROWED_LINE)}$/, out.string)
      out = StringIO.new
      reporter(results).report(out: out, err: StringIO.new)
      refute_includes out.string, "Tests: narrowed"
    end
  end

  def test_na_score_broken_harness_fails_gate_with_clear_message
    out = StringIO.new
    err = StringIO.new
    reporter([Mutineer::Result.error("boom"), Mutineer::Result.timeout])
      .report(out: out, err: err, threshold: 80.0)
    assert_includes out.string, "Errored:       1"
    assert_includes out.string, "Timeout:      1"
    assert_includes out.string, "1 errored, 1 timeout"
    assert_includes out.string, "Mutation score: N/A"
    assert_includes err.string, "threshold gate fails"
    assert_includes out.string, "FAILED: no covered mutants"
    refute_includes err.string, "threshold check is skipped"
  end

  # #11: a multi-source run shows a per-source line per file (sorted by path).
  def test_per_source_block_for_multiple_sources
    other = Mutineer::Subject.new(file: "other.rb", namespace: ["O"], name: :m,
                                  singleton: false, def_node: nil)
    out = StringIO.new
    Mutineer::Reporter.new(
      aggregate([survivor_result, Mutineer::Result.killed.with(subject: other)]),
      { FILE => SRC, "other.rb" => SRC }
    ).report(out: out, err: StringIO.new)
    s = out.string
    assert_includes s, "Per-source"
    assert_includes s, "other.rb  100.0%  (1 killed / 0 survived / 0 no-cov)"
    assert_includes s, "#{FILE}  0.0%  (0 killed / 1 survived / 0 no-cov)"
  end

  # A single-source run omits the redundant per-source block.
  def test_per_source_block_omitted_for_single_source
    out = StringIO.new
    reporter([survivor_result]).report(out: out, err: StringIO.new)
    refute_includes out.string, "Per-source"
  end

  def test_verdict_line_passed
    out = StringIO.new
    r = reporter([Mutineer::Result.killed, Mutineer::Result.killed,
                  Mutineer::Result.killed, Mutineer::Result.killed, survivor_result])
    r.report(out: out, err: StringIO.new, threshold: 80.0)
    assert_includes out.string, "PASSED: 80.0% >= threshold 80.0%"
  end

  def test_verdict_line_failed
    out = StringIO.new
    reporter([Mutineer::Result.killed, survivor_result])
      .report(out: out, err: StringIO.new, threshold: 80.0)
    assert_includes out.string, "FAILED: 50.0% < threshold 80.0%"
  end

  def test_matrix_section_names_blind_and_redundant_tests
    a = ["test/a_test.rb", "ATest#test_a", "ATest#test_a"]
    b = ["test/b_test.rb", "BTest#test_b", "BTest#test_b"]
    c = ["test/c_test.rb", "CTest#test_c", "CTest#test_c"]
    text = matrix_report([row(survivor_result.with(status: :killed), [a, b], [c])])

    assert_includes text, "Kill matrix\n-----------\n3 tests ran against 1 mutants"
    assert_includes text, "Blind tests (ran, killed no mutant): 1\n  test/c_test.rb  CTest#test_c\n"
    assert_includes text, "Redundant tests (each mutant they kill has another killer): 2\n" \
                          "  test/a_test.rb  ATest#test_a\n  test/b_test.rb  BTest#test_b\n"
    assert_includes text, "Delete redundant tests one at a time"
    refute_includes text, "could not be verified as complete"
  end

  # #191 review: the warning names every cause, says not to delete a blind
  # test yet, names the incomplete rows (at most 20) and points at the full lists.
  def test_incomplete_matrix_names_the_rows_and_says_a_blind_test_may_be_wrong
    text = matrix_report([row(survivor_result.with(status: :timeout, id: "abc123def456"), [],
                              [["t.rb", "T#test", "T#test"]], complete: false)])
    assert_includes text, "1 mutants could not be verified as complete (a timeout, an error, an exit, " \
                          "an interrupt or a broken stream), so a blind test may have killed one of them. " \
                          "Do not delete a blind test until these rows are complete:\n" \
                          "  Pricing#total (#{FILE}:3) comparison timeout abc123def456\n" \
                          "The HTML and JSON reports list every incomplete row"
  end

  def test_incomplete_matrix_names_at_most_twenty_rows
    rows = (1..25).map do |i|
      row(survivor_result.with(status: :timeout, id: format("id%02d", i)), [], [["t.rb", "T#test", "T#test"]],
          complete: false)
    end
    text = matrix_report(rows)
    assert_includes text, "comparison timeout id20\n  and 5 more\n"
    refute_includes text, "id21"
  end

  # PR #196 review: test names and paths in the kill-matrix section are user
  # text too (an RSpec description), so they are escaped like the rest.
  def test_matrix_section_escapes_control_characters
    blind = ["spec/s\e_spec.rb", "S clears \e[2J", "./spec/s_spec.rb[1:1]"]
    text = matrix_report([row(survivor_result, [], [blind])])
    refute_includes text, "\e"
    assert_includes text, "spec/s\\e_spec.rb  S clears \\e[2J"
  end

  # An RSpec id differs from the description and tells apart examples that
  # share one, so the human report shows it.
  def test_matrix_section_shows_an_id_that_differs_from_the_name
    blind = ["spec/s_spec.rb", "S checks", "./spec/s_spec.rb[1:1]"]
    text = matrix_report([row(survivor_result, [], [blind])])
    assert_includes text, "  spec/s_spec.rb  S checks (./spec/s_spec.rb[1:1])\n"
  end

  def test_matrix_section_lists_at_most_twenty_tests_each
    tests = (1..25).map { |i| ["t_test.rb", format("T#test_%02d", i), format("T#test_%02d", i)] }
    text = matrix_report([row(survivor_result, [], tests)])
    assert_includes text, "Blind tests (ran, killed no mutant): 25\n"
    assert_includes text, "  t_test.rb  T#test_20\n  and 5 more; see --format json\n"
    refute_includes text, "T#test_21"
  end

  def test_no_matrix_section_without_the_flag
    out = StringIO.new
    Mutineer::Reporter.new(aggregate([survivor_result]), { FILE => SRC }).report(out: out, err: StringIO.new)
    refute_includes out.string, "Kill matrix"
  end

  # --- unrun share (#291) ---

  # stderr after a report of `results`, with the given report options.
  def unrun_err(results, **opts)
    err = StringIO.new
    reporter(results).report(out: StringIO.new, err: err, **opts)
    err.string
  end

  def killed_and_unplaceable(killed, unplaceable)
    Array.new(killed) { Mutineer::Result.killed } + Array.new(unplaceable) { Mutineer::Result.unplaceable }
  end

  # #712: one line for the run, on every format. None when every placement was checked.
  def test_warns_once_when_the_placement_of_scored_mutants_is_unknown
    unknown = survivor_result.with(placement_unknown: true)
    results = [unknown, unknown, Mutineer::Result.killed]
    %w[human json html].each do |format|
      err = unrun_err(results, format: format)
      assert_equal 1, err.scan("could not check").size, format
      assert_includes err, "could not check that 2 of the 3 scored mutants were in place"
      assert_includes err, "a survived mutant may be one that was never in place"
      assert_includes err, "no test deletes it"
    end
    assert_empty unrun_err([Mutineer::Result.killed, survivor_result])
    [0, 30, 80].each do |threshold|
      known = [survivor_result, survivor_result, Mutineer::Result.killed]
      assert_equal reporter(known).exit_code(threshold: threshold), reporter(results).exit_code(threshold: threshold)
    end
  end

  def test_warns_when_the_unplaceable_share_is_over_the_limit
    err = unrun_err(killed_and_unplaceable(2, 3))
    assert_includes err, "3 of the 5 mutants mutineer tried to score were not run or not placed (3 unplaceable"
    assert_includes err, "(3 unplaceable; 60.0%, limit 10%)"
    assert_includes err, "does not change the exit code"
    assert_includes err, "unplaceable[]"
    refute_includes err, "re-parse"
  end

  def test_unrun_share_leaves_no_coverage_out_of_the_denominator
    results = killed_and_unplaceable(2, 3) + Array.new(10) { Mutineer::Result.no_coverage }
    assert_includes unrun_err(results), "3 of the 5 mutants"
  end

  def test_unrun_warning_names_skipped_invalid
    err = unrun_err(Array.new(2) { Mutineer::Result.killed } + Array.new(2) { Mutineer::Result.skipped })
    assert_includes err, "(2 skipped (invalid); 50.0%"
    assert_includes err, "did not re-parse"
    assert_includes err, "https://github.com/davidteren/mutineer/issues"
    # #392: the parser version decides validity, so the report must name it.
    assert_includes err, "with the source file and these versions: Ruby #{RUBY_VERSION}, Prism #{Prism::VERSION}."
    refute_includes err, "unplaceable"
  end

  def test_unrun_warning_prints_on_json_and_under_threshold
    out = StringIO.new
    err = StringIO.new
    results = Array.new(2) { Mutineer::Result.killed } + Array.new(3) { Mutineer::Result.skipped }
    reporter(results).report(out: out, err: err, format: "json", threshold: 80.0)
    assert_includes err.string, "were not run"
    assert_equal 3, JSON.parse(out.string)["summary"]["skipped_invalid"]
  end

  def test_no_unrun_warning_under_the_limit_or_the_floor
    refute_includes unrun_err(killed_and_unplaceable(20, 2)), "were not run"
    refute_includes unrun_err(killed_and_unplaceable(1, 1)), "were not run"
  end

  def test_unrun_warning_keeps_the_exit_code
    assert_equal 0, reporter(killed_and_unplaceable(2, 3)).exit_code(threshold: 80.0)
  end

  # #286: ran_at_load mutants join the unrun share, and the warning names how
  # many of them survived their tests.
  def ran_at_load_rows(count, tested: 0)
    Array.new(count) { |i| Mutineer::Result.survived.with(status: :ran_at_load, tested_at_load: i < tested) }
  end

  def test_unrun_warning_names_ran_at_load_and_the_tested_part
    err = unrun_err(Array.new(2) { Mutineer::Result.killed } + ran_at_load_rows(3, tested: 2))
    assert_includes err, "3 of the 5 mutants mutineer tried to score were not run or not placed, or were classed " \
                         "as ran at load"
    assert_includes err, "(3 ran at load of which 2 survived their tests; 60.0%, limit 10%)"
    assert_includes err, "does not change the exit code"
    assert_includes err, "ran_at_load[]"
    # The block rule (#493) moves mutants whose own line did not run at load.
    assert_includes err, "on a line that ran while the app or its class loaded, or in a block whose call did"
    refute_includes err, "unplaceable"
  end

  def test_unrun_warning_lists_ran_at_load_after_unplaceable
    err = unrun_err(killed_and_unplaceable(2, 1) + ran_at_load_rows(2))
    assert_includes err, "(1 unplaceable, 2 ran at load of which 0 survived their tests; 60.0%"
  end

  # AE7: the rule is "more than 10%" and "more than 1".
  def test_ran_at_load_share_uses_the_same_limits
    assert_empty unrun_err(Array.new(18) { Mutineer::Result.killed } + ran_at_load_rows(2))
    assert_includes unrun_err(Array.new(17) { Mutineer::Result.killed } + ran_at_load_rows(2)), "2 of the 19 mutants"
    assert_empty unrun_err([Mutineer::Result.killed] + ran_at_load_rows(1))
  end

  # R11: the warning prints on JSON and under --threshold, and keeps the exit code.
  def test_ran_at_load_warning_keeps_the_exit_code
    results = Array.new(2) { Mutineer::Result.killed } + ran_at_load_rows(3, tested: 2)
    assert_includes unrun_err(results, format: "json", threshold: 80.0), "classed as ran at load"
    assert_equal 0, reporter(results).exit_code(threshold: 80.0)
  end

  # KTD7: with no ran_at_load mutant the lead stays "were not run or not placed".
  def test_unrun_lead_without_ran_at_load_is_unchanged
    err = unrun_err(killed_and_unplaceable(2, 3))
    assert_includes err, "were not run or not placed ("
    refute_includes err, "classed as"
  end

  def test_ran_at_load_and_unpaired_share_the_warning
    results = Array.new(2) { Mutineer::Result.killed } + ran_at_load_rows(2)
    _text, err = unpaired_report(results, { "lib/a.rb" => 2 })
    assert_includes err, "4 of the 6 mutants"
    assert_includes err, "(2 ran at load of which 0 survived their tests, 2 in sources with no paired test; 66.7%"
    _text, err = unpaired_report(results, { "lib/a.rb" => 2 }, fail_fast: true)
    assert_includes err, "(2 ran at load of which 0 survived their tests; 50.0%"
    refute_includes err, "no paired test"
  end

  def test_human_summary_has_an_unpaired_line
    text = unpaired_report(Array.new(2) { Mutineer::Result.killed }, { "lib/b.rb" => 1, "lib/a.rb" => 1 }).first
    assert_match(
      /Unpaired:\s+2\s+\(mutants not run; 2 sources have no paired test; 50\.0% of the mutants in scope\)/,
      text
    )
  end

  def test_scope_share_leaves_out_ignored_rows
    text, = unpaired_report(
      Array.new(2) { Mutineer::Result.killed } + [Mutineer::Result.ignored],
      { "lib/a.rb" => 2 }
    )
    assert_includes text, "50.0% of the mutants in scope"
    refute_includes text, "40.0%"
  end

  def test_scope_share_is_absent_under_fail_fast
    text, = unpaired_report(Array.new(2) { Mutineer::Result.killed }, { "lib/a.rb" => 2 }, fail_fast: true)
    line = text.lines.grep(/Unpaired:/).first
    assert line
    refute_includes line, "%"
  end

  def test_empty_human_report_keeps_the_unpaired_line
    text, err = unpaired_report([], { "lib/a.rb" => 2 })
    assert_match(/\AUnpaired:\s+2\s+\(mutants not run; 1 source has no paired test; 100\.0% of the mutants in scope\)\n\z/, text)
    assert_empty err
  end

  def test_score_line_lists_unpaired
    text, = unpaired_report([Mutineer::Result.killed], { "lib/a.rb" => 2 })
    assert_includes text, "2 unpaired"
    assert_includes text, "Mutation score: 100.0%"
  end

  def test_unpaired_mutants_join_the_unrun_share
    _text, err = unpaired_report(Array.new(2) { Mutineer::Result.killed }, { "lib/a.rb" => 3 })
    assert_includes err, "3 of the 5 mutants mutineer tried to score were not run"
    assert_includes err, "(3 in sources with no paired test; 60.0%, limit 10%)"
    assert_includes err, "unpaired_sources[]"
    assert_includes err, "run those sources in a separate command with --test"
    refute_includes err, "or pass --test"
    refute_includes err, "unplaceable[]"
    refute_includes err, "re-parse"
  end

  def test_fail_fast_leaves_unpaired_out_of_the_unrun_share
    out, err, doc = unpaired_json(Array.new(2) { Mutineer::Result.killed }, { "lib/a.rb" => 3 }, fail_fast: true)
    refute_includes err, "were not run"
    assert_equal 3, doc["summary"]["unpaired_mutants"]
    refute_includes out, "were not run"
  end

  def test_no_unrun_warning_when_no_result_exists
    _text, err = unpaired_report([], { "lib/a.rb" => 3 })
    refute_includes err, "were not run"
  end

  def test_unrun_share_adds_unpaired_to_unplaceable
    _text, err = unpaired_report(
      Array.new(2) { Mutineer::Result.killed } + [Mutineer::Result.unplaceable],
      { "lib/a.rb" => 2 }
    )
    assert_includes err, "3 of the 5"
    assert_includes err, "(1 unplaceable, 2 in sources with no paired test; 60.0%, limit 10%)"
  end

  def test_no_unrun_warning_for_unpaired_under_the_limit_or_the_floor
    _text, over = unpaired_report(Array.new(20) { Mutineer::Result.killed }, { "lib/a.rb" => 2 })
    _text, floor = unpaired_report([Mutineer::Result.killed], { "lib/a.rb" => 1 })
    refute_includes over, "were not run"
    refute_includes floor, "were not run"
  end

  def test_unpaired_warning_keeps_the_exit_code_and_the_json
    out = StringIO.new
    err = StringIO.new
    reporter = Mutineer::Reporter.new(
      aggregate(Array.new(2) { Mutineer::Result.killed }),
      { FILE => SRC },
      unpaired: { "lib/a.rb" => 3 }
    )
    reporter.report(out: out, err: err, format: "json", threshold: 80.0)
    assert_includes err.string, "were not run"
    assert JSON.parse(out.string)
    assert_equal 0, reporter.exit_code(threshold: 80.0)
  end

  # --- declined candidates (#291) ---

  def test_human_summary_has_a_declined_line
    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, declined: { "range" => 2 })
    assert_match(/Declined:\s+2\s+\(candidates an operator did not mutate/, out.string)
    refute_includes out.string, "not narrowed by --since"

    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, scoped: true, declined: { "range" => 2 })
    assert_match(/Declined:\s+2 .*not narrowed by --since/, out.string)
  end

  # --- methods with no mutants (#386) ---

  def test_human_summary_has_a_no_mutants_line
    entries = [{ subject: "A#a", file: "a.rb", line: 1 }, { subject: "A#b", file: "a.rb", line: 2 }]
    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, subjects: 5, unmutated_subjects: entries)
    assert_includes out.string, "No mutants:   2       (methods of 5 that the selected operators did not mutate; " \
                                "--dry-run --verbose and the JSON report list them)\n"

    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, scoped: true, subjects: 5,
                                               unmutated_subjects: entries)
    # #420: --since already narrowed the counts; the row does not say otherwise.
    assert_includes out.string, "list them)\n"
    refute_includes out.string.split("No mutants:").last, "not narrowed by --since"
  end

  # #374: the summary counts dropped repeats, including zero.
  def test_human_summary_counts_dropped_copies
    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new)
    assert_match(/Dropped:\s+0\s+\(repeats of a kept mutant; see --format json\)/, out.string)

    kept = survivor_result.with(id: "kept00000001")
    out = StringIO.new
    reporter([kept]).report(out: out, err: StringIO.new, copies: { "kept00000001" => %w[drop00000001 drop00000002] })
    assert_match(/Dropped:\s+2\s+\(repeats of a kept mutant; see --format json\)/, out.string)
  end

  # #495: the Time line gives the total and each phase; n/a for a phase the
  # run did not have. No timing, no line.
  def test_human_summary_has_a_time_line
    out = StringIO.new
    timing = { total_seconds: 12.3456, boot_seconds: nil, coverage_seconds: 3.4, clean_check_seconds: 0.8,
               mutants_seconds: 6.1 }
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, timing: timing)
    assert_includes out.string, "Time:         12.346s  (boot n/a, coverage 3.400s, clean check 0.800s, " \
                                "mutants 6.100s; phases do not add up to the total)\n"

    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new)
    refute_includes out.string, "Time:"
  end

  # 20-D2 R15: the human and HTML reports say which path made the verdicts.
  # No values, no row.
  def test_human_report_has_a_backend_row
    { "daemon" => "reload", "in_process" => "redefine", "test_command" => "reload" }.each do |backend, strategy|
      out = StringIO.new
      reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, backend: backend, strategy: strategy)
      assert_includes out.string, "Backend:      #{backend} (#{strategy})\n"
      out = StringIO.new
      reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, format: "html",
                                                 backend: backend, strategy: strategy)
      assert_includes out.string, "<span>Backend: <strong>#{backend} (#{strategy})</strong></span>"
    end
    %w[human html].each do |format|
      out = StringIO.new
      reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new, format: format)
      refute_includes out.string, "Backend:", format
    end
  end

  def test_human_summary_leaves_out_the_no_mutants_row_when_counts_are_unknown
    out = StringIO.new
    reporter([Mutineer::Result.killed]).report(out: out, err: StringIO.new)
    refute_includes out.string, "No mutants:"
    assert_includes out.string, "Declined:"
  end

  private

  def matrix_report(results)
    out = StringIO.new
    Mutineer::Reporter.new(aggregate(results), { FILE => SRC }, matrix: Mutineer::KillMatrix.new(results))
                      .report(out: out, err: StringIO.new)
    out.string
  end

  def row(result, killed_by, ran, complete: true)
    result.with(kills: Mutineer::Kills.new(killed_by: killed_by, ran: (ran + killed_by).uniq.sort, complete: complete))
  end

  def reporter(results)
    Mutineer::Reporter.new(aggregate(results), { FILE => SRC })
  end

  def unpaired_report(results, unpaired, fail_fast: false)
    out = StringIO.new
    err = StringIO.new
    Mutineer::Reporter.new(aggregate(results), { FILE => SRC }, unpaired: unpaired, fail_fast: fail_fast)
                      .report(out: out, err: err)
    [out.string, err.string]
  end

  def unpaired_json(results, unpaired, fail_fast: false)
    out = StringIO.new
    err = StringIO.new
    Mutineer::Reporter.new(aggregate(results), { FILE => SRC }, unpaired: unpaired, fail_fast: fail_fast)
                      .report(out: out, err: err, format: "json")
    [out.string, err.string, JSON.parse(out.string)]
  end
end
