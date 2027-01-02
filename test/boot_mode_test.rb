# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "open3"
require "json"

# Proves boot mode end to end WITHOUT Rails/DB: the parent starts Coverage,
# requires a plain boot file once (loading Widget), captures per-test coverage by
# forking the booted parent, then runs only the covering test files per mutant —
# the same coverage selection standalone mode uses.
class BootModeTest < Minitest::Test
  BOOT   = File.expand_path("fixtures/boot", __dir__)
  APP    = File.join(BOOT, "app_boot.rb")
  SRC    = File.join(BOOT, "widget.rb")
  STRONG = File.join(BOOT, "widget_strong_test.rb")
  WEAK   = File.join(BOOT, "widget_weak_test.rb")
  FAILING = File.join(BOOT, "widget_unrelated_failing_test.rb")
  STATE  = File.join(BOOT, "widget_coverage_state_test.rb")

  def run_boot(*test_files, cache_dir:, **options)
    config = Mutineer::Config.new(
      sources: [SRC], tests: test_files, boot: APP,
      strategy: "redefine", project_root: BOOT, cache_dir: cache_dir, jobs: 1, **options
    )
    Mutineer::Runner.execute(config).first
  end

  REQ = File.expand_path("fixtures/boot_require", __dir__)
  REQ_LIB = File.join(REQ, "lib")
  MF = File.expand_path("fixtures/boot_module_function", __dir__)

  # Runs one boot run in a forked child and returns its counts. Runner.execute
  # loads the boot file (and, under redefine, the sources) into its own
  # process, so a run in the suite process would leave the sources loaded for
  # the next test (#742).
  #
  # @return [Hash{String => Object}] the counts, and the line of each survivor.
  def run_forked(source, tests, boot:, strategy:, root:, operators: nil)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      Dir.mktmpdir("mutineer-boot") do |cache|
        config = Mutineer::Config.new(
          sources: [source], tests: tests, boot: boot, strategy: strategy, operators: operators,
          project_root: root, cache_dir: cache, jobs: 1
        )
        agg = Mutineer::Runner.execute(config).first
        writer.write(JSON.generate(
                       "killed" => agg.killed_count, "errored" => agg.errored_count,
                       "no_coverage" => agg.no_coverage_count, "ran_at_load" => agg.ran_at_load_count,
                       "survivor_lines" => agg.surviving_mutants.map { |r| Mutineer::Parser.line_at(File.read(r.subject.file), r.mutation.start_offset) }
                     ))
      end
    rescue Exception => e # rubocop:disable Lint/RescueException
      writer.write(JSON.generate("error" => "#{e.class}: #{e.message}"))
    ensure
      writer.close
      exit!(0)
    end
    writer.close
    wait_child(pid, timeout: 120) # a whole run
    out = reader.read
    counts = JSON.parse(out)
    flunk(counts["error"]) if counts["error"]
    counts
  end

  # The counts of a run of one fixture source with one true survivor (`<=` to
  # `<`, on the `quantity <= 0` line) and no other verdict.
  def assert_one_true_survivor(counts, line: 6)
    assert_equal({ "killed" => 2, "errored" => 0, "no_coverage" => 0, "ran_at_load" => 0, "survivor_lines" => [line] },
                 counts)
  end

  # #742: the test requires the source itself, and the boot file does not
  # load it. Before the fix, its own require loaded the original over each
  # mutant, so all three survived.
  def test_reload_mutant_survives_a_test_that_requires_its_source
    counts = run_forked(File.join(REQ_LIB, "boot_require/calc.rb"), [File.join(REQ, "test/calc_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "reload", root: REQ)
    assert_one_true_survivor(counts)
  end

  def test_reload_mutant_survives_a_test_that_require_relatives_its_source
    counts = run_forked(File.join(REQ_LIB, "boot_require/calc.rb"), [File.join(REQ, "test/calc_relative_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "reload", root: REQ)
    assert_one_true_survivor(counts)
  end

  def test_reload_mutant_of_a_module_method_survives_a_test_that_requires_its_source
    counts = run_forked(File.join(REQ_LIB, "boot_require/extra.rb"), [File.join(REQ, "test/extra_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "reload", root: REQ)
    assert_one_true_survivor(counts, line: 5)
  end

  # The boot file runs the source with `load`, so Ruby never recorded it.
  def test_reload_mutant_survives_when_the_boot_file_used_load
    counts = run_forked(File.join(REQ_LIB, "boot_require/loaded.rb"), [File.join(REQ, "test/loaded_test.rb")],
                        boot: File.join(REQ_LIB, "boot_load.rb"), strategy: "reload", root: REQ)
    assert_one_true_survivor(counts)
  end

  # A method that only file-level code calls: the reload mutant runs that code.
  def test_reload_kills_a_method_that_only_file_level_code_calls
    counts = run_forked(File.join(REQ_LIB, "boot_require/rated.rb"), [File.join(REQ, "test/rated_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "reload", root: REQ,
                        operators: ["return_nil"])
    assert_equal({ "killed" => 1, "errored" => 0, "no_coverage" => 0, "ran_at_load" => 0, "survivor_lines" => [] },
                 counts)
  end

  # #742 under redefine: the parent loads a source that the boot file left
  # unloaded. Before the fix, a missing class gave an error for each mutant.
  def test_redefine_loads_a_source_whose_class_the_boot_file_did_not_define
    counts = run_forked(File.join(REQ_LIB, "boot_require/calc.rb"), [File.join(REQ, "test/calc_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "redefine", root: REQ)
    assert_one_true_survivor(counts)
  end

  # The module exists after boot, the method does not: before the fix the
  # test's require loaded the original over each mutant (3 survivors).
  def test_redefine_mutant_of_a_module_method_survives_a_test_that_requires_its_source
    counts = run_forked(File.join(REQ_LIB, "boot_require/extra.rb"), [File.join(REQ, "test/extra_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "redefine", root: REQ)
    assert_one_true_survivor(counts, line: 5)
  end

  def test_redefine_mutant_survives_when_the_boot_file_used_load
    counts = run_forked(File.join(REQ_LIB, "boot_require/loaded.rb"), [File.join(REQ, "test/loaded_test.rb")],
                        boot: File.join(REQ_LIB, "boot_load.rb"), strategy: "redefine", root: REQ)
    assert_one_true_survivor(counts)
  end

  # The parent loads the file, so its file-level call is a load line and the
  # mutant reads ran_at_load, as without --boot. A load in the child only
  # would make it a silent survivor.
  def test_redefine_marks_a_method_that_only_file_level_code_calls_as_ran_at_load
    counts = run_forked(File.join(REQ_LIB, "boot_require/rated.rb"), [File.join(REQ, "test/rated_test.rb")],
                        boot: File.join(REQ_LIB, "boot_require.rb"), strategy: "redefine", root: REQ,
                        operators: ["return_nil"])
    assert_equal({ "killed" => 0, "errored" => 0, "no_coverage" => 0, "ran_at_load" => 1, "survivor_lines" => [] },
                 counts)
  end

  # A source that raises at file level does not stop the owner preload.
  def test_preload_owners_survives_a_source_that_raises_while_it_loads
    Dir.mktmpdir("mutineer-742") do |dir|
      src = File.join(dir, "raises_742.rb")
      File.write(src, "module Raises742\n  def self.value = 1\nend\nraise 'file-level failure'\n")
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        Mutineer::Runner.send(:preload_owners, Mutineer::Config.new(sources: [src], tests: [], project_root: dir))
        # The method is defined, but the file failed after it: the child must
        # raise that error, not run the mutant against a half-loaded file.
        subject = Mutineer::Project.discover([src]).first
        child_error = begin
          Mutineer::Isolation.ensure_source_loaded(subject)
          "no error"
        rescue RuntimeError => e
          e.message
        end
        writer.write("ok #{child_error}")
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}")
      ensure
        writer.close
        exit!(0)
      end
      writer.close
      wait_child(pid)
      out = reader.read
      assert_equal "ok file-level failure", out
    end
  end

  # A source that defines its method and then raises at file level: each
  # mutant scores error, not a verdict against a half-loaded file.
  def test_redefine_scores_error_for_a_source_that_raises_while_it_loads
    Dir.mktmpdir("mutineer-742") do |dir|
      src = File.join(dir, "raising_742.rb")
      File.write(src, "module Raising742\n  def self.sum(a)\n    a + 1\n  end\nend\nraise 'file-level failure'\n")
      boot = File.join(dir, "boot.rb")
      File.write(boot, "module Raising742; end\n")
      test = File.join(dir, "raising_742_test.rb")
      File.write(test, "require 'minitest/autorun'\nclass Raising742Test < Minitest::Test\n" \
                       "  def test_sum = assert_equal(2, Raising742.sum(1))\nend\n")
      counts = run_forked(src, [test], boot: boot, strategy: "redefine", root: dir, operators: ["arithmetic"])
      assert_equal({ "killed" => 0, "errored" => 1, "no_coverage" => 0, "ran_at_load" => 0, "survivor_lines" => [] },
                   counts)
    end
  end

  # A source that calls `exit` at file level is a load failure, not the end of the run.
  def test_preload_owners_survives_a_source_that_exits_while_it_loads
    Dir.mktmpdir("mutineer-742") do |dir|
      src = File.join(dir, "exits_742.rb")
      File.write(src, "module Exits742\n  def self.value = 1\nend\nexit 3\n")
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        Mutineer::Runner.send(:preload_owners, Mutineer::Config.new(sources: [src], tests: [], project_root: dir))
        recorded = Mutineer::Isolation::FAILED_SOURCE_LOADS[File.realpath(src)]
        subject = Mutineer::Project.discover([src]).first
        child_error = begin
          Mutineer::Isolation.ensure_source_loaded(subject)
          "no error"
        rescue RuntimeError => e
          "#{recorded.equal?(e)} #{e.message.sub(File.realpath(dir), "DIR")}"
        end
        writer.write(child_error)
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}")
      ensure
        writer.close
        exit!(0)
      end
      writer.close
      wait_child(pid)
      out = reader.read

      assert_equal "true DIR/exits_742.rb called exit (status 3) while it loaded", out
    end
  end

  # A second run in one process does not replay the load error of the first
  # for a file that loads now.
  def test_preload_owners_forgets_the_load_error_of_a_file_that_loads_now
    Dir.mktmpdir("mutineer-742") do |dir|
      src = File.join(dir, "fine_742.rb")
      File.write(src, "module Fine742\n  def self.value = 1\nend\n")
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        Mutineer::Isolation::FAILED_SOURCE_LOADS[File.realpath(src)] = RuntimeError.new("old run")
        Mutineer::Runner.send(:preload_owners, Mutineer::Config.new(sources: [src], tests: [], project_root: dir))
        Mutineer::Isolation.ensure_source_loaded(Mutineer::Project.discover([src]).first)
        writer.write("ok #{Fine742.value}")
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}")
      ensure
        writer.close
        exit!(0)
      end
      writer.close
      wait_child(pid)
      out = reader.read
      assert_equal "ok 1", out
    end
  end

  # A file that defined its method and still raises keeps its error in a
  # second run: the defined method must not make it look loaded.
  def test_preload_owners_keeps_the_load_error_of_a_file_that_still_raises
    Dir.mktmpdir("mutineer-742") do |dir|
      src = File.join(dir, "still_raises_742.rb")
      File.write(src, "module StillRaises742\n  def self.value = 1\nend\nraise 'still failing'\n")
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        config = Mutineer::Config.new(sources: [src], tests: [], project_root: dir)
        2.times { Mutineer::Runner.send(:preload_owners, config) }
        child_error = begin
          Mutineer::Isolation.ensure_source_loaded(Mutineer::Project.discover([src]).first)
          "no error"
        rescue RuntimeError => e
          e.message
        end
        writer.write("ok #{child_error}")
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}")
      ensure
        writer.close
        exit!(0)
      end
      writer.close
      wait_child(pid)
      out = reader.read
      assert_equal "ok still failing", out
    end
  end

  # A source that another source requires, and that defines its method and
  # then raises, keeps the error under its own path. Without it the source is
  # marked loaded and its mutants run against a half-loaded file.
  def test_preload_owners_keeps_the_load_error_of_a_nested_source
    Dir.mktmpdir("mutineer-742") do |dir|
      outer = File.join(dir, "a0_outer_742.rb")
      inner = File.join(dir, "a_inner_742.rb")
      File.write(outer, "require_relative 'a_inner_742'\nmodule Outer742\n  def self.value = 1\nend\n")
      File.write(inner, "module Inner742\n  def self.sum(x) = x + 1\nend\nraise 'inner failing'\n")
      assert_equal "ok inner failing", in_fork(dir, [outer, inner], inner)
    end
  end

  # A file that starts the run at its top level (a binstub that `load`s the
  # executable) calls the require. It did not fail, so it keeps no error.
  def test_require_source_keeps_no_error_for_the_file_that_called_it
    Dir.mktmpdir("mutineer-742") do |dir|
      src = File.join(dir, "raises_742.rb")
      starter = File.join(dir, "starter_742.rb")
      File.write(src, "raise 'src failing'\n")
      File.write(starter, "begin\n  Mutineer::Isolation.require_source(#{Mutineer::ConcernBlocks.real_path(src).inspect})\n" \
                          "rescue RuntimeError\n  nil\nend\n")
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        load starter
        writer.write("ok #{Mutineer::Isolation::FAILED_SOURCE_LOADS.keys.map { |k| File.basename(k) }.sort.join(',')}")
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}")
      ensure
        writer.close
        exit!(0)
      end
      writer.close
      wait_child(pid)
      out = reader.read
      assert_equal "ok raises_742.rb", out
    end
  end

  # A third run in the same process that has the file as a source must still
  # see its error, so a run without it keeps the entry and does not load it.
  def test_preload_owners_keeps_the_load_error_of_a_file_that_is_not_a_source
    Dir.mktmpdir("mutineer-742") do |dir|
      other = File.join(dir, "other_742.rb")
      src = File.join(dir, "plain_742.rb")
      File.write(other, "$other_742_loaded = true\n")
      File.write(src, "module Plain742\n  def self.value = 1\nend\n")
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        path = Mutineer::ConcernBlocks.real_path(other)
        error = RuntimeError.new("old failure")
        Mutineer::Isolation::FAILED_SOURCE_LOADS[path] = error
        Mutineer::Runner.send(:preload_owners, Mutineer::Config.new(sources: [src], tests: [], project_root: dir))
        kept = Mutineer::Isolation::FAILED_SOURCE_LOADS[path].equal?(error)
        writer.write("ok kept=#{kept} loaded=#{$other_742_loaded.inspect}")
      rescue Exception => e # rubocop:disable Lint/RescueException
        writer.write("#{e.class}: #{e.message}")
      ensure
        writer.close
        exit!(0)
      end
      writer.close
      wait_child(pid)
      out = reader.read
      assert_equal "ok kept=true loaded=nil", out
    end
  end

  # Runs `preload_owners` for `sources` in a fork, then `ensure_source_loaded`
  # for `subject_file`, and returns "ok <error message>" or "ok no error".
  def in_fork(dir, sources, subject_file)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      Mutineer::Runner.send(:preload_owners, Mutineer::Config.new(sources: sources, tests: [], project_root: dir))
      child_error = begin
        Mutineer::Isolation.ensure_source_loaded(Mutineer::Project.discover([subject_file]).first)
        "no error"
      rescue RuntimeError => e
        e.message
      end
      writer.write("ok #{child_error}")
    rescue Exception => e # rubocop:disable Lint/RescueException
      writer.write("#{e.class}: #{e.message}")
    ensure
      writer.close
      exit!(0)
    end
    writer.close
    wait_child(pid)
    out = reader.read
    out
  end

  # #743: a one-line `module_function` method was read as no_coverage under
  # --boot, because Ruby records it twice and the def line counted as shared.
  %w[reload redefine].each do |strategy|
    define_method(:"test_#{strategy}_covers_a_one_line_module_function_method") do
      counts = run_forked(File.join(MF, "mf_greeter.rb"), [File.join(MF, "mf_greeter_test.rb")],
                          boot: File.join(MF, "boot.rb"), strategy: strategy, root: MF, operators: ["return_nil"])
      assert_equal({ "killed" => 2, "errored" => 0, "no_coverage" => 0, "ran_at_load" => 0, "survivor_lines" => [] },
                   counts)
    end
  end

  # #743 (review of #761): a test that reaches a `module_function` method only
  # through an including class runs the instance copy. Redefine mutates the
  # singleton copy, so crediting that line would make a false survivor. Reload
  # mutates both copies, so it does credit the line.
  {
    "reload" => { "killed" => 2, "no_coverage" => 0 },
    "redefine" => { "killed" => 1, "no_coverage" => 1 }
  }.each do |strategy, expected|
    define_method(:"test_#{strategy}_scores_a_module_function_reached_only_through_a_mixin") do
      counts = run_forked(File.join(MF, "mf_mixed.rb"), [File.join(MF, "mf_mixed_test.rb")],
                          boot: File.join(MF, "boot.rb"), strategy: strategy, root: MF, operators: ["return_nil"])
      assert_equal({ "killed" => 0, "errored" => 0, "no_coverage" => 0, "ran_at_load" => 0, "survivor_lines" => [] }
                     .merge(expected), counts)
    end
  end

  # #808: the source computes the `module_function` name, so its method is an
  # instance subject. Redefine mutates the instance copy, and a test that runs
  # only that copy must credit the line.
  %w[reload redefine].each do |strategy|
    define_method(:"test_#{strategy}_covers_the_instance_copy_of_a_computed_module_function") do
      counts = run_forked(File.join(MF, "mf_computed.rb"), [File.join(MF, "mf_computed_test.rb")],
                          boot: File.join(MF, "boot.rb"), strategy: strategy, root: MF, operators: ["return_nil"])
      assert_equal({ "killed" => 2, "errored" => 0, "no_coverage" => 0, "ran_at_load" => 0, "survivor_lines" => [] },
                   counts)
    end
  end

  # #782: a file that the source requires while it loads requires the source
  # back. With a boot file that loads neither, that require loaded the original
  # over the mutant, so the mutant survived a test that catches it.
  def test_reload_782_a_require_back_from_a_file_the_source_requires_keeps_the_mutant
    Dir.mktmpdir("mutineer-782") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/row_782.rb"), "class Row782\n  def big?(v) = v > 10\nend\nrequire \"holder_782\"\n")
      File.write(File.join(dir, "lib/holder_782.rb"), "require \"row_782\"\nclass Holder782 < Row782\nend\n")
      File.write(File.join(dir, "boot.rb"), "$LOAD_PATH.unshift File.expand_path(\"lib\", __dir__)\n")
      File.write(File.join(dir, "row_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "row_782"
        class Row782Test < Minitest::Test
          def test_big
            assert Holder782.new.big?(11)
            refute Holder782.new.big?(10)
          end
        end
      RUBY
      counts = run_forked(File.join(dir, "lib/row_782.rb"), [File.join(dir, "row_test.rb")],
                          boot: File.join(dir, "boot.rb"), strategy: "reload", root: dir, operators: ["comparison"])
      assert_equal [[], 0], counts.values_at("survivor_lines", "errored"), counts
      assert_operator counts["killed"], :>, 0, counts
    end
  end

  def test_strong_suite_kills_every_covered_mutant
    Dir.mktmpdir("mutineer-boot") do |cache|
      agg = run_boot(STRONG, cache_dir: cache)

      assert_operator agg.killed_count, :>, 0, "strong suite should kill mutants"
      assert_empty agg.surviving_mutants, "strong suite should leave no survivors"
      assert_in_delta 100.0, agg.mutation_score, 0.0001

      # Boot mode now selects via coverage: #discount has no covering test, so its
      # mutants are :no_coverage (not survived) — proof selection ran.
      assert_operator agg.no_coverage_count, :>, 0,
                      "uncovered #discount should produce no_coverage mutants"
      assert_path_exists File.join(cache, "coverage.json"),
                         "boot mode should write a coverage cache"
    end
  end

  def test_weak_suite_leaves_a_survivor
    Dir.mktmpdir("mutineer-boot") do |cache|
      agg = run_boot(WEAK, cache_dir: cache)

      assert_operator agg.surviving_mutants.size, :>, 0, "weak suite should leave a survivor"
      assert_operator agg.killed_count, :>, 0
      assert_operator agg.mutation_score, :<, 100.0
      assert_operator agg.no_coverage_count, :>, 0
    end
  end

  # Direct proof: every mutation on the uncovered #discount method is :no_coverage
  # in boot mode (with run-all they would have SURVIVED, since no test checks it).
  def test_uncovered_method_is_no_coverage
    Dir.mktmpdir("mutineer-boot") do |cache|
      agg = run_boot(STRONG, cache_dir: cache)
      discount = agg.results.select { |r| r.subject.name == :discount }

      refute_empty discount, "fixture should generate #discount mutants"
      assert(discount.all?(&:no_coverage?),
             "uncovered method must be no_coverage, got #{discount.map(&:status).uniq}")
    end
  end

  # #96: an unrelated failing test is still a red unmutated suite. Abort scoring
  # instead of letting that failure certify (or kill) mutants.
  def test_failing_unrelated_test_aborts_before_scoring
    Dir.mktmpdir("mutineer-boot") do |cache|
      err = assert_raises(Mutineer::SmokeCheckError) { run_boot(WEAK, FAILING, cache_dir: cache) }
      assert_match(/unmutated suite is not green/, err.message)
    end
  end

  # #228: Coverage runs while the map is built, then is suspended, so no mutant
  # fork pays for it. The second run resumes it for a cache hit, which
  # suspends it again. A mutant whose tests never start Coverage leaves it
  # suspended (#248 stops it only when a helper starts it).
  def test_coverage_is_suspended_in_mutants_after_the_map_is_built
    # Another test in this process may have left Coverage running, which reads
    # as a host's Coverage (see the test below).
    Coverage.suspend if Coverage.running?
    Dir.mktmpdir("mutineer-boot") do |cache|
      log = File.join(cache, "states.log")
      ENV["MUTINEER_COVERAGE_STATE_LOG"] = log
      2.times do |i|
        File.write(log, "")
        run_boot(STATE, cache_dir: cache)
        states = File.readlines(log, chomp: true)
        # The capture (or the cache-hit clean check) first, then the mutant.
        assert_equal %w[running suspended], states.chunk_while(&:==).map(&:first),
                     "run #{i}: map built under Coverage, mutants run without it: #{states}"
      end
    ensure
      ENV.delete("MUTINEER_COVERAGE_STATE_LOG")
    end
  end

  # #228: Coverage a host started before the run is the host's, so the run
  # leaves it running for the host's own report.
  def test_coverage_a_host_started_keeps_running
    case Coverage.state
    when :idle then Coverage.start(lines: true, methods: true)
    when :suspended then Coverage.resume
    end
    Dir.mktmpdir("mutineer-boot") { |cache| run_boot(STRONG, cache_dir: cache) }
    assert Coverage.running?, "the host's Coverage is still running after the run"
  end

  # #631: a run that stops before the map is built does not leave its Coverage on.
  def test_coverage_is_suspended_when_a_require_file_is_missing
    Coverage.suspend if Coverage.running?
    Dir.mktmpdir("mutineer-boot") do |cache|
      assert_raises(Mutineer::MissingProjectFile) { run_boot(STRONG, cache_dir: cache, require_paths: ["nope.rb"]) }
    end
    refute Coverage.running?, "Coverage that the run started is still running"
  end

  # #253: a mutant file an older version left without the dot is swept before the
  # boot. In an autoload directory it would stop Zeitwerk during the boot.
  def test_an_orphan_mutant_file_is_swept_before_the_boot
    orphan = File.join(BOOT, "mutineer_mutant20200101-1-orphan.rb")
    File.write(orphan, "raise 'an orphan was loaded'\n")
    Dir.mktmpdir("mutineer-boot") do |cache|
      boot = File.join(cache, "boot.rb")
      File.write(boot, "$orphan_at_boot = File.exist?(#{orphan.dump})\nrequire #{SRC.dump}\n")
      config = Mutineer::Config.new(sources: [SRC], tests: [STRONG], boot: boot, strategy: "redefine",
                                    project_root: BOOT, cache_dir: cache, jobs: 1)
      Mutineer::Runner.execute(config)
    end

    assert_equal false, $orphan_at_boot
  ensure
    File.delete(orphan) if File.exist?(orphan)
  end

  # The AR reconnect hook is a guarded no-op when ActiveRecord is absent (as here).
  def test_reconnect_active_record_is_noop_without_active_record
    refute defined?(ActiveRecord::Base), "this test assumes AR is not loaded"
    Mutineer::Runner.send(:reconnect_active_record) # must not raise
  end

  # #595: Runner.execute takes the work-tree record before the boot file
  # loads. This boot file rewrites a tracked data file each time it loads, so
  # the next run sees that file changed and captures every test. A record
  # taken after the boot would match the file and reuse a stale map.
  def test_the_work_tree_record_is_taken_before_the_boot_file_loads
    Dir.mktmpdir("mutineer-boot-595") do |tmp|
      root = File.realpath(tmp)
      FileUtils.cp([SRC, STRONG], root)
      File.write(File.join(root, "data.yml"), "plain\n")
      File.write(File.join(root, "app_boot.rb"), "File.write(File.join(__dir__, \"data.yml\"), \"booted\\n\")\nrequire_relative \"widget\"\n")
      File.write(File.join(root, ".gitignore"), "/.mutineer/\n")
      [%w[init -q], %w[add -A], %w[commit -qm base]].each do |args|
        assert system("git", "-C", root, "-c", "user.email=t@t", "-c", "user.name=t", *args, out: File::NULL, err: File::NULL)
      end
      run = lambda do
        Open3.capture3(RbConfig.ruby, "-I#{File.expand_path('../lib', __dir__)}", File.expand_path("../bin/mutineer", __dir__),
                       "run", "widget.rb", "--test", "widget_strong_test.rb", "--boot", "app_boot.rb", chdir: root)
      end
      _out, err, status = run.call
      assert_equal 0, status.exitstatus, err
      _out, err, status = run.call
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] coverage cache: data.yml changed since the saved map"
    end
  end
end
