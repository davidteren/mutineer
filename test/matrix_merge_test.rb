# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "stringio"
require "tmpdir"

# `mutineer matrix merge` writes one kill matrix over the reports of several
# --matrix runs, and refuses every report it cannot merge soundly.
class MatrixMergeTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  BIN = File.join(ROOT, "bin", "mutineer")

  A = ["a_test.rb", "ATest#test_a", "ATest#test_a"].freeze
  B = ["b_test.rb", "BTest#test_b", "BTest#test_b"].freeze
  C = ["c_test.rb", "CTest#test_c", "CTest#test_c"].freeze

  # A --matrix report as a run writes it, from rows given as
  # `[id, killers, complete]` and the report's blind tests. Each row's file
  # is the id's file, so reports keep their rows apart.
  def report(rows, blind: [], tests: nil)
    tests ||= (rows.flat_map { |_id, killers, _complete| killers } + blind).uniq.sort
    index = tests.each_with_index.to_h
    test_json = ->(test) { { "file" => test[0], "name" => test[1], "id" => test[2] } }
    {
      "schema_version" => "2.0",
      "summary" => { "id_format" => 3, "total" => rows.size, "score" => 100.0 },
      "survivors" => [],
      "matrix" => {
        "complete" => rows.all? { |_id, _killers, complete| complete },
        "tests" => tests.map { |t| test_json.call(t).merge("kills" => rows.count { |_, k, _| k.include?(t) }) },
        "mutants" => rows.map do |id, killers, complete|
          { "subject" => "Calc#add", "file" => "lib/#{id}.rb", "line" => 3, "operator" => "arithmetic",
            "id" => id, "status" => killers.empty? ? "survived" : "killed",
            "killed_by" => killers.map { |t| index.fetch(t) }.sort, "ran" => tests.size, "complete" => complete }
        end,
        "blind" => blind.map(&test_json),
        "redundant" => []
      }
    }
  end

  # Runs the merge over `docs`, each written to its own file named by its key.
  # @return [Array(Integer, String, String)] exit code, stdout and stderr.
  def merge(docs)
    Dir.mktmpdir("mutineer-merge") do |dir|
      paths = docs.map do |name, doc|
        path = File.join(dir, name)
        File.write(path, doc.is_a?(String) ? doc : JSON.generate(doc))
        path
      end
      out = StringIO.new
      err = StringIO.new
      code = Mutineer::MatrixMerge.run(paths, out: out, err: err)
      [code, out.string, err.string]
    end
  end

  # The merged `matrix` block of a merge that must succeed.
  def merged_matrix(docs)
    code, out, err = merge(docs)
    assert_equal 0, code, err
    JSON.parse(out).fetch("matrix")
  end

  def names(tests) = tests.map { |t| t["name"] }

  def test_a_test_blind_in_one_report_and_a_killer_in_another_is_not_blind
    matrix = merged_matrix("one.json" => report([["m1", [B], true]], blind: [A]),
                           "two.json" => report([["m2", [A], true]], blind: [B]))
    assert_empty matrix["blind"]
    assert_equal [1, 1], matrix["tests"].map { |t| t["kills"] }
  end

  def test_a_test_blind_in_one_report_that_kills_nowhere_stays_blind
    matrix = merged_matrix("one.json" => report([["m1", [B], true]], blind: [A]),
                           "two.json" => report([["m2", [B], false]], tests: [A, B]))
    assert_equal ["ATest#test_a"], names(matrix["blind"])
  end

  def test_a_redundant_test_that_is_the_only_killer_elsewhere_is_not_redundant
    matrix = merged_matrix("one.json" => report([["m1", [A, B], true]]),
                           "two.json" => report([["m2", [A], true]]))
    assert_equal ["BTest#test_b"], names(matrix["redundant"])
  end

  # Kills in an incomplete row did happen, so they count, and the merge is
  # complete only when every row is.
  def test_an_incomplete_row_leaves_the_merge_incomplete_and_its_kills_count
    matrix = merged_matrix("one.json" => report([["m1", [A], false]]),
                           "two.json" => report([["m2", [A, B], true]]))
    refute matrix["complete"]
    assert_equal({ "ATest#test_a" => 2, "BTest#test_b" => 1 }, matrix["tests"].to_h { |t| [t["name"], t["kills"]] })
    assert_equal ["BTest#test_b"], names(matrix["redundant"])
  end

  # A test is its file and id; its name is display text that can differ
  # between reports, and the merge must not depend on which report came first.
  def test_a_test_named_differently_in_two_reports_is_one_test_with_the_name_that_sorts_first
    late = ["s_spec.rb", "is expected to eq 5", "./s_spec.rb[1:1]"]
    early = ["s_spec.rb", "is expected to eq -1", "./s_spec.rb[1:1]"]
    one = report([["m1", [late], true]])
    two = report([["m2", [early], true]])
    forward = merged_matrix("one.json" => one, "two.json" => two)
    backward = merged_matrix("two.json" => two, "one.json" => one)

    assert_equal [["s_spec.rb", "is expected to eq -1", "./s_spec.rb[1:1]", 2]],
                 forward["tests"].map(&:values)
    assert_equal forward, backward
  end

  # The merged document holds no run totals (#690): they do not add up across
  # runs.
  def test_the_merged_document_holds_only_the_version_the_marker_the_id_format_and_the_matrix
    code, out, err = merge("one.json" => report([["m1", [A], true]]), "two.json" => report([["m2", [B], true]]))
    assert_equal 0, code, err
    doc = JSON.parse(out)

    assert_equal %w[schema_version merged_matrix summary matrix], doc.keys
    assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"]
    assert_equal true, doc["merged_matrix"]
    assert_equal({ "id_format" => 3 }, doc["summary"])
    assert_equal %w[complete tests mutants blind redundant], doc["matrix"].keys
    assert_empty err
  end

  def test_rows_keep_their_fields_and_sort_by_file_line_operator_and_id
    matrix = merged_matrix("one.json" => report([["m2", [A], true]]), "two.json" => report([["m1", [B], true]]))
    assert_equal(%w[m1 m2], matrix["mutants"].map { |row| row["id"] })
    assert_equal({ "subject" => "Calc#add", "file" => "lib/m1.rb", "line" => 3, "operator" => "arithmetic",
                   "id" => "m1", "status" => "killed", "killed_by" => [1], "ran" => 1, "complete" => true },
                 matrix["mutants"].first)
  end

  # A run in which no mutant ran (a --since run whose diff touches none of its
  # sources, say) writes a matrix with no rows.
  def test_a_report_whose_matrix_has_no_rows_adds_nothing
    code, alone, err = merge("good.json" => good)
    assert_equal 0, code, err
    assert_equal [0, alone, ""], merge("empty.json" => report([]), "good.json" => good)
  end

  def test_merging_only_reports_with_no_rows_gives_the_matrix_of_a_run_over_no_mutants
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([]), {}, matrix: Mutineer::KillMatrix.new([]))
                      .report(out: out, err: StringIO.new, format: "json")
    assert_equal JSON.parse(out.string)["matrix"], merged_matrix("one.json" => report([]), "two.json" => report([]))
  end

  # --- refusals ------------------------------------------------------------

  # Asserts the merge exits 2, names the problem, and writes no matrix.
  def assert_refused(docs, *message)
    code, out, err = merge(docs)
    assert_equal 2, code, "expected a refusal: #{message.inspect}"
    assert_empty out
    message.each { |part| assert_includes err, part }
  end

  # Asserts the report check refuses `doc`, naming the problem.
  def assert_report_refused(doc, *message, label: nil)
    error = assert_raises(*[Mutineer::ConfigError, label].compact) { Mutineer::MatrixMerge::Report.from_doc("in.json", doc) }
    message.each { |part| assert_includes error.message, part, label }
  end

  def good = report([["m1", [A], true]])

  # A good report, changed by the block.
  def bad
    doc = good
    yield doc
    doc
  end

  def test_a_mutant_in_two_reports_is_refused_naming_the_id_and_both_files
    Dir.mktmpdir do |dir|
      one = File.join(dir, "one.json")
      two = File.join(dir, "two.json")
      File.write(one, JSON.generate(good))
      File.write(two, JSON.generate(report([["m1", [B], true]])))
      err = StringIO.new
      assert_equal 2, Mutineer::MatrixMerge.run([one, two], out: StringIO.new, err: err)
      assert_includes err.string, "mutant m1 is in both #{one} and #{two}"
    end
  end

  def test_a_mutant_listed_twice_in_one_report_is_refused
    assert_refused({ "one.json" => report([["m1", [A], true], ["m1", [B], true]]) }, "mutant m1 is twice in ")
  end

  def test_a_report_given_twice_is_refused
    Dir.mktmpdir do |dir|
      path = File.join(dir, "one.json")
      File.write(path, JSON.generate(good))
      err = StringIO.new
      assert_equal 2, Mutineer::MatrixMerge.run([path, path], out: StringIO.new, err: err)
      assert_includes err.string, "mutant m1 is twice in #{path}"
    end
  end

  def test_a_refused_report_stops_the_merge_with_exit_2_naming_its_file
    assert_refused({ "good.json" => good, "plain.json" => bad { |d| d.delete("matrix") } }, "plain.json has no matrix block")
  end

  def test_a_file_that_is_not_json_is_refused
    assert_refused({ "in.json" => "not json {" }, "in.json is not JSON")
  end

  def test_a_report_without_a_matrix_block_is_refused
    assert_report_refused(bad { |d| d.delete("matrix") }, "in.json has no matrix block", "--matrix")
  end

  def test_a_merged_report_is_refused
    merged = JSON.parse(JSON.generate(Mutineer::MatrixMerge.merge([Mutineer::MatrixMerge::Report.from_doc("one.json", good)])))
    assert_report_refused(merged, "in.json is a merged kill matrix")
  end

  # Each case breaks one thing docs/json-schema.md promises about a report.
  def test_each_malformed_report_is_refused_naming_the_problem
    {
      "a matrix that is not an object" => [bad { |d| d["matrix"] = [] }, "matrix that is not an object"],
      "a killer outside tests[]" => [bad { |d| d["matrix"]["mutants"][0]["killed_by"] = [1] },
                                     "1 in matrix.mutants[0].killed_by, which is not an index"],
      "a negative killer" => [bad { |d| d["matrix"]["mutants"][0]["killed_by"] = [-1] }, "not an index"],
      "a killer that is not an integer" => [bad { |d| d["matrix"]["mutants"][0]["killed_by"] = ["0"] },
                                            "not an index"],
      "one killer twice" => [bad { |d| d["matrix"]["mutants"][0]["killed_by"] = [0, 0] }, "names one killer twice"],
      "a test listed twice" => [bad { |d| d["matrix"]["tests"] << d["matrix"]["tests"][0].merge("name" => "x") },
                                "lists the test a_test.rb ATest#test_a 2 times"],
      "a blind test outside tests[]" => [bad { |d| d["matrix"]["blind"] = [{ "file" => "z.rb", "name" => "Z", "id" => "Z" }] },
                                         "lists z.rb Z in matrix.blind but not in matrix.tests"],
      "a redundant test outside tests[]" => [bad { |d| d["matrix"]["redundant"] = [{ "file" => "z.rb", "name" => "Z", "id" => "Z" }] },
                                             "in matrix.redundant but not in matrix.tests"],
      "a string count" => [bad { |d| d["matrix"]["mutants"][0]["ran"] = "1" }, %(matrix.mutants[0].ran "1", which should be a count)],
      "a string flag" => [bad { |d| d["matrix"]["complete"] = "true" }, "matrix.complete \"true\", which should be true or false"],
      "a row with no id" => [bad { |d| d["matrix"]["mutants"][0].delete("id") }, "matrix.mutants[0].id missing or null"],
      "a test with a number for a name" => [bad { |d| d["matrix"]["tests"][0]["name"] = 7 }, "matrix.tests[0].name 7"],
      "a test with an empty id" => [bad { |d| d["matrix"]["tests"][0]["id"] = "" },
                                    %(matrix.tests[0].id "", which should be a non-empty string)],
      "a row that is not an object" => [bad { |d| d["matrix"]["mutants"] = [1] }, "matrix.mutants[0] 1, which should be an object"],
      "tests that are not a list" => [bad { |d| d["matrix"]["tests"] = {} }, "matrix.tests {}, which should be a list"],
      "a 1.x report" => [bad { |d| d["schema_version"] = "1.13" },
                         %(has schema_version "1.13". matrix merge reads schema 2.x. ) +
                         "Run that job again with Mutineer 2.x (--matrix --format json)"],
      "a later major" => [bad { |d| d["schema_version"] = "3.0" }, %(schema_version "3.0")],
      "old-format ids" => [bad { |d| d["summary"].delete("id_format") }, "does not have summary.id_format 3"],
      "a summary that is a list" => [bad { |d| d["summary"] = [] }, "does not have summary.id_format 3"],
      "a summary that is text" => [bad { |d| d["summary"] = "2" }, "does not have summary.id_format 3"],
      "a document that is not an object" => [[], "is not a Mutineer JSON report"]
    }.each do |label, (doc, message)|
      assert_report_refused(doc, message, label: label)
    end
  end

  # A run's matrix.complete is true exactly when every row is complete.
  def test_a_matrix_whose_complete_does_not_follow_its_rows_is_refused
    assert_report_refused(bad { |d| d["matrix"]["complete"] = false },
                          "has matrix.complete false, but no row in matrix.mutants is incomplete")
    assert_report_refused(report([["m1", [A], false]]).tap { |d| d["matrix"]["complete"] = true },
                          "has matrix.complete true, but a row in matrix.mutants is incomplete")
    assert_report_refused(report([]).tap { |d| d["matrix"]["complete"] = false },
                          "has matrix.complete false, but no row in matrix.mutants is incomplete")
  end

  # A run's tests come from its rows, so a matrix with no rows lists none,
  # and so no blind or redundant test either.
  def test_a_report_with_no_rows_that_lists_tests_is_refused
    {
      "a test" => report([], tests: [A]),
      "a blind test" => report([], blind: [A]),
      "a redundant test" => report([], tests: [A]).tap { |d| d["matrix"]["redundant"] = d["matrix"]["tests"].map { |t| t.except("kills") } }
    }.each do |label, doc|
      assert_report_refused(doc, "in.json lists tests in matrix.tests but has no rows in matrix.mutants", label: label)
    end
  end

  # RSpec gives an example with no description and no matcher, in groups with
  # no description, an empty name, and a run writes it as it is.
  def test_a_test_with_an_empty_name_is_read
    unnamed = ["s_spec.rb", "", "./s_spec.rb[1:1]"]
    report = Mutineer::MatrixMerge::Report.from_doc("in.json", report([["m1", [unnamed], true]], blind: [A]))
    assert_equal [A, unnamed], report.tests
  end

  # Every 2.x report can hold the matrix, and later 2.x minors only add keys.
  def test_every_2_x_schema_is_read
    %w[2.0 2.1 2.10].each do |version|
      report = Mutineer::MatrixMerge::Report.from_doc("in.json", bad { |d| d["schema_version"] = version })
      assert_equal [["lib/m1.rb", "m1"]], report.rows.map { |row| [row[:file], row[:id]] }, version
    end
  end

  def test_a_missing_report_is_refused
    err = StringIO.new
    assert_equal 2, Mutineer::MatrixMerge.run(["/no/such/report.json"], out: StringIO.new, err: err)
    assert_includes err.string, "report not found: /no/such/report.json"
  end

  def test_matrix_without_merge_is_a_usage_error
    _, err, status = mutineer("matrix", "split", "report.json")
    assert_equal 2, status.exitstatus
    assert_includes err, "matrix takes one command, merge"
  end

  def test_an_unknown_option_is_a_usage_error
    err = StringIO.new
    assert_equal 2, Mutineer::MatrixMerge.run(["--frobnicate", "a.json"], out: StringIO.new, err: err)
    assert_includes err.string, "invalid option: --frobnicate"
  end

  # OptionParser's own --version knows no version here and exits 1.
  def test_version_prints_the_version_and_exits_zero
    out = StringIO.new
    exit_error = assert_raises(SystemExit) { Mutineer::MatrixMerge.run(["--version"], out: out, err: StringIO.new) }
    assert_equal 0, exit_error.status
    assert_equal "#{Mutineer::VERSION}\n", out.string
  end

  def test_no_report_is_a_usage_error
    err = StringIO.new
    assert_equal 2, Mutineer::MatrixMerge.run([], out: StringIO.new, err: err)
    assert_includes err.string, "Usage: mutineer matrix merge REPORT.json..."
  end

  # --- oracle: split runs merge to the run over every source ----------------
  # matrix_merge_spec.rb runs against three one-mutant sources. Run whole, and
  # split two and three ways, through bin/mutineer as a user would.
  FIXTURE = "test/fixtures/matrix_merge"
  SOURCES = { "adder" => "#{FIXTURE}/adder.rb", "multiplier" => "#{FIXTURE}/multiplier.rb",
              "subtracter" => "#{FIXTURE}/subtracter.rb" }.freeze
  SPEC_ID = "./#{FIXTURE}/matrix_merge_spec.rb".freeze
  ADDS_ZERO_AND_MULTIPLIES = "#{SPEC_ID}[1:1]".freeze
  ADDS_AND_SUBTRACTS = "#{SPEC_ID}[1:2]".freeze
  NAMED_FROM_ITS_MATCHER = "#{SPEC_ID}[1:4]".freeze

  def mutineer(*args)
    Open3.capture3(RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN, *args, chdir: ROOT)
  end

  # Runs mutineer once for each list of source names and yields the report
  # paths, keyed by those lists.
  def with_runs(*splits)
    Dir.mktmpdir("mutineer-merge-oracle") do |dir|
      runs = splits.to_h do |names|
        path = File.join(dir, "#{names.join('_')}.json")
        _, err, status = mutineer("run", *SOURCES.values_at(*names), "--test", "#{FIXTURE}/matrix_merge_spec.rb",
                                  "--operators", "arithmetic", "--matrix", "--format", "json",
                                  "--cache-dir", File.join(dir, "cache"), "--output", path)
        assert status.success?, err
        [names, path]
      end
      yield runs
    end
  end

  # The matrix with every test as its file and id, so a merge compares with a
  # run whatever names each kept.
  def by_identity(matrix)
    key = ->(test) { test.values_at("file", "id") }
    tests = matrix["tests"]
    { "complete" => matrix["complete"],
      "tests" => tests.map { |t| key.call(t) + [t["kills"]] }.sort,
      "mutants" => matrix["mutants"].map { |row| row.merge("killed_by" => row["killed_by"].map { |i| key.call(tests[i]) }.sort) },
      "blind" => matrix["blind"].map(&key).sort,
      "redundant" => matrix["redundant"].map(&key).sort }
  end

  def matrix_of(path) = JSON.parse(File.read(path)).fetch("matrix")
  def entry_for(matrix, id) = matrix["tests"].find { |t| t["id"] == id }

  def test_the_split_reports_disagree_the_way_the_oracle_needs
    adder, rest = with_runs(%w[adder], %w[multiplier subtracter]) { |runs| runs.values.map { |path| matrix_of(path) } }
    subtracter_row = rest["mutants"].find { |row| row["file"].end_with?("subtracter.rb") }

    assert_operator entry_for(adder, ADDS_ZERO_AND_MULTIPLIES)["kills"], :zero?
    assert_includes adder["blind"].map { |t| t["id"] }, ADDS_ZERO_AND_MULTIPLIES
    assert_operator entry_for(rest, ADDS_ZERO_AND_MULTIPLIES)["kills"], :positive?

    assert_includes adder["redundant"].map { |t| t["id"] }, ADDS_AND_SUBTRACTS
    assert_equal [ADDS_AND_SUBTRACTS], subtracter_row["killed_by"].map { |i| rest["tests"][i]["id"] }

    refute_equal entry_for(adder, NAMED_FROM_ITS_MATCHER)["name"], entry_for(rest, NAMED_FROM_ITS_MATCHER)["name"]
  end

  def test_merging_split_runs_gives_the_matrix_of_the_run_over_every_source
    with_runs(%w[adder multiplier subtracter], %w[adder], %w[multiplier subtracter], %w[multiplier],
              %w[subtracter]) do |runs|
      whole = by_identity(matrix_of(runs[%w[adder multiplier subtracter]]))
      [[%w[adder], %w[multiplier subtracter]], [%w[adder], %w[multiplier], %w[subtracter]]].each do |split|
        out, err, status = mutineer("matrix", "merge", *split.map { |names| runs[names] })
        assert status.success?, err
        assert_equal whole, by_identity(JSON.parse(out).fetch("matrix")), "split #{split.inspect}"
      end
    end
  end

  def test_the_merge_is_the_same_bytes_in_every_order
    outputs = with_runs(%w[adder], %w[multiplier], %w[subtracter]) do |runs|
      runs.values.permutation.map do |order|
        out = StringIO.new
        assert_equal 0, Mutineer::MatrixMerge.run(order, out: out, err: StringIO.new)
        out.string
      end
    end
    assert_equal 6, outputs.size
    assert_equal [outputs.first], outputs.uniq
  end
end
