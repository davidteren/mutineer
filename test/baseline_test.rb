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
  def baseline_doc(ids, score: nil, scoped: nil, partial: nil, id_format: Mutineer::MutantId::FORMAT, file: FILE,
                   diff: nil, sources: nil, operators: nil)
    {
      # An older schema version with the current id format, so Baseline.load
      # accepts the document. A saved 1.x report is not a valid baseline
      # (docs/json-schema.md).
      "schema_version" => "1.1",
      "summary" => { "score" => score, "scoped" => scoped, "partial" => partial, "id_format" => id_format,
                     "sources" => sources, "operators" => operators }.compact,
      "survivors" => ids.map do |id|
        { "id" => id, "subject" => "Pricing#total", "file" => file, "line" => 3,
          "operator" => "comparison", "diff" => diff }.compact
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

  # #688: yesterday `" "` was emptied and survived. Today the source holds `""`,
  # and its fill survives. That is another edit, so it is a new survivor.
  def test_filling_an_empty_string_is_new_against_an_emptied_space
    stored = string_survivor(" ")
    current = string_survivor("")
    delta = Mutineer::Baseline.new(baseline_doc([stored.id])).diff(agg(current))

    assert_equal [current.id], delta.new_survivors.map(&:id)
    assert_equal [stored.id], delta.fixed_survivors.map { |h| h["id"] }
    assert delta.regressed
  end

  # A `string_literal` survivor with its real id, on a method that returns `body`.
  def string_survivor(body)
    source = "class Greeter\n  def sep\n    \"#{body}\"\n  end\nend\n"
    node = Mutineer::Parser.parse_string(source).value.statements.body.first.body.body.first
    target = Mutineer::Subject.new(file: FILE, namespace: ["Greeter"], name: :sep, singleton: false, def_node: node)
    mutation = Mutineer::Mutators::StringLiteral.new.mutations_for(target, source).first
    id = Mutineer::MutantId.for(target, mutation, source, path: FILE)
    Mutineer::Result.survived.with(subject: target, mutation: mutation, id: id)
  end

  def test_empty_run_does_not_report_stored_survivors_as_fixed
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa bbb]))

    delta = base.diff(agg)

    assert_empty delta.fixed_survivors
    assert_equal [%w[aaa not_run], %w[bbb not_run]], unverified(delta)
    refute delta.regressed
    refute delta.incomplete, "an empty run does not change the shared completeness rule"
    assert_empty base.diff(agg, scoped: true).fixed_survivors
    assert_empty base.diff(agg, scoped: true).unverified_survivors
  end

  def test_partial_run_reports_only_verified_fixed_survivors
    base = Mutineer::Baseline.new(baseline_doc(%w[killed ignored absent undecided]))
    current = agg(as_status(:killed, "killed"), as_status(:ignored, "ignored"),
                  as_status(:error, "undecided"))

    delta = base.diff(current, partial: true)

    assert_equal %w[killed ignored], delta.fixed_survivors.map { |h| h["id"] }
    assert_equal [%w[absent not_run], %w[undecided error]], unverified(delta)
    assert_empty base.diff(current, partial: true, scoped: true).fixed_survivors
    assert_equal %w[killed ignored absent], base.diff(current).fixed_survivors.map { |h| h["id"] }
  end

  # 2.0: survivors match on the current id only. An old id in a baseline is
  # never matched, so a partial run cannot verify it as fixed.
  def test_partial_run_does_not_match_an_old_id
    base = Mutineer::Baseline.new(baseline_doc(%w[old_killed new_killed]))
    current = agg(as_status(:killed, "new_killed"))
    delta = base.diff(current, partial: true)

    assert_equal %w[new_killed], delta.fixed_survivors.map { |h| h["id"] }
    assert_equal [%w[old_killed not_run]], unverified(delta)
  end

  def test_selected_sources_and_operators_only_limit_absent_survivors
    Dir.mktmpdir do |root|
      File.write(File.join(root, FILE), SRC)
      File.write(File.join(root, "other.rb"), SRC)
      doc = baseline_doc(%w[killed ignored omitted_source omitted_operator removed_id removed_file removed_file_other_op foreign])
      doc["survivors"].each do |entry|
        entry["file"] = "other.rb" if %w[killed ignored omitted_source].include?(entry["id"])
        entry["operator"] = "arithmetic" if %w[killed ignored omitted_operator].include?(entry["id"])
        entry["file"] = "removed.rb" if %w[removed_file removed_file_other_op].include?(entry["id"])
        entry["operator"] = "arithmetic" if entry["id"] == "removed_file_other_op"
        entry["file"] = "/other/checkout/pricing.rb" if entry["id"] == "foreign"
      end
      base = Mutineer::Baseline.new(doc)
      delta = base.diff(agg(as_status(:killed, "killed"), as_status(:ignored, "ignored")),
                        sources: [File.join(root, ".", FILE)], operators: %w[comparison], project_root: root)

      assert_equal %w[killed ignored removed_id removed_file removed_file_other_op], delta.fixed_survivors.map { |h| h["id"] }
      # #343: a stored path from another machine is foreign_path, not not_run.
      assert_equal [%w[omitted_source not_run], %w[omitted_operator not_run], %w[foreign foreign_path]], unverified(delta)
    end
  end

  def test_missing_file_metadata_keeps_an_absent_survivor_unverified_and_a_known_kill_fixed
    Dir.mktmpdir do |root|
      File.write(File.join(root, FILE), SRC)
      doc = baseline_doc(%w[omitted known])
      doc["survivors"].each { |entry| entry.delete("file") }
      baseline_path = File.join(root, "baseline.json")
      File.write(baseline_path, JSON.generate(doc))

      delta = Mutineer::Baseline.load(baseline_path).diff(agg(as_status(:killed, "known")),
                                                       sources: [File.join(root, FILE)],
                                                       operators: %w[comparison], project_root: root)

      assert_equal [%w[omitted not_run]], unverified(delta)
      assert_equal %w[known], delta.fixed_survivors.map { |h| h["id"] }
    end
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

  # #570: a partial run (--only) scores a part of the mutants, so its score has
  # another denominator than the full baseline. The score check is skipped.
  def test_a_partial_run_skips_the_score_check
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: 90.0)) # 9 killed, 1 survived
    current = agg(survivor("aaa")) # 0.0%

    delta = base.diff(current, partial: true)
    refute delta.score_comparable
    refute delta.score_drop
    refute delta.regressed
    assert base.diff(current).score_drop, "the same run with no keyword still gates on the drop"
  end

  def test_a_partial_run_still_regresses_on_a_new_survivor
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: 90.0))
    delta = base.diff(agg(survivor("zzz")), partial: true)

    assert delta.regressed
    refute delta.score_comparable
  end

  def test_a_partial_incomplete_run_is_still_incomplete
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa], score: 90.0))
    delta = base.diff(agg(Mutineer::Result.error("boom"), Mutineer::Result.error("boom")), partial: true)

    assert delta.incomplete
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

  # #651: diffs a run that scores 50, with one new survivor, against a baseline
  # that scored 90. Returns the delta. The new survivor fails each run.
  def selection_delta(stored, run = {}, results: [Mutineer::Result.killed, survivor("new")])
    Dir.mktmpdir do |root|
      %w[a.rb b.rb c.rb é.rb].each { |name| File.write(File.join(root, name), "") }
      base = Mutineer::Baseline.new(baseline_doc([], score: 90.0, **stored))
      delta = base.diff(agg(*results), project_root: root,
                                       **{ sources: %w[a.rb], operators: %w[arithmetic] }, **run)
      assert_equal delta.score_comparable, delta.score_drop unless delta.score_after.nil?
      assert_equal results.any?(&:survived?), delta.regressed, "the new-survivor check still applies"
      delta
    end
  end

  # #651: another operator list makes another set of mutants.
  def test_other_operators_than_the_baseline_skip_the_score_check
    delta = selection_delta({ sources: %w[a.rb], operators: %w[comparison arithmetic] })
    refute delta.score_comparable
    assert_equal "this run uses other operators than the baseline run (baseline: arithmetic, comparison; " \
                 "this run: arithmetic)", delta.selection_gap

    delta = selection_delta({ sources: %w[a.rb], operators: %w[arithmetic] }, { operators: %w[comparison arithmetic] })
    refute delta.score_comparable
    assert_equal "this run uses other operators than the baseline run (baseline: arithmetic; " \
                 "this run: arithmetic, comparison)", delta.selection_gap
  end

  # #651: a baseline source that still exists and is not in this run.
  def test_fewer_sources_than_the_baseline_skip_the_score_check
    delta = selection_delta({ sources: %w[a.rb b.rb c.rb gone.rb], operators: %w[arithmetic] })
    refute delta.score_comparable
    assert_equal "this run does not mutate 2 source file(s) that the baseline run mutated (first: b.rb)",
                 delta.selection_gap
  end

  # #651: a file outside the project can be missing because the baseline is
  # from another machine, so it does not read as deleted.
  def test_a_missing_baseline_source_outside_the_project_skips_the_score_check
    delta = selection_delta({ sources: %w[a.rb /no/such/machine/b.rb], operators: %w[arithmetic] })
    refute delta.score_comparable
    assert_includes delta.selection_gap, "1 source file(s) that the baseline run mutated (first: /no/such/machine/b.rb)"
  end

  # #651: a report writes a byte that is not UTF-8 as \xNN, so the file is not
  # on disk under its stored name. macOS refuses such a name, so é.rb stands
  # in for it here, with its two bytes escaped.
  def test_an_escaped_stored_path_names_the_file_on_disk
    stored = { sources: ["a.rb", "\\xC3\\xA9.rb"], operators: %w[arithmetic] }
    delta = selection_delta(stored)
    refute delta.score_comparable
    assert_includes delta.selection_gap, "1 source file(s) that the baseline run mutated (first: \\xC3\\xA9.rb)"
    assert_nil selection_delta(stored, { sources: %w[a.rb é.rb] }).selection_gap

    Dir.mktmpdir do |root|
      File.write(File.join(root, "é.rb"), "")
      base = Mutineer::Baseline.new(baseline_doc(%w[old], file: "\\xC3\\xA9.rb"))
      delta = base.diff(agg(Mutineer::Result.killed), sources: %w[a.rb], operators: %w[comparison], project_root: root)
      assert_equal [%w[old not_run]], unverified(delta)
    end
  end

  # A report stores ./~foo/a.rb as ~foo/a.rb. That is no home directory (#651).
  def test_a_stored_path_with_a_leading_tilde_is_a_project_file
    Dir.mktmpdir do |root|
      Dir.mkdir(File.join(root, "~no_such_user"))
      File.write(File.join(root, "~no_such_user", "a.rb"), "")
      file = "~no_such_user/a.rb"
      base = Mutineer::Baseline.new(baseline_doc(%w[old], file: file, sources: [file], operators: %w[comparison]))
      run = { operators: %w[comparison], project_root: root }
      assert_nil base.diff(agg(Mutineer::Result.killed), sources: ["./#{file}"], **run).selection_gap
      delta = base.diff(agg(Mutineer::Result.killed), sources: ["b.rb"], **run)
      assert_includes delta.selection_gap, "(first: #{file})"
      assert_equal [%w[old not_run]], unverified(delta)
      File.delete(File.join(root, file))
      delta = base.diff(agg(Mutineer::Result.killed), sources: ["b.rb"], **run)
      assert_nil delta.selection_gap
      assert_empty delta.unverified_survivors
      assert_equal File.expand_path("~/a.rb"), File.expand_path(base.send(:disk_path, "~/a.rb", root))
    end
  end

  def test_a_stored_file_that_is_no_string_does_not_stop_the_diff
    delta = Mutineer::Baseline.new(baseline_doc(%w[old], file: 5)).diff(agg(Mutineer::Result.killed))
    assert_empty delta.unverified_survivors
  end

  # The byte itself: a deleted file with such a name still counts as deleted,
  # and a name that holds the text \xNN is that file.
  def test_disk_path_reads_the_escape_only_when_the_stored_name_is_missing
    base = Mutineer::Baseline.new(baseline_doc([]))
    Dir.mktmpdir do |root|
      assert_equal "caf\xE9.rb".b, base.send(:disk_path, "caf\\xE9.rb", root)
      assert_equal "é\xFF.rb".b, base.send(:disk_path, "é\\xFF.rb", root)
      assert_equal "a\\x00.rb", base.send(:disk_path, "a\\x00.rb", root)
      assert_equal "\\x7Ea.rb", base.send(:disk_path, "\\x7Ea.rb", root)
      File.write(File.join(root, "a\\x2Erb"), "")
      assert_equal "a\\x2Erb", base.send(:disk_path, "a\\x2Erb", root)
    end
    assert_nil selection_delta({ sources: ["a.rb", "caf\\xE9.rb"], operators: %w[arithmetic] }).selection_gap
  end

  # #651: the selections that keep the score check.
  def test_a_selection_that_covers_the_baseline_keeps_the_score_check
    {
      "operators in another order" => [{ sources: %w[a.rb], operators: %w[comparison arithmetic] },
                                       { operators: %w[arithmetic comparison] }],
      "a deleted baseline source" => [{ sources: %w[a.rb gone.rb], operators: %w[arithmetic] }, {}],
      "a baseline source that pairing dropped" => [{ sources: %w[a.rb b.rb], operators: %w[arithmetic] },
                                                   { unpaired: %w[b.rb] }],
      "one more source in this run" => [{ sources: %w[a.rb], operators: %w[arithmetic] }, { sources: %w[a.rb b.rb] }],
      "a baseline with no lists" => [{}, {}],
      "lists of another form" => [{ sources: "b.rb", operators: [1] }, {}],
      "a caller that gives no selection" => [{ sources: %w[b.rb], operators: %w[comparison] },
                                             { sources: nil, operators: nil }]
    }.each do |name, (stored, run)|
      delta = selection_delta(stored, run)
      assert_nil delta.selection_gap, name
      assert delta.score_drop, name
    end
  end

  # #651: --since and --only have their own causes; a missing score does not
  # hide the gap.
  def test_the_selection_gap_is_about_the_selection_only
    stored = { sources: %w[a.rb b.rb], operators: %w[comparison] }
    [{ partial: true }, { scoped: true }].each do |run|
      delta = selection_delta(stored, run)
      assert_nil delta.selection_gap, run.inspect
      refute delta.score_comparable, run.inspect
    end

    delta = selection_delta(stored, results: [Mutineer::Result.no_coverage])
    assert_nil delta.score_after
    refute_nil delta.selection_gap
    refute delta.score_comparable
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

  # Such a path raises in #diff, after all the mutants ran.
  def test_load_refuses_a_path_with_a_nul_byte
    [baseline_doc(%w[aaa], sources: ["lib/a\0.rb"]), baseline_doc(%w[aaa], file: "lib/a\0.rb")].each do |doc|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "base.json")
        File.write(path, JSON.generate(doc))
        error = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
        assert_includes error.message, "a file path has a NUL byte"
      end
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

  # #652: a --fail-fast or --only run can leave out survivors, and each one
  # would read as new in the next run. The way out must name both the flags and
  # the config keys, or a project with `baseline:` set goes in a circle.
  def test_load_refuses_a_partial_report_as_baseline
    Dir.mktmpdir do |dir|
      path = File.join(dir, "partial.json")
      File.write(path, JSON.generate(baseline_doc(%w[aaa], score: 90.0, partial: true)))
      err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
      assert_includes err.message, "#{path} was written by a --fail-fast or --only run"
      ["take the baseline key out of .mutineer.yml", "--no-since", "--no-fail-fast", "no only: key"].each do |step|
        assert_includes err.message, step
      end
    end
  end

  # Only the literal true marks a partial report, as for `scoped`. An absent
  # key is a report from a build before #652.
  def test_load_accepts_a_report_that_is_not_marked_partial
    Dir.mktmpdir do |dir|
      path = File.join(dir, "full.json")
      [nil, false, "true"].each do |partial|
        File.write(path, JSON.generate(baseline_doc(%w[aaa], score: 90.0, partial: partial)))
        assert_equal 90.0, Mutineer::Baseline.load(path).score, partial.inspect
      end
    end
  end

  # A summary that is not a mapping once raised a TypeError.
  def test_load_refuses_a_summary_that_is_not_a_mapping
    Dir.mktmpdir do |dir|
      path = File.join(dir, "list.json")
      [[], "text", 3].each do |summary|
        File.write(path, JSON.generate(baseline_doc([]).merge("summary" => summary)))
        err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
        assert_includes err.message, "has no summary.id_format", summary.inspect
      end
    end
  end

  # A merged kill matrix lists no survivors, so it cannot stand for a run.
  def test_load_refuses_a_merged_kill_matrix_as_baseline
    Dir.mktmpdir do |dir|
      path = File.join(dir, "merged.json")
      File.write(path, JSON.generate({ "schema_version" => "2.0", "merged_matrix" => true,
                                       "summary" => { "id_format" => 3 }, "matrix" => {} }))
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

    assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"] # 2.0 = baseline completeness, fixed_survivors corrected; 1.14 = narrowed_clean_failed; 1.12 = tests_narrowed; 1.11 = diff on killed, unplaceable, ran_at_load, timing, seconds; 1.10 = unmutated_subjects, killed[], no_verdict operator/token; 1.9 = declined
    assert doc["baseline"]["regressed"]
    assert_equal 1, doc["baseline"]["new_survivors"].size
    assert_equal "ccc", doc["baseline"]["new_survivors"].first["id"]
    # Additive comparability marker: no score on this baseline doc, so the two
    # scores must not be rendered as a comparison.
    assert_equal false, doc["baseline"]["score_comparable"]
  end

  # --- #126, 2.0: a baseline must carry summary.id_format ---

  def test_load_rejects_a_baseline_with_no_id_format
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.json")
      File.write(path, JSON.generate(baseline_doc(%w[old1], id_format: nil)))
      err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
      assert_equal "#{path} has no summary.id_format, so Mutineer 1.x wrote it. This version reads only " \
                   "id_format 3 (#508). Make a new baseline: run this version one time with no baseline (leave out " \
                   "--baseline, or take the baseline key out of .mutineer.yml for that run), with --no-since " \
                   "and --no-fail-fast, with no --only flag and no only: key, and with --format json " \
                   "--output <new file>.", err.message
    end
  end

  def test_load_rejects_an_id_format_other_than_this_version
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.json")
      File.write(path, JSON.generate(baseline_doc(%w[old1], id_format: 2)))
      err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
      assert_includes err.message, "#{path} has summary.id_format 2, so Mutineer 1.x wrote it."
      assert_includes err.message, "id_format 3 (#508)"
    end
  end

  # A future format, or a value 1.x never wrote, is not described as a 1.x report.
  def test_load_does_not_call_another_id_format_a_1_x_report
    Dir.mktmpdir do |dir|
      path = File.join(dir, "base.json")
      [4, "2"].each do |format|
        File.write(path, JSON.generate(baseline_doc(%w[old1], id_format: format)))
        err = assert_raises(Mutineer::ConfigError) { Mutineer::Baseline.load(path) }
        refute_includes err.message, "Mutineer 1.x wrote it"
        assert_includes err.message, "#{path} has summary.id_format #{format.inspect}."
        assert_includes err.message, "id_format 3 (#508)"
      end
    end
  end

  # A survivor is matched on its current id only.
  def test_diff_matches_survivors_on_the_current_id_only
    base = Mutineer::Baseline.new(baseline_doc(%w[old1]))
    delta = base.diff(agg(survivor("new1")))
    assert_equal %w[new1], delta.new_survivors.map(&:id)
    assert_equal %w[old1], delta.fixed_survivors.map { |h| h["id"] }
    refute Mutineer::Baseline::Delta.members.include?(:legacy_matches)
  end

  # --- #283 / #286: a stored survivor is fixed only when this run decided it ---

  # A current result with the given status for a stored survivor's mutant.
  def as_status(status, id)
    Mutineer::Result.new(status: status).with(subject: subject, mutation: mutation_at(">=", ">", :comparison), id: id)
  end

  def unverified(delta) = delta.unverified_survivors.map { |h| [h["id"], h["status"]] }

  # AE1: a broken run errors every stored survivor. None is fixed, the run is
  # incomplete, and regressed keeps its meaning (no new survivor, no drop).
  def test_errored_baseline_survivors_are_unverified_not_fixed
    base = Mutineer::Baseline.new(baseline_doc(%w[a b]))
    delta = base.diff(agg(as_status(:error, "a"), as_status(:error, "b"),
                          Mutineer::Result.killed, Mutineer::Result.killed))

    assert_empty delta.fixed_survivors
    assert_equal [%w[a error], %w[b error]], unverified(delta)
    assert delta.incomplete
    refute delta.regressed
  end

  # AE2: one error in a complete run is unverified; the kill is a real fix.
  def test_one_errored_survivor_in_a_complete_run_is_unverified_and_does_not_regress
    base = Mutineer::Baseline.new(baseline_doc(%w[a b]))
    delta = base.diff(agg(as_status(:error, "a"), as_status(:killed, "b"),
                          *Array.new(20) { Mutineer::Result.killed }))

    assert_equal %w[b], delta.fixed_survivors.map { |h| h["id"] }
    assert_equal [%w[a error]], unverified(delta)
    refute delta.incomplete
    refute delta.regressed
  end

  # AE3 (#286): its tests ran and passed, so ran_at_load is not a fix.
  def test_ran_at_load_baseline_survivor_is_unverified_not_fixed
    base = Mutineer::Baseline.new(baseline_doc(%w[a]))
    delta = base.diff(agg(as_status(:ran_at_load, "a"), Mutineer::Result.killed))

    assert_empty delta.fixed_survivors
    assert_equal [%w[a ran_at_load]], unverified(delta)
  end

  # It lost its covering test: not a fix either.
  def test_no_coverage_baseline_survivor_is_unverified_not_fixed
    base = Mutineer::Baseline.new(baseline_doc(%w[a]))
    delta = base.diff(agg(as_status(:no_coverage, "a"), Mutineer::Result.killed))

    assert_empty delta.fixed_survivors
    assert_equal [%w[a no_coverage]], unverified(delta)
  end

  # A timeout or an uncapturable mutant has no verdict either: not a fix.
  def test_timeout_and_uncapturable_baseline_survivors_are_unverified_not_fixed
    base = Mutineer::Baseline.new(baseline_doc(%w[a b]))
    delta = base.diff(agg(as_status(:timeout, "a"), as_status(:uncapturable, "b"),
                          *Array.new(20) { Mutineer::Result.killed }))

    assert_empty delta.fixed_survivors
    assert_equal [%w[a timeout], %w[b uncapturable]], unverified(delta)
  end

  # The user decided it is equivalent, so it stays fixed.
  def test_ignored_baseline_survivor_still_counts_as_fixed
    base = Mutineer::Baseline.new(baseline_doc(%w[a]))
    delta = base.diff(agg(as_status(:ignored, "a"), Mutineer::Result.killed))

    assert_equal %w[a], delta.fixed_survivors.map { |h| h["id"] }
    assert_empty delta.unverified_survivors
  end

  def test_scoped_diff_lists_unverified_survivors_but_no_fixed_ones
    base = Mutineer::Baseline.new(baseline_doc(%w[a b]))
    delta = base.diff(agg(as_status(:error, "a"), Mutineer::Result.killed), scoped: true)

    assert_empty delta.fixed_survivors
    assert_equal [%w[a error]], unverified(delta)
  end

  # An errored survivor stored under an old id is not matched (2.0): the
  # stored id is absent from the run, so it reads as fixed, never as unverified.
  def test_errored_survivor_under_an_old_id_is_not_matched
    base = Mutineer::Baseline.new(baseline_doc(%w[old1]))
    delta = base.diff(agg(as_status(:error, "new1"), Mutineer::Result.killed))

    assert_equal %w[old1], delta.fixed_survivors.map { |h| h["id"] }
    assert_empty unverified(delta)
  end

  # AE4: one error among many kills is noise, not an incomplete run.
  def test_single_error_among_many_kills_does_not_regress
    base = Mutineer::Baseline.new(baseline_doc([]))
    delta = base.diff(agg(Mutineer::Result.error, *Array.new(50) { Mutineer::Result.killed }))

    refute delta.incomplete
    refute delta.regressed
  end

  def test_human_report_names_unverified_survivors_and_an_incomplete_run
    base = Mutineer::Baseline.new(baseline_doc(%w[a b]))
    results = [as_status(:error, "a"), as_status(:error, "b"), Mutineer::Result.killed, Mutineer::Result.killed]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "2 baseline survivors not decided this run (not killed, survived or ignored), " \
                          "so not counted as fixed:"
    assert_includes text, "  ? Pricing#total (#{FILE}:3) comparison [error]"
    assert_includes text, "incomplete run: 2 of 4 attempted mutants produced no verdict"
    assert_includes text, "INCOMPLETE vs baseline (too many mutants produced no verdict; see no_verdict[])"
    refute_includes text, "OK: no regression"
  end

  # Nothing was scored: the verdict names that, not a no-verdict share.
  def test_human_report_names_a_nil_score_incomplete_run
    base = Mutineer::Baseline.new(baseline_doc(%w[a]))
    results = [as_status(:error, "a")]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "INCOMPLETE vs baseline (nothing could be scored; see no_verdict[])"
  end

  def test_human_report_names_both_a_regression_and_an_incomplete_run
    base = Mutineer::Baseline.new(baseline_doc([]))
    results = [Mutineer::Result.error, Mutineer::Result.error, Mutineer::Result.killed, survivor("ccc")]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "REGRESSION and INCOMPLETE vs baseline (read no_verdict[] first)"
  end

  def test_human_report_says_when_nothing_could_be_scored
    base = Mutineer::Baseline.new(baseline_doc(%w[a]))
    results = [as_status(:error, "a")]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "incomplete run: nothing could be scored (1 errored)"
  end

  def test_human_report_uses_the_singular_for_one_unverified_survivor
    base = Mutineer::Baseline.new(baseline_doc(%w[a b]))
    results = [as_status(:error, "a"), as_status(:killed, "b"), *Array.new(20) { Mutineer::Result.killed }]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "1 baseline survivor not decided this run"
    refute_includes text, "incomplete run:"
    assert_includes text, "OK: no regression vs baseline"
  end

  def test_human_report_caps_the_unverified_list
    ids = Array.new(21) { |i| "s#{i}" }
    base = Mutineer::Baseline.new(baseline_doc(ids))
    results = ids.map { |id| as_status(:error, id) }
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_equal 20, text.lines.count { |l| l.start_with?("  ? ") }
    assert_includes text, "  and 1 more (see baseline.unverified_survivors in --format json)"
  end

  # A hand-edited baseline can lack a field; the list still renders.
  def test_human_report_renders_an_unverified_survivor_with_missing_fields
    doc = baseline_doc(%w[a])
    doc["survivors"].first.delete("subject")
    doc["survivors"].first.delete("line")
    base = Mutineer::Baseline.new(doc)
    results = [as_status(:error, "a"), *Array.new(20) { Mutineer::Result.killed }]
    text = render(results, base.diff(agg(*results)), format: "human")

    assert_includes text, "  ?  (#{FILE}:) comparison [error]"
  end

  def test_json_baseline_block_carries_unverified_survivors_and_incomplete
    base = Mutineer::Baseline.new(baseline_doc(%w[b a]))
    results = [as_status(:error, "a"), as_status(:error, "b"), Mutineer::Result.killed, Mutineer::Result.killed]
    doc = JSON.parse(render(results, base.diff(agg(*results)), format: "json"))

    assert_equal true, doc["baseline"]["incomplete"]
    assert_equal false, doc["baseline"]["regressed"]
    assert_empty doc["baseline"]["fixed_survivors"]
    assert_equal %w[a b], doc["baseline"]["unverified_survivors"].map { |h| h["id"] }
    assert_equal({ "subject" => "Pricing#total", "file" => FILE, "line" => 3, "operator" => "comparison",
                   "id" => "a", "status" => "error" }, doc["baseline"]["unverified_survivors"].first)
  end

  # Baseline is side-effect free: it never prints, the CLI owns every warning.
  def test_diff_prints_nothing
    base = Mutineer::Baseline.new(baseline_doc(%w[aaa old1], score: 80.0))
    assert_silent do
      base.diff(agg(survivor("aaa")))
      base.diff(agg(survivor("new1")))
    end
  end

  # Schema-safety: with no baseline, the doc has no `baseline` key (additive only).
  def test_no_baseline_key_without_baseline
    doc = JSON.parse(render([survivor("ccc")], nil, format: "json"))
    refute doc.key?("baseline")
  end

  # --- #343 limit 3: the score-drop check uses the exact counts ---

  # A stored report with the given counts; its survivors are s0..s(survived - 1).
  def counted_doc(killed, survived)
    score = (killed.to_f / (killed + survived) * 100).round(1)
    { "schema_version" => "1.11",
      "summary" => { "score" => score, "killed" => killed, "survived" => survived },
      "survivors" => Array.new(survived) { |i| { "id" => "s#{i}", "file" => FILE, "operator" => "comparison" } } }
  end

  # A run with `killed` kills and the stored survivors s0..s(survived - 1).
  # `located` gives each survivor a subject, which a rendered report needs.
  def counted_run(killed, survived, located: false)
    agg(*Array.new(killed) { Mutineer::Result.killed },
        *Array.new(survived) { |i| located ? survivor("s#{i}") : Mutineer::Result.survived.with(id: "s#{i}") })
  end

  def test_a_drop_smaller_than_the_rounding_is_a_score_drop
    delta = Mutineer::Baseline.new(counted_doc(9990, 10)).diff(counted_run(9980, 10))

    assert_equal [99.9, 99.9], [delta.score_before, delta.score_after]
    assert delta.score_drop, "99.9000 -> 99.8999 is a drop"
    assert delta.regressed
    assert_empty delta.new_survivors, "the drop is the only cause"
  end

  def test_a_drop_inside_epsilon_is_not_a_score_drop_when_the_rounded_scores_differ_more
    delta = Mutineer::Baseline.new(counted_doc(9066, 1000)).diff(counted_run(9050, 1000), epsilon: 0.05)

    assert_equal [90.1, 90.0], [delta.score_before, delta.score_after]
    refute delta.score_drop, "90.0656 -> 90.0498 drops 0.016, inside 0.05"
    refute delta.regressed
  end

  def test_score_drop_matches_the_exact_rule_for_many_counts
    [1, 7, 10, 333, 1000].each do |s|
      [1, 9, 99, 999].each do |big_k|
        base = Mutineer::Baseline.new(counted_doc(big_k, s))
        ((big_k - 4).clamp(0, nil)..(big_k + 1)).each do |k|
          run = counted_run(k, s)
          [0.0, 0.05, 0.1, 1.0].each do |eps|
            want = Rational(k * 100, k + s) < Rational(big_k * 100, big_k + s) - eps.to_s.to_r
            assert_equal want, base.diff(run, epsilon: eps).score_drop, "K=#{big_k} k=#{k} s=#{s} eps=#{eps}"
          end
        end
      end
    end
  end

  def test_equal_ratios_with_different_counts_are_not_a_drop
    refute Mutineer::Baseline.new(counted_doc(2, 4)).diff(counted_run(1, 2)).score_drop, "1 of 3 equals 2 of 6"
  end

  def test_a_baseline_with_no_counts_compares_the_rounded_scores
    run = counted_run(9980, 10)
    hand_made = Mutineer::Baseline.new(counted_doc(9990, 10).tap { |d| d["summary"] = { "score" => 99.9 } })
    refute hand_made.diff(run).score_drop, "rounded 99.9 -> 99.9, as before #343"

    dropped = Mutineer::Baseline.new(counted_doc(9990, 10).tap { |d| d["summary"] = { "score" => 100.0 } })
    assert dropped.diff(run).score_drop
  end

  def test_human_report_explains_a_drop_that_the_rounded_scores_do_not_show
    hidden = "less than the rounding shows; the check uses the exact counts"
    run = counted_run(9980, 10, located: true)
    out = StringIO.new
    Mutineer::Reporter.new(run, { FILE => SRC }).report(out: out, err: StringIO.new, format: "human",
                                           baseline: Mutineer::Baseline.new(counted_doc(9990, 10)).diff(run))
    assert_includes out.string, "score dropped 99.9% -> 99.9% (#{hidden})"

    run = counted_run(889, 111, located: true)
    out = StringIO.new
    Mutineer::Reporter.new(run, { FILE => SRC }).report(out: out, err: StringIO.new, format: "human",
                                           baseline: Mutineer::Baseline.new(counted_doc(900, 100)).diff(run))
    assert_includes out.string, "score dropped 90.0% -> 88.9%\n"
    refute_includes out.string, hidden
  end

  # --- #343 limit 1: an absent survivor with a path from another machine ---

  FOREIGN = "/home/runner/work/app/app/lib/a.rb"

  def twenty_kills = Array.new(20) { Mutineer::Result.killed }

  def test_an_absent_survivor_with_a_path_from_another_machine_is_foreign_path
    Dir.mktmpdir do |root|
      delta = Mutineer::Baseline.new(baseline_doc(%w[gone], file: FOREIGN))
                                .diff(agg(*twenty_kills), sources: ["lib/a.rb"], operators: %w[comparison],
                                                          project_root: root)

      assert_empty delta.fixed_survivors
      assert_equal [%w[gone foreign_path]], unverified(delta)
      refute delta.regressed
    end
  end

  def test_a_killed_survivor_with_a_foreign_path_is_still_fixed
    Dir.mktmpdir do |root|
      delta = Mutineer::Baseline.new(baseline_doc(%w[k], file: FOREIGN))
                                .diff(agg(as_status(:killed, "k")), sources: ["lib/a.rb"], project_root: root)

      assert_equal %w[k], delta.fixed_survivors.map { |h| h["id"] }
      assert_empty delta.unverified_survivors
    end
  end

  def test_a_selected_source_outside_the_project_counts_as_fixed
    Dir.mktmpdir do |outside|
      path = File.join(outside, "a.rb")
      File.write(path, SRC)
      Dir.mktmpdir do |root|
        delta = Mutineer::Baseline.new(baseline_doc(%w[gone], file: path))
                                  .diff(agg(*twenty_kills), sources: [path], project_root: root)

        assert_equal %w[gone], delta.fixed_survivors.map { |h| h["id"] }
      end
    end
  end

  def test_an_existing_unselected_file_outside_the_project_is_not_run
    Dir.mktmpdir do |outside|
      path = File.join(outside, "a.rb")
      File.write(path, SRC)
      Dir.mktmpdir do |root|
        delta = Mutineer::Baseline.new(baseline_doc(%w[gone], file: path))
                                  .diff(agg(*twenty_kills), sources: ["lib/a.rb"], project_root: root)

        assert_equal [%w[gone not_run]], unverified(delta)
      end
    end
  end

  def test_a_foreign_path_in_a_partial_or_empty_run_is_not_run
    Dir.mktmpdir do |root|
      base = Mutineer::Baseline.new(baseline_doc(%w[gone], file: FOREIGN))

      partial = base.diff(agg(*twenty_kills), partial: true, sources: ["lib/a.rb"], project_root: root)
      empty = base.diff(agg, sources: ["lib/a.rb"], project_root: root)

      assert_equal [%w[gone not_run]], unverified(partial)
      assert_equal [%w[gone not_run]], unverified(empty)
    end
  end

  def test_a_foreign_path_with_an_unselected_operator_is_not_run
    Dir.mktmpdir do |root|
      delta = Mutineer::Baseline.new(baseline_doc(%w[gone], file: FOREIGN))
                                .diff(agg(*twenty_kills), sources: ["lib/a.rb"], operators: %w[arithmetic],
                                                          project_root: root)

      assert_equal [%w[gone not_run]], unverified(delta)
    end
  end

  def test_direct_callers_without_selections_keep_their_answer
    Dir.mktmpdir do |root|
      delta = Mutineer::Baseline.new(baseline_doc(%w[gone], file: FOREIGN)).diff(agg(*twenty_kills), project_root: root)

      assert_equal %w[gone], delta.fixed_survivors.map { |h| h["id"] }
    end
  end

  def test_human_report_explains_foreign_path
    hint = "foreign_path: the stored path is outside this project, so this run cannot check it. " \
           "Write a new baseline from this checkout."
    Dir.mktmpdir do |root|
      results = [*twenty_kills, survivor("kept")]
      foreign = Mutineer::Baseline.new(baseline_doc(%w[kept gone1 gone2], file: FOREIGN))
                                  .diff(agg(*results), sources: ["lib/a.rb"], project_root: root)
      text = render(results, foreign, format: "human")
      assert_equal 1, text.scan(hint).size, text

      results = [Mutineer::Result.error, survivor("aaa")]
      other = Mutineer::Baseline.new(baseline_doc(%w[aaa bbb])).diff(agg(*results), partial: true)
      refute_includes render(results, other, format: "human"), hint
    end
  end

  # --- #566: a dropped repeat of an edit names the same mutant ---

  # A baseline doc whose one survivor lists `copies` (dropped repeats of its edit).
  def copies_doc(id, copies, diff: EDIT)
    doc = baseline_doc([id], diff: diff)
    doc["survivors"][0]["copies"] = copies
    doc
  end

  # The diff a stored `copies` link needs as evidence (Devin on #653).
  EDIT = "--- a/pricing.rb\n+++ b/pricing.rb\n@@ -3 +3 @@\n-    a >= b\n+    a > b\n"

  # Every current result shows EDIT, at the given hunk line.
  def same_diff(line = 3) = ->(_result) { EDIT.sub("-3 +3", "-#{line} +#{line}") }

  def baseline_lists(delta)
    [delta.new_survivors.map(&:id), delta.fixed_survivors.map { |h| h["id"] }, unverified(delta)]
  end

  # Case A of #566: the baseline ran the dropped copy, this run keeps the other.
  # The issue's form (a report from before 1.8.0 holds both ids) gives the same answer.
  def test_a_stored_id_dropped_as_a_repeat_of_a_current_survivor_is_not_fixed_and_not_new
    [%w[copy], %w[kept copy]].each do |ids|
      delta = Mutineer::Baseline.new(baseline_doc(ids, diff: EDIT)).diff(agg(survivor("kept")),
                                                                         copies: { "kept" => ["copy"] }, diff_of: same_diff)

      assert_equal [[], [], []], baseline_lists(delta), ids.inspect
      refute delta.regressed, ids.inspect
    end
  end

  # Case B of #566: the stored report lists the link, this run kept the other copy.
  def test_a_current_id_in_a_stored_copies_list_is_not_new
    delta = Mutineer::Baseline.new(copies_doc("kept", ["copy"])).diff(agg(survivor("copy")), diff_of: same_diff)

    assert_equal [[], [], []], baseline_lists(delta)
    refute delta.regressed
  end

  def test_two_reports_that_kept_different_copies_match_through_a_shared_copy
    delta = Mutineer::Baseline.new(copies_doc("a", ["c"])).diff(agg(survivor("b")), copies: { "b" => ["c"] },
                                                                         diff_of: same_diff)

    assert_equal [[], [], []], baseline_lists(delta)
  end

  # Test the rule: for each status, a stored copy gets the verdict its kept
  # mutant would get under its own id.
  def test_a_stored_copy_gets_the_verdict_of_its_kept_mutant
    %i[killed ignored survived error timeout no_coverage ran_at_load unplaceable uncapturable skipped].each do |status|
      current = agg(as_status(status, "kept"))
      [false, true].each do |partial|
        label = "#{status} partial=#{partial}"
        direct = Mutineer::Baseline.new(baseline_doc(%w[kept])).diff(current, partial: partial)
        linked = Mutineer::Baseline.new(baseline_doc(%w[copy], diff: EDIT))
                                   .diff(current, partial: partial, copies: { "kept" => ["copy"] }, diff_of: same_diff)

        assert_equal direct.fixed_survivors.size, linked.fixed_survivors.size, label
        assert_equal direct.unverified_survivors.map { |h| h["status"] },
                     linked.unverified_survivors.map { |h| h["status"] }, label
        assert_equal direct.new_survivors.map(&:id), linked.new_survivors.map(&:id), label
      end
    end
    # The partial fixed path, named: a killed kept copy fixes the stored copy.
    partial = Mutineer::Baseline.new(baseline_doc(%w[copy], diff: EDIT))
                                .diff(agg(as_status(:killed, "kept")), partial: true, copies: { "kept" => ["copy"] },
                                                                       diff_of: same_diff)
    assert_equal ["copy"], partial.fixed_survivors.map { |h| h["id"] }
  end

  # The safe side: a stored edit that still survives under one of its ids is
  # never listed as fixed, even when another of its ids was killed.
  def test_a_stored_survivor_still_survives_when_one_of_its_ids_survives
    delta = Mutineer::Baseline.new(copies_doc("x", ["y"])).diff(agg(as_status(:killed, "x"), survivor("y")),
                                                                        diff_of: same_diff)

    assert_empty delta.fixed_survivors
    assert_empty delta.new_survivors
    assert_empty delta.unverified_survivors
  end

  def test_a_stored_survivor_is_unverified_when_one_of_its_ids_is_undecided
    delta = Mutineer::Baseline.new(copies_doc("x", ["y"])).diff(agg(as_status(:killed, "x"), as_status(:error, "y")),
                                                                        diff_of: same_diff)

    assert_equal [%w[x error]], unverified(delta)
    assert_empty delta.fixed_survivors
  end

  # Devin on #653: a stored copy id is old evidence. The source changed from
  # `" "` to `""`, and MutantId gives the new insertion the id of the old
  # deletion. A different diff, or no diff, must not hide the new survivor.
  def test_a_stored_copy_id_with_a_different_edit_is_a_new_survivor
    other = ->(_result) { EDIT.sub("+    a > b", "+    a == b") }
    [[EDIT, other], [EDIT, nil], [nil, same_diff]].each do |diff, diff_of|
      delta = Mutineer::Baseline.new(copies_doc("kept", ["copy"], diff: diff)).diff(agg(survivor("copy")),
                                                                                   diff_of: diff_of)

      assert_equal [["copy"], ["kept"], []], baseline_lists(delta), [diff, diff_of].inspect
      assert delta.regressed
    end
  end

  # cubic on #653: the same edit at another occurrence (another `@@` site) is
  # another mutant. A line shift looks the same, so it reads as new too (the
  # safe side).
  def test_a_stored_copy_id_with_the_same_edit_at_another_site_is_a_new_survivor
    delta = Mutineer::Baseline.new(copies_doc("kept", ["copy"])).diff(agg(survivor("copy")), diff_of: same_diff(9))

    assert_equal [["copy"], ["kept"], []], baseline_lists(delta)
    assert delta.regressed
  end

  # cubic on #653: a stored survivor's own id that this run only dropped as a
  # repeat of another result is an alias, not that result's id. It needs the
  # same diff, site included, like a stored copies link.
  def test_a_stored_own_id_reached_only_through_this_runs_copies_needs_the_same_diff
    [nil, same_diff(9), ->(_result) { EDIT.sub("+    a > b", "+    a == b") }].each do |diff_of|
      delta = Mutineer::Baseline.new(baseline_doc(%w[copy], diff: EDIT))
                                .diff(agg(survivor("kept")), copies: { "kept" => ["copy"] }, diff_of: diff_of)

      assert_equal [["kept"], ["copy"], []], baseline_lists(delta), diff_of.inspect
      assert delta.regressed
    end
  end

  # The stored survivor's own id needs no diff evidence.
  def test_a_stored_survivor_own_id_matches_without_a_diff
    delta = Mutineer::Baseline.new(copies_doc("kept", ["copy"], diff: nil)).diff(agg(survivor("kept")))

    assert_equal [[], [], []], baseline_lists(delta)
  end

  def test_a_stored_copies_value_that_is_not_a_list_is_ignored
    current = agg(survivor("copy"), as_status(:killed, "kept"))
    expected = baseline_lists(Mutineer::Baseline.new(baseline_doc(%w[kept])).diff(current))

    [nil, "copy", { "copy" => true }, 1].each do |value|
      delta = Mutineer::Baseline.new(copies_doc("kept", value)).diff(current)

      assert_equal expected, baseline_lists(delta), value.inspect
    end
  end

  def test_a_copy_of_a_mutant_that_did_not_run_is_not_run_in_a_partial_run
    delta = Mutineer::Baseline.new(baseline_doc(%w[copy])).diff(agg(as_status(:killed, "other")), partial: true,
                                                                                                   copies: { "kept" => ["copy"] })

    assert_equal [%w[copy not_run]], unverified(delta)
  end
end
