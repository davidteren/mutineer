# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "minitest/mock"
require "mutineer/daemon_server"
require "stringio"
require "tmpdir"

# #345: a survivor on a continuation line used to be no_coverage, which left
# it out of the score. The reaching suite runs the expression and still
# passes, so the mutant is survived and the score is 0. The missing suite
# runs only the line Ruby counts, so the same mutant stays no_coverage and
# the score stays nil. Both strategies, and the daemon's payload, share that
# rule.
class ContinuationSurvivorTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SOURCE = File.expand_path("fixtures/continuation_reach.rb", __dir__)
  REACH = File.expand_path("fixtures/continuation_reach_test.rb", __dir__)
  MISS = File.expand_path("fixtures/continuation_reach_miss_test.rb", __dir__)
  LOAD_SOURCE = File.expand_path("fixtures/continuation_load.rb", __dir__)
  LOAD_REACH = File.expand_path("fixtures/continuation_load_test.rb", __dir__)
  LOAD_MISS = File.expand_path("fixtures/continuation_load_miss_test.rb", __dir__)
  # One mutant per method: `>` becomes `>=`, and the trailing `+` becomes `-`.
  EXPECTED = {
    adult?: [:comparison, ">="],
    labels: [:comparison, ">="],
    widths: [:comparison, ">="],
    tally: [:comparison, ">="],
    note: [:comparison, ">="],
    sums: [:arithmetic, "-"]
  }.freeze

  def test_a_reached_continuation_survivor_counts_and_an_unreached_one_does_not
    %w[reload redefine].each do |strategy|
      reached = run_suite(REACH, strategy)
      missed = run_suite(MISS, strategy)

      assert_equal EXPECTED.keys.sort, reached.results.map { |result| result.subject.name }.sort, strategy
      assert_equal rows(reached, :survived), EXPECTED, "#{strategy} reaching"
      assert_equal 0.0, reached.mutation_score, strategy
      assert_equal EXPECTED.size, reached.covered_count, strategy
      assert_equal 0, reached.no_coverage_count, strategy

      assert_equal rows(missed, :no_coverage), EXPECTED, "#{strategy} missing"
      assert_nil missed.mutation_score, strategy
      assert_equal 0, missed.covered_count, strategy
      assert_equal EXPECTED.size, missed.no_coverage_count, strategy
    end
  end

  # A `case`/`in` guard is not a statement: Ruby counts no line for it, or
  # counts its line only when the body runs. The tests of the `case` run it.
  # A test where no pattern matches never runs the guard, so the mutant stays
  # no_coverage.
  def test_a_case_in_guard_is_killed_survives_or_stays_no_coverage
    source = File.expand_path("fixtures/guard_reach.rb", __dir__)
    { "guard_reach_strong_test.rb" => :killed, "guard_reach_test.rb" => :survived,
      "guard_reach_miss_test.rb" => :no_coverage }.each do |test, status|
      %w[reload redefine].each do |strategy|
        agg = run_suite(File.expand_path("fixtures/#{test}", __dir__), strategy, [source],
                        %w[comparison boolean_connector])

        assert_equal({ status => 8 }, agg.results.map(&:status).tally, "#{test} #{strategy}")
      end
    end
  end

  # The line of `in [ n ] if n > 0 then :positive` counts only when the body
  # runs. A test file that only takes the false side still runs the guard, so
  # it must run with the mutant too.
  def test_a_one_line_guard_also_runs_the_tests_that_did_not_match_it
    { %w[match] => :survived, %w[match strong] => :killed }.each do |names, status|
      config = Mutineer::Config.new(
        sources: [File.expand_path("fixtures/guard_reach.rb", __dir__)],
        tests: names.map { |name| File.expand_path("fixtures/guard_reach_#{name}_test.rb", __dir__) },
        only: "GuardReach.sign", operators: ["comparison"], cache_dir: Dir.mktmpdir("mutineer-cache"),
        project_root: ROOT
      )
      agg, = Mutineer::Runner.execute(config)

      assert_equal [status], agg.results.map(&:status), names.inspect
    end
  end

  # A test ran the line of this pattern, so its survivors count. The probe
  # cannot see a pattern run, so it must not be asked about them.
  def test_a_survivor_in_a_pattern_on_a_covered_line_counts
    config = Mutineer::Config.new(
      sources: [File.expand_path("fixtures/guard_shapes.rb", __dir__)],
      tests: [File.expand_path("fixtures/guard_shapes_match_test.rb", __dir__)],
      only: "GuardShapes.pattern", operators: ["literal_mutation"], cache_dir: Dir.mktmpdir("mutineer-cache"),
      project_root: ROOT
    )
    agg, = Mutineer::Runner.execute(config)

    assert_equal({ survived: 3, killed: 2 }, agg.results.map(&:status).tally)
  end

  # The boundary test is on no line of the clause in each of these shapes, so
  # it must come from the lines of the `case`.
  def test_a_guard_of_any_shape_runs_the_tests_that_did_not_match_it
    source = File.expand_path("fixtures/guard_shapes.rb", __dir__)
    match, boundary = %w[match boundary].map { |name| File.expand_path("fixtures/guard_shapes_#{name}_test.rb", __dir__) }
    %w[reload redefine].each do |strategy|
      { [match] => "survived", [match, boundary] => "killed" }.each do |tests, status|
        rows = run_suite(tests, strategy, [source], %w[comparison]).results.to_h { |r| [r.subject.name, r.status.to_s] }
        assert_equal({ parenthesised: status, parenthesised_above_its_body: status, block_on_the_next_line: status,
                       endless: status }, rows, "#{strategy} #{tests.size}")
      end
    end
  end

  # The class body calls the continuation. That load is cleared before the
  # tests. A test that never enters the expression stays no_coverage. A test
  # that enters it during the test is survived.
  def test_a_load_time_call_does_not_count_as_the_test_reaching_the_expression
    %w[reload redefine].each do |strategy|
      reached = run_suite(LOAD_REACH, strategy, [LOAD_SOURCE], %w[comparison])
      missed = run_suite(LOAD_MISS, strategy, [LOAD_SOURCE], %w[comparison])

      assert_equal [:survived], reached.results.map(&:status), strategy
      assert_equal 0.0, reached.mutation_score, strategy
      assert_equal [:no_coverage], missed.results.map(&:status), strategy
      assert_nil missed.mutation_score, strategy
      assert_equal 1, missed.no_coverage_count, strategy
    end
  end

  # The daemon child clears the sentinel after load. A test that does not
  # enter the expression leaves it empty; a test that does writes it again.
  def test_the_daemon_forgets_a_load_time_call_before_its_tests
    source = File.read(LOAD_SOURCE)
    subject = Mutineer::Project.discover([LOAD_SOURCE]).find { |item| item.name == :adult? }
    mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, source).fetch(0)
    daemon = Mutineer::DaemonServer
    saved = %i[@errio @worker_db @slot_ready @source_dirs @framework @shared_databases].to_h do |name|
      [name, daemon.instance_variable_get(name)]
    end
    Dir.mktmpdir("mutineer-load-daemon") do |dir|
      sentinel = Mutineer::ReachProbe.sentinel(dir)
      reach_key = Mutineer::ReachProbe.reach_key
      code = Mutineer::ReachProbe.wrap_mutation(mutation.apply(source), mutation, sentinel, reach_key)
      assert_match Mutineer::CoverageMap::WorkTreeCheck::REACH_SENTINEL, File.basename(sentinel)
      assert_empty File.read(sentinel)
      refute ObjectSpace.each_object(File).any? { |file| !file.closed? && File.identical?(file, sentinel) }
      err = File.open(File.join(dir, "err"), "w")
      err.sync = true
      daemon.instance_variable_set(:@errio, err)
      daemon.instance_variable_set(:@worker_db, nil)
      daemon.instance_variable_set(:@slot_ready, {})
      daemon.instance_variable_set(:@source_dirs, [dir])
      daemon.instance_variable_set(:@framework, "minitest")
      daemon.instance_variable_set(:@shared_databases, [])
      miss = File.join(dir, "miss_test.rb")
      reach = File.join(dir, "reach_test.rb")
      File.write(miss, "require \"minitest/autorun\"\nclass ContinuationLoadMiss < Minitest::Test\n" \
                       "def test_false; refute ContinuationLoad.adult?(false); end\nend\n")
      File.write(reach, "require \"minitest/autorun\"\nclass ContinuationLoadReach < Minitest::Test\n" \
                        "def test_true; assert ContinuationLoad.adult?(true); end\nend\n")
      payload = { "code" => code, "source_file" => LOAD_SOURCE, "reach_path" => sentinel,
                  "reach_key" => reach_key }

      missed = daemon.send(:run_mutant, "id" => 1, "worker" => 0, "timeout" => 30, "payload" => payload,
                                        "tests" => [miss])
      miss_reached = Mutineer::ReachProbe.reached?(sentinel)
      reached = daemon.send(:run_mutant, "id" => 2, "worker" => 0, "timeout" => 30, "payload" => payload,
                                         "tests" => [reach])

      assert_equal "survived", missed["verdict"], File.read(err.path)
      refute miss_reached, "a load-time call was counted as a test"
      assert_equal "survived", reached["verdict"], File.read(err.path)
      assert Mutineer::ReachProbe.reached?(sentinel), "a test that ran the expression left no sentinel"
    end
  ensure
    saved&.each { |name, value| daemon.instance_variable_set(name, value) }
  end

  # #733: a request with no payload runs the tests unmutated, so the
  # backend's clean check before an unchecked fallback gets a real verdict.
  def test_the_daemon_runs_a_request_with_no_payload_unmutated
    daemon = Mutineer::DaemonServer
    saved = %i[@errio @worker_db @slot_ready @source_dirs @framework @shared_databases].to_h do |name|
      [name, daemon.instance_variable_get(name)]
    end
    Dir.mktmpdir("mutineer-clean-daemon") do |dir|
      err = File.open(File.join(dir, "err"), "w")
      err.sync = true
      { errio: err, worker_db: nil, slot_ready: {}, source_dirs: [dir], framework: "minitest",
        shared_databases: [] }.each { |name, value| daemon.instance_variable_set(:"@#{name}", value) }
      { "green" => "assert true", "red" => "assert false" }.each do |name, body|
        test = File.join(dir, "#{name}_test.rb")
        File.write(test, "require \"minitest/autorun\"\nclass Clean#{name.capitalize}Test < Minitest::Test\n" \
                         "def test_it; #{body}; end\nend\n")
        reply = daemon.send(:run_mutant, "id" => -1, "worker" => 0, "timeout" => 30, "payload" => nil,
                                         "tests" => [test])
        assert_equal(name == "green" ? "survived" : "killed", reply["verdict"], File.read(err.path))
      end
    end
  ensure
    saved&.each { |name, value| daemon.instance_variable_set(name, value) }
  end

  # #733: a test that exits 0 early is not a green suite, and the check leaves
  # a SQLite slot unready so it seeds again before the first mutant.
  def test_the_no_payload_check_needs_the_suite_to_finish_and_leaves_the_slot_unready
    daemon = Mutineer::DaemonServer
    names = %i[@errio @worker_db @slot_ready @source_dirs @framework @shared_databases @schema_path]
    saved = names.to_h { |name| [name, daemon.instance_variable_get(name)] }
    Dir.mktmpdir("mutineer-clean-daemon") do |dir|
      err = File.open(File.join(dir, "err"), "w")
      err.sync = true
      db = Object.new
      calls = File.join(dir, "calls")
      db.define_singleton_method(:after_fork) { |_worker, _schema, seed: false| File.write(calls, "#{seed}\n", mode: "a") }
      { errio: err, worker_db: db, slot_ready: {}, source_dirs: [dir], framework: "minitest",
        shared_databases: [], schema_path: nil }.each { |name, value| daemon.instance_variable_set(:"@#{name}", value) }
      early = File.join(dir, "early_test.rb")
      File.write(early, "require \"minitest/autorun\"\nclass CleanEarlyTest < Minitest::Test\n" \
                        "def test_it; exit!(0); end\nend\n")
      reply = daemon.send(:run_mutant, "id" => -1, "worker" => 0, "timeout" => 30, "payload" => nil, "tests" => [early])
      assert_equal "error", reply["verdict"], "exit!(0) is not a finished green suite"
      green = File.join(dir, "green_test.rb")
      File.write(green, "require \"minitest/autorun\"\nclass CleanGreenTest < Minitest::Test\n" \
                        "def test_it; assert true; end\nend\n")
      reply = daemon.send(:run_mutant, "id" => -1, "worker" => 0, "timeout" => 30, "payload" => nil, "tests" => [green])
      assert_equal "survived", reply["verdict"]
      refute daemon.instance_variable_get(:@slot_ready)[0], "the check's writes must not reach the first mutant"
      src = File.join(dir, "subject.rb")
      File.write(src, "SUBJECT = 1\n")
      payload = { "source_file" => src, "code" => "SUBJECT = 2\n" }
      reply = daemon.send(:run_mutant, "id" => 1, "worker" => 0, "timeout" => 30, "payload" => payload, "tests" => [green])
      assert_equal "survived", reply["verdict"], File.read(err.path)
      assert_equal %w[true true true], File.readlines(calls, chomp: true), "the first mutant seeds the slot again"
      assert daemon.instance_variable_get(:@slot_ready)[0]
    end
  ensure
    saved&.each { |name, value| daemon.instance_variable_set(name, value) }
  end

  # The daemon child loads the probed source. Executing that source is what
  # writes the sentinel; job_result reads the same file the in-process child
  # writes.
  def test_the_daemon_payload_scores_a_reached_survivor_and_an_unreached_one
    original = ContinuationReach if defined?(ContinuationReach)
    source = File.read(SOURCE)
    subject = Mutineer::Project.discover([SOURCE]).find { |item| item.name == :adult? }
    mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, source).fetch(0)
    Dir.mktmpdir do |root|
      config = Mutineer::Config.new(sources: [SOURCE], tests: [REACH], project_root: root,
                                    cache_dir: 'nested/cache [é] #{"literal"}', framework: "minitest")
      coverage = Mutineer::CoverageMap.from_data(map: { "x:1" => ["t.rb"] }, failed_test_files: [],
                                                  project_root: ROOT)
      job = [subject, mutation, "adult"]

      reached, code = daemon_result(job, config, coverage, source, call: "ContinuationReach.adult?(20, true)")
      missed, = daemon_result(job, config, coverage, source, call: "ContinuationReach.adult?(20, false)")
      killed, = daemon_result(job, config, coverage, source, call: "ContinuationReach.adult?(20, true)",
                              verdict: "killed", delete_probe: true)
      missing, = daemon_result(job, config, coverage, source, call: "", delete_probe: true)

      assert_equal :survived, reached.status
      assert_includes code, "::IO.sysopen"
      assert_equal :no_coverage, missed.status
      assert_equal :killed, killed.status
      assert_equal :error, missing.status
      assert_includes missing.details, "could not check the reach probe"
      refute_nil missing.seconds
      assert_equal :comparison, reached.mutation.operator
      assert_equal ">=", reached.mutation.replacement

      # Interrupt the request after dispatch. The child can still finish
      # loading, but neither reset may recreate the parent's deleted file.
      path = key = nil
      assert_raises(Interrupt) do
        daemon_result(job, config, coverage, source, call: "") do |payload|
          path = payload.fetch("reach_path")
          key = payload.fetch("reach_key")
          names = Dir.children(File.dirname(path))
          assert_includes names, File.basename(path)
          assert names.any? { |name| Mutineer::CoverageMap::WorkTreeCheck::PLACEMENT_RECORD.match?(name) }
          raise Interrupt
        end
      end
      assert_empty Dir.children(File.dirname(path))
      [Mutineer::ReachProbe.method(:forget_load), Mutineer::DaemonServer.method(:forget_load_reach)].each do |reset|
        Thread.current.thread_variable_set(key.to_sym, true)
        assert_raises(Errno::ENOENT) { reset.call(path, key) }
        assert_nil Thread.current.thread_variable_get(key.to_sym)
        refute File.exist?(path)
      end
    end
  ensure
    Object.send(:remove_const, :ContinuationReach) if defined?(ContinuationReach)
    Object.const_set(:ContinuationReach, original) if original
  end

  # A regular file in place of the cache folder refuses a probe even for
  # root. Falling back to the temp folder would bring back the false kill.
  def test_an_unusable_cache_folder_gives_a_probe_error_before_running_the_mutant
    source = File.read(SOURCE)
    subject = Mutineer::Project.discover([SOURCE]).find { |item| item.name == :adult? }
    mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, source).fetch(0)
    config = Mutineer::Config.new(sources: [SOURCE], tests: [REACH], project_root: ROOT, cache_dir: SOURCE)
    map = Mutineer::CoverageMap.new(source_paths: [SOURCE], test_paths: [REACH], project_root: ROOT, cache_dir: SOURCE)
    client = Object.new
    def client.request(**) = "survived"
    Mutineer::JobPlan.stub(:coverage_selection, [:maybe, [REACH]]) do
      results = %w[reload redefine].map do |strategy|
        Mutineer::Runner.run(mutation, source_file: SOURCE, subject: subject, coverage_map: map, strategy: strategy)
      end
      job = [subject, mutation, "adult"]
      results << Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, map, [REACH], { SOURCE => source })
      results.each do |result|
        assert_equal :error, result.status
        assert_includes result.details, "could not create the reach probe"
        assert_nil result.seconds
      end
      assert_equal "adult", results.last.id
    end
  end

  # A direct map uses the caller's working directory. Following the link
  # before `..` puts the cache and the probe in real/cache.
  def test_a_direct_map_places_the_probe_beside_coverage_through_dot_dot
    subject = Mutineer::Project.discover([SOURCE]).find { |item| item.name == :adult? }
    mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, File.read(SOURCE)).fetch(0)
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("real/child")
        File.symlink("real/child", "link")
        map = Mutineer::CoverageMap.new(source_paths: [SOURCE], test_paths: [REACH], project_root: ROOT,
                                        cache_dir: "link/../cache").build_or_load
        assert File.file?("real/cache/coverage.json")
        probe = nil
        create = Mutineer::ReachProbe.method(:sentinel)
        result = Mutineer::ReachProbe.stub(:sentinel, ->(folder) { probe = create.call(folder) }) do
          Mutineer::Runner.run(mutation, source_file: SOURCE, subject: subject, coverage_map: map)
        end
        assert_equal :survived, result.status, result.details
        refute_nil probe
        assert File.identical?("real/cache", File.dirname(probe))
        refute File.exist?(probe)
      end
    end
  end

  # #781: let coverage save normally, then point just the probe at a regular
  # file. The worker reports the error before the fork that would run tests.
  def test_a_probe_creation_error_keeps_the_mutant_and_an_empty_matrix_row
    Dir.mktmpdir do |cache|
      relative = Pathname(cache).relative_path_from(Pathname(ROOT)).to_s
      config = Mutineer::Config.new(sources: [LOAD_SOURCE], tests: [LOAD_REACH], operators: %w[comparison],
                                    cache_dir: relative, project_root: ROOT, matrix: true, jobs: 1)
      create = Mutineer::ReachProbe.method(:sentinel)
      observed = File.join(cache, "probe-dir")
      fail_probe = ->(dir) { File.write(observed, dir); create.call(LOAD_SOURCE) }
      # Runner.execute requires LOAD_SOURCE. Keep the fixture out of the parent.
      report = File.join(cache, "report.json")
      pid = fork do
        aggregate, sources, = Mutineer::ReachProbe.stub(:sentinel, fail_probe) do
          Dir.chdir(__dir__) { Mutineer::Runner.execute(config) }
        end
        File.open(report, "w") do |out|
          Mutineer::Reporter.new(aggregate, sources, matrix: Mutineer::KillMatrix.new(aggregate.results))
                            .report(out: out, err: StringIO.new, format: "json")
        end
        exit!(0)
      rescue StandardError => e
        warn e.full_message
        exit!(1)
      end
      assert wait_child(pid).success?, "the probe creation run failed"
      assert_equal cache, File.read(observed), "the worker uses the project cache even from another directory"
      doc = JSON.parse(File.read(report))

      assert_equal [1, 1, 1], doc.fetch("summary").values_at("attempted", "no_verdict", "errored")
      entry = doc.fetch("no_verdict").fetch(0)
      assert_includes entry.fetch("details"), "could not create the reach probe"
      assert_nil entry.fetch("seconds")
      assert_equal ["ContinuationLoad.adult?", "comparison", ">", "error"],
                   entry.values_at("subject", "operator", "token", "status")
      assert_equal "continuation_load.rb", File.basename(entry.fetch("file"))
      assert_equal "20 > 17", File.readlines(LOAD_SOURCE).fetch(entry.fetch("line") - 1).strip
      assert_match(/\A[0-9a-f]{12}\z/, entry.fetch("id"))
      assert_includes entry.fetch("diff"), "20 >= 17"

      row = entry.slice("subject", "file", "line", "operator", "id", "status")
      assert_equal [row.merge("ran" => 0, "killed_by" => [], "complete" => false)], doc.dig("matrix", "mutants")
      assert_equal false, doc.dig("matrix", "complete")
    end
  end

  def rows(aggregate, status)
    aggregate.results.to_h do |result|
      assert_equal status, result.status, "#{result.subject.name} #{result.mutation.replacement} #{result.details}"
      [result.subject.name, [result.mutation.operator, result.mutation.replacement]]
    end
  end

  def run_suite(test, strategy, sources = [SOURCE], operators = %w[comparison arithmetic])
    config = Mutineer::Config.new(sources: sources, tests: Array(test), operators: operators,
                                  cache_dir: Dir.mktmpdir("mutineer-cache"), project_root: ROOT,
                                  strategy: strategy)
    aggregate, = Mutineer::Runner.execute(config)
    aggregate
  end

  def daemon_result(job, config, coverage, source, call:, verdict: "survived", delete_probe: false, &on_request)
    code = path = nil
    client = Object.new
    client.define_singleton_method(:request) do |payload:, **|
      payload = JSON.parse(JSON.generate(payload))
      on_request&.call(payload)
      code = payload.fetch("code")
      path = payload.fetch("reach_path")
      file = Tempfile.new(["daemon-reach-", ".rb"])
      file.write("#{code}\n#{call}\n")
      file.close
      Object.send(:remove_const, :ContinuationReach) if defined?(ContinuationReach)
      load file.path
      File.delete(path) if delete_probe
      verdict
    end
    client.define_singleton_method(:last_cause) { nil }
    result = Mutineer::JobPlan.stub(:coverage_selection, [:maybe, [REACH]]) do
      Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, coverage, [REACH], { SOURCE => source })
    end
    assert_equal File.expand_path(config.cache_dir, config.project_root), File.dirname(path)
    refute File.exist?(path), "the daemon request left its reach probe behind"
    [result, code]
  end
end
