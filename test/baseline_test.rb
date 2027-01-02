# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "stringio"
require "tmpdir"

# #13: baseline/delta gating, tested WITHOUT Rails — a canned baseline JSON (the
# existing --format json shape) diffed against a hand-built AggregateResult.
class BaselineTest < Minitest::Test
  SRC = "class Pricing\n  def total(price)\n    if price >= 100\n    end\n  end\nend\n"
  FILE = "pricing.rb"

  def mutation_at(token, replacement, operator)
    off = SRC.index(token)
    Mutineer::Mutation.new(start_offset: off, end_offset: off + token.length,
                           replacement: replacement, operator: operator)
  end

  def subject(file = FILE)
    def_node = Mutineer::Parser.parse_string(SRC).value.statements.body.first.body.body.first
    Mutineer::Subject.new(file: file, namespace: ["Pricing"], name: :total,
                          singleton: false, def_node: def_node)
  end

  # A live survivor carrying the #10 stable id (the runner attaches it; here we set
  # it explicitly — same `Result.survived.with(...)` pattern as json_reporter_test).
  def survivor(id, token: ">=", replacement: ">", operator: :comparison, file: FILE)
    Mutineer::Result.survived.with(subject: subject(file),
                                   mutation: mutation_at(token, replacement, operator), id: id)
  end

  def agg(*results) = Mutineer::AggregateResult.new(results)

  # A baseline doc (a prior --format json run) carrying the given survivor ids.
  def baseline_doc(ids, score: nil, scoped: nil, id_format: nil, file: FILE)
    {
      # Deliberately an older schema: a baseline written by a prior version must
      # still be readable, per the "accept any 1.x" contract in docs/json-schema.md.
      "schema_version" => "1.1",
      "summary" => { "score" => score, "scoped" => scoped, "id_format" => id_format }.compact,
      "survivors" => ids.map do |id|
        { "id" => id, "subject" => "Pricing#total", "file" => file, "line" => 3,
          "operator" => "comparison" }
      end
    }
  end

  # Acceptance 1: NEW survivor -> regression, named.
  def test_new_survivor_regresses_and_is_named
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa]))
    current = agg(Mutineer::Result.killed,
                  survivor("aaa"),
                  survivor("ccc", token: "100", replacement: "0", operator: :literal_mutation))
    delta = base.diff(current)

    assert delta.regressed
    assert_equal 1, delta.new_survivors.size
    assert_equal "ccc", delta.new_survivors.first.id
  end

  # Acceptance 2: no new survivors (current subset of baseline), no drop -> pass.
  def test_subset_does_not_regress
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa bbb]))
    delta = base.diff(agg(survivor("aaa")))

    refute delta.regressed
    assert_empty delta.new_survivors
    assert_equal 1, delta.fixed_survivors.size # bbb fixed (informational)
  end

  # A --since run's score covers a different denominator than a full-run
  # baseline, so scoped: true skips the score-drop half of the gate. The
  # new-survivor half (stable ids compare fine across scopes) still fires.
  def test_scoped_diff_skips_score_drop_but_keeps_new_survivor_gate
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: 80.0))
    current = agg(Mutineer::Result.killed, survivor("aaa")) # 50.0% vs 80.0%

    delta = base.diff(current, scoped: true)
    refute delta.score_drop, "scoped diff must not compare cross-denominator scores"
    refute delta.regressed
    assert_equal 80.0, delta.score_before # both scores still reported as facts
    assert_equal 50.0, delta.score_after

    assert base.diff(current).regressed, "same run unscoped still gates on the drop"
    assert base.diff(agg(Mutineer::Result.killed, survivor("zzz")), scoped: true).regressed,
           "a new survivor id regresses even when scoped"
  end

  # The reverse direction: a report that was itself diff-scoped, later used AS
  # the baseline, must not have its scoped score compared against a full run's.
  def test_scoped_baseline_doc_also_skips_score_drop
    scoped_base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: 90.0, scoped: true))
    current = agg(Mutineer::Result.killed, survivor("aaa")) # 50.0% full run

    delta = scoped_base.diff(current)
    refute delta.score_drop, "a scoped baseline's score must not gate a full run"
    refute delta.score_comparable
    refute delta.regressed
    assert scoped_base.diff(agg(survivor("zzz"))).regressed, "new survivors still gate"
  end

  # An out-of-scope baseline survivor was never re-tested under a diff-scoped
  # side, so it must not be reported as fixed (empty is honest, not false).
  def test_scoped_side_reports_no_fixed_survivors
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa bbb]))
    scoped_delta = base.diff(agg(survivor("aaa")), scoped: true)
    assert_empty scoped_delta.fixed_survivors, "bbb was never re-tested; not fixed"

    scoped_base = Mutineer::Baseline.new(baseline_doc(%w[aaa bbb], scoped: true))
    assert_empty scoped_base.diff(agg(survivor("aaa"))).fixed_survivors

    assert_equal 1, base.diff(agg(survivor("aaa"))).fixed_survivors.size,
                 "unscoped diff still reports bbb fixed"
  end

  # Only the literal JSON boolean true marks a baseline scoped: a malformed
  # value (the STRING "false") must not silently disable the score-drop gate.
  def test_scoped_marker_requires_literal_true
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: 80.0, scoped: "false"))
    delta = base.diff(agg(Mutineer::Result.killed, survivor("aaa"))) # 50.0% vs 80.0%

    assert delta.score_comparable, "a non-boolean scoped value is not scoped"
    assert delta.score_drop
    assert delta.regressed
  end

  # Acceptance 3: score drop -> regression, with the "A% -> B%" facts.
  def test_score_drop_regresses
    base = Mutineer::Baseline.new(baseline_doc([], score: 80.0))
    # 3 killed / 2 survived = 60.0%, all survivors share baseline ids so only the
    # score gate fires.
    current = agg(Mutineer::Result.killed, Mutineer::Result.killed, Mutineer::Result.killed,
                  Mutineer::Result.survived, Mutineer::Result.survived)
    delta = base.diff(current)

    assert delta.score_drop
    assert delta.regressed
    assert_equal 80.0, delta.score_before
    assert_equal 60.0, delta.score_after
  end

  # nil score on either side skips the drop check (mirrors exit_code discipline).
  def test_nil_score_skips_drop_check
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: nil))
    current = agg(Mutineer::Result.killed, survivor("aaa")) # 50%, survivor already in baseline
    delta = base.diff(current)

    refute delta.score_drop
    refute delta.regressed
  end

  # epsilon tolerates jitter: a tiny drop within epsilon does not gate.
  def test_epsilon_tolerates_small_drop
    base = Mutineer::Baseline.new(baseline_doc([], score: 80.0))
    current = agg(*Array.new(79, Mutineer::Result.killed), *Array.new(21, Mutineer::Result.survived)) # 79%
    refute base.diff(current, epsilon: 2.0).score_drop
    assert base.diff(current, epsilon: 0.0).score_drop
  end

  # A drop equal to epsilon is inside the tolerance. In floats 66.7 - 0.1 is
  # 66.60000000000001, so a current score of 66.6 failed the gate.
  def test_a_drop_equal_to_epsilon_is_tolerated
    base = Mutineer::Baseline.new(baseline_doc([], score: 66.7))
    current = agg(*Array.new(333, Mutineer::Result.killed), *Array.new(167, Mutineer::Result.survived)) # 66.6%
    refute base.diff(current, epsilon: 0.1).score_drop
    assert base.diff(current, epsilon: 0.09).score_drop
  end

  # The rule, not one pair: every pair of one-decimal scores whose difference is
  # the tolerance passes, and the next tenth down fails.
  def test_the_epsilon_boundary_holds_across_one_decimal_scores
    [1, 2, 3, 7].each do |tolerance|
      (tolerance + 1..999).step(37) do |tenths|
        base = Mutineer::Baseline.new(baseline_doc([], score: tenths / 10.0))
        at, below = [tenths - tolerance, tenths - tolerance - 1].map do |killed|
          agg(*Array.new(killed, Mutineer::Result.killed), *Array.new(1000 - killed, Mutineer::Result.survived))
        end
        label = "baseline #{tenths / 10.0}, epsilon #{tolerance / 10.0}"
        refute base.diff(at, epsilon: tolerance / 10.0).score_drop, label
        assert base.diff(below, epsilon: tolerance / 10.0).score_drop, label
      end
    end
  end

  # --- load() shape + error discipline (R8: ConfigError, never exit) ---

  def test_load_roundtrips_a_real_report_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.json")
      File.write(path, JSON.generate(baseline_doc(%w[aaa], score: 90.0)))
      base = Mutineer::Baseline.load(path)
      assert_equal 90.0, base.score
    end
  end

  # #303: with LANG unset Ruby reads files as US-ASCII. A survivor line with a
  # non-ASCII character must still load, not crash the run with exit 1.
  def test_load_reads_a_non_ascii_baseline_under_an_ascii_locale
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.json")
      doc = baseline_doc(%w[aaa], score: 90.0)
      doc["survivors"].first["diff"] = "-    \"caf\u00e9\" if price >= 100\n"
      File.write(path, JSON.generate(doc))
      base = with_ascii_default_external { Mutineer::Baseline.load(path) }
      assert_instance_of Mutineer::Baseline, base
      assert_equal 90.0, base.score
    end
  end

  def test_load_raises_config_error_on_missing_file
    assert_raises(Errno::ENOENT) { Mutineer::Baseline.load("/no/such/baseline.json") }
  end

  def test_load_raises_config_error_on_garbage
    Dir.mktmpdir do |dir|
      path = File.join(dir, "bad.json")
      File.write(path, "not json {")
      assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
    end
  end

  def test_load_raises_config_error_on_wrong_shape
    Dir.mktmpdir do |dir|
      path = File.join(dir, "wrong.json")
      File.write(path, JSON.generate({ "hello" => "world" }))
      assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
    end
  end

  # A report needs both its schema version and its survivor list. Half of
  # that would gate against an empty list, so every survivor reads as new.
  def test_load_refuses_a_document_with_only_half_the_report_shape
    Dir.mktmpdir do |dir|
      path = File.join(dir, "half.json")
      [{ "schema_version" => "1.14" }, { "survivors" => [] }].each do |doc|
        File.write(path, JSON.generate(doc))
        err = assert_raises(Mutineer::ConfigError, doc.inspect) { Mutineer::Baseline.load(path) }
        assert_match(/not a Mutineer JSON report/, err.message)
      end
    end
  end

  # A scoped report is refused as a baseline: outside its diff every survivor
  # would read as NEW, so gating against it manufactures false regressions.
  def test_load_refuses_a_scoped_report_as_baseline
    Dir.mktmpdir do |dir|
      path = File.join(dir, "scoped.json")
      File.write(path, JSON.generate(baseline_doc(%w[aaa], score: 90.0, scoped: true)))
      err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
      assert_match(/--since run/, err.message)
      assert_match(/full run/, err.message)
    end
  end

  # A merged kill matrix lists no survivors, so it cannot stand for a run.
  def test_load_refuses_a_merged_kill_matrix_as_baseline
    Dir.mktmpdir do |dir|
      path = File.join(dir, "merged.json")
      File.write(path, JSON.generate({ "schema_version" => "1.13", "merged_matrix" => true,
                                       "summary" => { "id_format" => 2 }, "matrix" => {} }))
      err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
      assert_match(/is a merged kill matrix/, err.message)
    end
  end

  # --- rendering: the delta facts reach human stdout + the additive json block ---

  def render(results, delta, format:)
    out = StringIO.new
    Mutineer::Reporter.new(agg(*results), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: format, baseline: delta)
    out.string
  end

  # The block a CI log shows: the heading, the new survivor and, when the
  # scores cannot be compared, a line that says the check did not run.
  def test_human_baseline_block_says_when_the_score_check_was_skipped
    base = Mutineer::Baseline.new(baseline_doc([]))
    results = [Mutineer::Result.killed, survivor("ccc")]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "\nBaseline comparison\n-------------------\n" \
                          "killed 1, 1 new survivors vs baseline\n  + Pricing#total (#{FILE}:3) comparison\n" \
                          "score-drop check skipped (scores not comparable)\nREGRESSION vs baseline\n"
  end

  def test_human_report_names_new_survivor
    base = Mutineer::Baseline.new(baseline_doc([]))
    results = [Mutineer::Result.killed, survivor("ccc")]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "1 new survivors vs baseline"
    assert_includes text, "Pricing#total (#{FILE}:3) comparison"
    assert_includes text, "REGRESSION vs baseline"
  end

  def test_human_report_prints_score_drop_line
    # Survivors already in the baseline (so only the score gate fires); rendering
    # survivors needs subjects, which survivor() carries.
    base = Mutineer::Baseline.new(baseline_doc(%w[x y], score: 80.0))
    results = [Mutineer::Result.killed, Mutineer::Result.killed, Mutineer::Result.killed,
               survivor("x"),
               survivor("y", token: "100", replacement: "0", operator: :literal_mutation)]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "score dropped 80.0% -> 60.0%"
  end

  def test_json_report_carries_additive_baseline_block
    base = Mutineer::Baseline.new(baseline_doc([]))
    killed = Mutineer::Result.killed.with(subject: subject,
                                          mutation: mutation_at("100", "0", :literal_mutation),
                                          id: "killedbase001")
    results = [killed, survivor("ccc")]
    doc = JSON.parse(render(results, base.diff(agg(*results)), format: "json"))

    assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"] # 1.14 = narrowed_clean_failed; 1.13 = merged_matrix (matrix merge); 1.12 = tests_narrowed; 1.11 = diff on killed, unplaceable, ran_at_load, timing, seconds; 1.10 = unmutated_subjects, killed[], no_verdict operator/token; 1.9 = declined
    assert doc["baseline"]["regressed"]
    assert_equal 1, doc["baseline"]["new_survivors"].size
    assert_equal "ccc", doc["baseline"]["new_survivors"].first["id"]
    # Additive comparability marker: no score on this baseline doc, so the two
    # scores must not be rendered as a comparison.
    assert_equal false, doc["baseline"]["score_comparable"]
  end

  # --- #126: baselines written before ids included the file path --------------

  # A second live survivor with its own mutation, so two survivors can differ.
  def other_survivor(id) = survivor(id, token: "100", replacement: "0", operator: :literal_mutation)

  # AE3: the same survivors, stored under their old-format ids, give no new and
  # no fixed survivors. The match through the old id is counted, not printed.
  def test_old_format_baseline_with_the_same_survivors_matches_through_legacy_ids
    base = Mutineer::Baseline.new(baseline_doc(%w[old1]))
    delta = nil
    assert_silent { delta = base.diff(agg(survivor("new1")), id_map: { "new1" => "old1" }) }

    assert_empty delta.new_survivors
    assert_empty delta.fixed_survivors
    refute delta.regressed
    assert_equal 1, delta.legacy_matches
  end

  def test_old_format_baseline_still_reports_a_genuinely_new_survivor
    base = Mutineer::Baseline.new(baseline_doc(%w[old1]))
    delta = base.diff(agg(survivor("new1"), other_survivor("new2")),
                      id_map: { "new1" => "old1", "new2" => "old2" })

    assert_equal %w[new2], delta.new_survivors.map(&:id)
    assert delta.regressed
    assert_equal 1, delta.legacy_matches
  end

  def test_old_format_baseline_still_reports_a_fixed_survivor
    base = Mutineer::Baseline.new(baseline_doc(%w[old1 old9]))
    delta = base.diff(agg(survivor("new1")), id_map: { "new1" => "old1" })

    assert_equal %w[old9], delta.fixed_survivors.map { |h| h["id"] }
  end

  # A survivor stored under its new id counts as a plain match, not a legacy one.
  def test_new_id_in_an_old_format_baseline_is_not_a_legacy_match
    base = Mutineer::Baseline.new(baseline_doc(%w[new1]))
    delta = base.diff(agg(survivor("new1")), id_map: { "new1" => "old1" })

    assert_empty delta.new_survivors
    assert_equal 0, delta.legacy_matches
  end

  # A baseline that says it uses the new format never matches on old ids.
  def test_new_format_baseline_matches_on_new_ids_only
    old_ids = Mutineer::Baseline.new(baseline_doc(%w[old1], id_format: 2))
    delta = old_ids.diff(agg(survivor("new1")), id_map: { "new1" => "old1" })
    assert_equal %w[new1], delta.new_survivors.map(&:id)
    assert_equal %w[old1], delta.fixed_survivors.map { |h| h["id"] }
    assert_equal 0, delta.legacy_matches

    new_ids = Mutineer::Baseline.new(baseline_doc(%w[new1], id_format: 2))
    delta = new_ids.diff(agg(survivor("new1")), id_map: { "new1" => "old1" })
    assert_empty delta.new_survivors
    assert_empty delta.fixed_survivors
    assert_equal 0, delta.legacy_matches
  end

  def test_scoped_diff_against_an_old_format_baseline_reports_no_fixed_survivors
    base = Mutineer::Baseline.new(baseline_doc(%w[old1 old9]))
    delta = base.diff(agg(survivor("new1")), scoped: true, id_map: { "new1" => "old1" })

    assert_empty delta.fixed_survivors
    assert_empty delta.new_survivors
  end

  # The old id has no file path, so an old-id match must also come from the same
  # file: a survivor in b.rb whose old id equals a stored survivor from FILE is a
  # different mutant and must be reported as new, not hidden.
  def test_old_format_baseline_does_not_match_an_old_id_from_another_file
    base = Mutineer::Baseline.new(baseline_doc(%w[shared_old])) # stored for FILE
    in_b = survivor("b_new", file: "lib/other.rb")
    delta = base.diff(agg(in_b), id_map: { "b_new" => "shared_old" })

    assert_equal ["b_new"], delta.new_survivors.map(&:id)
    assert_equal 0, delta.legacy_matches
    assert_equal ["shared_old"], delta.fixed_survivors.map { |h| h["id"] }
  end

  def test_old_format_baseline_matches_the_same_file_under_another_spelling
    base = Mutineer::Baseline.new(baseline_doc(%w[shared_old])) # stored as FILE
    same = survivor("a_new", file: "./#{FILE}")
    delta = base.diff(agg(same), id_map: { "a_new" => "shared_old" })

    assert_empty delta.new_survivors
    assert_equal 1, delta.legacy_matches
    assert_empty delta.fixed_survivors
  end

  # An old baseline written on another machine stores an absolute file outside
  # this project root, which can never equal the current relative file. It falls
  # back to matching on the old id alone (the pre-#126 behavior), so an unchanged
  # survivor is not a false regression.
  def test_old_format_baseline_with_a_foreign_absolute_file_matches_on_the_old_id
    base = Mutineer::Baseline.new(baseline_doc(%w[shared_old], file: "/other/checkout/pricing.rb"))
    delta = base.diff(agg(survivor("a_new")), id_map: { "a_new" => "shared_old" })

    assert_empty delta.new_survivors
    assert_equal 1, delta.legacy_matches
    assert_empty delta.fixed_survivors
  end

  # Baseline is side-effect free: it never prints, the CLI owns every warning.
  def test_diff_prints_nothing
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa old1], score: 80.0))
    assert_silent do
      base.diff(agg(survivor("aaa")))
      base.diff(agg(survivor("new1")), id_map: { "new1" => "old1" })
    end
  end

  # Schema-safety: with no baseline, the doc has no `baseline` key (additive only).
  def test_no_baseline_key_without_baseline
    doc = JSON.parse(render([survivor("ccc")], nil, format: "json"))
    refute doc.key?("baseline")
  end
end
