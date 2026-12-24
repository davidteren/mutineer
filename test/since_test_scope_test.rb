# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "tmpdir"

# #496: with `since_paired_tests`, a `--since` run uses only the tests paired
# with the sources that have a mutant on a changed line. Every source still
# loads. The repro of #496 is kept inline, as since_empty_run_test.rb keeps the
# #396 repro: two sources, two tests, one changed line in the first source.
class SinceTestScopeTest < Minitest::Test
  OPS = ["arithmetic"].freeze
  Subject = Struct.new(:file)

  # --- JobPlan.since_tests: the rule over many inputs ---------------------

  ROOT = "/proj"
  ROWS = {
    "lib/a.rb" => ["test/a_test.rb", "test/shared_test.rb"],
    "lib/b.rb" => ["test/b_test.rb", "test/shared_test.rb"],
    "lib/c.rb" => ["test/c_test.rb"]
  }.freeze
  ALL_TESTS = %w[test/a_test.rb test/b_test.rb test/c_test.rb test/shared_test.rb].freeze

  def test_since_tests_keeps_the_rows_of_the_live_sources_in_full_list_order
    cases = {
      "one live source" => [%w[lib/a.rb], {}, %w[test/a_test.rb test/shared_test.rb]],
      "two live sources" => [%w[lib/c.rb lib/a.rb], {}, %w[test/a_test.rb test/c_test.rb test/shared_test.rb]],
      "every source live" => [%w[lib/a.rb lib/b.rb lib/c.rb], {}, ALL_TESTS],
      "absolute subject path" => [["#{ROOT}/lib/b.rb"], {}, %w[test/b_test.rb test/shared_test.rb]],
      "dotted subject path" => [%w[./lib/c.rb], {}, %w[test/c_test.rb]],
      "not set (#553)" => [%w[lib/a.rb], { since_paired_tests: nil }, %w[test/a_test.rb test/shared_test.rb]],
      "not set, threshold 50" => [%w[lib/a.rb], { threshold: 50.0 }, ALL_TESTS],
      "true, threshold 50" => [%w[lib/a.rb], { since_paired_tests: true, threshold: 50.0 },
                               %w[test/a_test.rb test/shared_test.rb]],
      "setting off" => [%w[lib/a.rb], { since_paired_tests: false }, ALL_TESTS],
      "true, baseline" => [%w[lib/a.rb], { since_paired_tests: true, baseline: "base.json" }, ALL_TESTS],
      "no --since" => [%w[lib/a.rb], { since: nil }, ALL_TESTS],
      "no pairing rows" => [%w[lib/a.rb], { tests_by_source: {} }, ALL_TESTS],
      "--coverage-from reused by a boot run" => [%w[lib/a.rb], { coverage_from: "cov.json", boot: "boot.rb" }, ALL_TESTS],
      "--coverage-from ignored without a boot" => [%w[lib/a.rb], { coverage_from: "cov.json" },
                                                    %w[test/a_test.rb test/shared_test.rb]],
      "--coverage-from ignored by --daemon" => [%w[lib/a.rb], { coverage_from: "cov.json", boot: "b.rb", daemon: true },
                                                 %w[test/a_test.rb test/shared_test.rb]],
      "live source with no row" => [%w[lib/a.rb lib/other.rb], {}, ALL_TESTS],
      "--baseline set (#552 item 3)" => [%w[lib/a.rb], { baseline: "base.json" }, ALL_TESTS],
      "--baseline set, every live source" => [%w[lib/a.rb lib/b.rb lib/c.rb], { baseline: "base.json" }, ALL_TESTS],
      "no jobs" => [[], {}, ALL_TESTS]
    }
    cases.each do |label, (files, overrides, expected)|
      config = scope_config(**overrides)
      jobs = files.each_with_index.map { |file, i| [Subject.new(file), nil, "id#{i}"] }
      assert_equal expected, Mutineer::JobPlan.since_tests(config, jobs), label
    end
  end

  # #553: a written value wins; not set, the run narrows unless --threshold is set.
  def test_since_paired_tests_rule
    {
      [nil, 0.0] => true, [nil, 50.0] => false,
      [true, 0.0] => true, [true, 50.0] => true,
      [false, 0.0] => false, [false, 50.0] => false
    }.each do |(setting, threshold), expected|
      config = scope_config(since_paired_tests: setting, threshold: threshold)
      assert_equal expected, Mutineer::JobPlan.since_paired_tests?(config), [setting, threshold].inspect
    end
  end

  def test_narrow_tests_for_since_returns_the_same_config_when_nothing_narrows
    config = scope_config
    jobs = [[Subject.new("lib/a.rb"), nil, "x"], [Subject.new("lib/b.rb"), nil, "y"], [Subject.new("lib/c.rb"), nil, "z"]]
    out, err = capture_io { assert_same config, Mutineer::JobPlan.narrow_tests_for_since(config, jobs) }
    assert_empty out
    assert_empty err
  end

  # #552 item 3: a narrowed run can hide a new survivor as no_coverage, which
  # the --baseline check leaves out, so a baseline keeps the full list. The
  # same config without a baseline narrows.
  def test_a_baseline_turns_narrowing_off
    jobs = [[Subject.new("lib/c.rb"), nil, "x"]]
    config = scope_config(baseline: "base.json")
    _out, err = capture_io { assert_same config, Mutineer::JobPlan.narrow_tests_for_since(config, jobs) }
    assert_empty err
    assert_equal ALL_TESTS, config.tests
    capture_io { assert_equal %w[test/c_test.rb], Mutineer::JobPlan.narrow_tests_for_since(scope_config, jobs).tests }
  end

  def test_narrow_tests_for_since_copies_the_config_and_keeps_every_source
    config = scope_config(cache_dir: "/proj/.mutineer")
    cache_dir = config.cache_dir
    jobs = [[Subject.new("lib/c.rb"), nil, "x"], [Subject.new("lib/c.rb"), nil, "y"]]
    narrowed = nil
    _out, err = capture_io { narrowed = Mutineer::JobPlan.narrow_tests_for_since(config, jobs) }
    refute_same config, narrowed
    assert_equal %w[test/c_test.rb], narrowed.tests
    assert_equal ALL_TESTS, config.tests, "the caller's config keeps the full list"
    assert_equal ROWS.keys, narrowed.sources
    assert_equal "/proj/.mutineer/since", narrowed.cache_dir, "the narrowed map has its own folder (#553)"
    assert_same cache_dir, config.cache_dir, "the caller's config keeps its cache folder"
    assert_equal "[mutineer] --since: running 1 of 4 test files, the ones paired with the 1 of 3 paired " \
                 "sources that has a mutant on a changed line. A mutant that only another test reaches " \
                 "shows as survived or no_coverage, so a kill or a survivor can be missed. By default, a run with a --threshold " \
                 "above 0 or --baseline runs every test, so its score can differ. --no-since-paired-tests runs every test.\n",
                 err
  end

  # #649: a file at <cache_dir>/since/coverage.json that is not a Mutineer
  # map, such as a saved report, is never written over.
  def test_a_saved_report_at_the_since_map_path_keeps_the_full_run_cache
    Dir.mktmpdir("mutineer-since-report") do |dir|
      cache = File.join(dir, ".mutineer")
      report = File.join(cache, Mutineer::CoverageMap::SINCE_DIR, "coverage.json")
      FileUtils.mkdir_p(File.dirname(report))
      File.write(report, "{\"summary\": {}}\n")
      config = scope_config(cache_dir: cache)
      jobs = [[Subject.new("lib/c.rb"), nil, "x"]]
      narrowed = nil
      _out, err = capture_io { narrowed = Mutineer::JobPlan.narrow_tests_for_since(config, jobs) }
      assert_equal %w[test/c_test.rb], narrowed.tests
      assert_equal cache, narrowed.cache_dir
      assert_includes err, "#{report} is not a Mutineer coverage map"
      File.write(report, JSON.generate("digest" => "d", "map" => {}))
      capture_io { narrowed = Mutineer::JobPlan.narrow_tests_for_since(config, jobs) }
      assert_equal File.join(cache, "since"), narrowed.cache_dir, "a Mutineer map there is reused"
    end
  end

  def test_narrowing_line_for_one_and_for_many
    {
      [1, 2, 1, 2] => "running 1 of 2 test files, the ones paired with the 1 of 2 paired sources that has a",
      [14, 281, 8, 120] => "running 14 of 281 test files, the ones paired with the 8 of 120 paired sources that have a"
    }.each do |counts, fragment|
      {
        true => "so a kill or a survivor can be missed. no_coverage is outside the score, so this --threshold gate " \
                "can pass where a full run fails: gate on a full run, or add --baseline, which keeps every test. " \
                "--no-since-paired-tests runs every test.",
        false => "so a kill or a survivor can be missed. By default, a run with a --threshold above 0 or --baseline runs every test, so " \
                 "its score can differ. --no-since-paired-tests runs every test."
      }.each do |gated, ending|
        line = Mutineer::JobPlan.since_narrowing_line(*counts, gated: gated)
        assert line.start_with?("[mutineer] --since: #{fragment} mutant on a changed line."), line
        assert line.end_with?(ending), line
      end
    end
  end

  # --- A real run: the #496 repro -----------------------------------------

  # AE1: standalone (build_or_load) and boot (build_via_fork) shapes, reload
  # and redefine. b_test.rb never loads, and the map names a_test.rb for the
  # changed line, so a_test.rb is the test that kills the mutant.
  def test_since_paired_tests_captures_only_the_tests_of_the_changed_source
    with_repo do |dir, a_src, b_src, a_test, b_test|
      boot = File.join(dir, "boot.rb")
      # The boot loads every source, as an app boot does. A test then loads
      # no source itself, so a reload child keeps its mutant.
      File.write(boot, "require_relative \"a\"\nrequire_relative \"b\"\n")
      [boot, nil].each do |boot_path|
        %w[reload redefine].each do |strategy|
          label = "#{boot_path ? 'boot' : 'standalone'} #{strategy}"
          clear_markers(dir)
          config = run_config(dir, [a_src, b_src], [a_test, b_test], strategy: strategy, boot: boot_path,
                                                                     cache: "cache-#{label.tr(' ', '-')}")
          aggregate, maps, err = run_and_capture_map(config)

          refute_path_exists marker(dir, "b"), "#{label}: b_test.rb must not load"
          assert_path_exists marker(dir, "a"), label
          assert_includes err, "running 1 of 2 test files", label
          assert_includes err, "the 1 of 2 paired sources that has a mutant on a changed line", label
          refute_equal 0, aggregate.killed_count, "#{label}: #{aggregate.results.map { |r| [r.status, r.details] }.inspect}"
          assert_equal aggregate.results.size, aggregate.killed_count, label
          line = File.read(a_src).lines.index { |l| l.include?("# touched") } + 1
          assert_equal ["a_test.rb"], maps.last.tests_for(a_src, line), label
          assert_equal %w[a.rb b.rb], maps.last.instance_variable_get(:@source_paths).map { |s| File.basename(s) }.sort,
                       "#{label}: every source stays in the map and its cache key"
        end
      end
    end
  end

  # KTD6: a second narrowed run with the same changed source hits its cache.
  def test_a_second_narrowed_run_hits_the_narrowed_cache
    with_repo do |dir, a_src, b_src, a_test, b_test|
      config = -> { run_config(dir, [a_src, b_src], [a_test, b_test], cache: "cache") }
      run_and_capture_map(config.call)
      clear_markers(dir)
      _aggregate, maps, err = run_and_capture_map(config.call, track_hits: true)
      assert_equal [true], maps.last.instance_variable_get(:@hits)
      assert_equal File.join(dir, "cache", "since"), maps.last.instance_variable_get(:@cache_dir)
      assert_includes err, "running 1 of 2 test files"
      refute_path_exists marker(dir, "b")
    end
  end

  # AE6 (#553): a narrowed run keeps its map in <cache_dir>/since/, so the
  # full-run map stays. Full, narrowed (the default), full: the second full
  # run captures nothing. Before #553 the narrowed map replaced the full one,
  # and the full run after it captured both tests again.
  def test_a_narrowed_run_leaves_the_full_run_map_in_place
    with_repo do |dir, a_src, b_src, a_test, b_test|
      cache = File.join(dir, "cache")
      run = lambda do |paired|
        # The markers the tests write are project files too: clear them, so only the maps differ.
        clear_markers(dir)
        _aggregate, maps, err = run_and_capture_map(run_config(dir, [a_src, b_src], [a_test, b_test], paired: paired))
        refute_includes err, "coverage cache:"
        maps.last
      end
      assert_equal %w[a_test.rb b_test.rb], captured(run.call(false))
      narrowed = run.call(nil)
      assert_equal %w[a_test.rb], captured(narrowed)
      assert_equal File.join(cache, "since"), narrowed.instance_variable_get(:@cache_dir)
      assert_path_exists File.join(cache, "since", "coverage.json")
      assert_equal [], captured(run.call(false)), "the full-run map is still in place"
    end
  end

  # #594: under --since the Runner gives the map the sources that hold a
  # mutant, so the clean check can narrow to their tests. With --only, or
  # without --since, it gives nil and the check keeps the tests of every
  # source (#722). coverage_map_test.rb tests the narrowing itself.
  def test_only_a_since_run_gives_the_map_the_sources_that_hold_a_mutant
    with_repo do |dir, a_src, b_src, a_test, b_test|
      _aggregate, maps, = run_and_capture_map(run_config(dir, [a_src, b_src], [a_test, b_test], paired: false))
      assert_equal [File.realpath(a_src)], maps.last.instance_variable_get(:@mutant_sources).map { File.realpath(_1) }

      { "no --since" => { since: nil }, "--only, no --since" => { since: nil, only: "ScopeA#add" },
        "--since and --only" => { only: "ScopeA#add" } }.each do |label, extra|
        config = run_config(dir, [a_src, b_src], [a_test, b_test], paired: false, cache: "cache-#{label}", **extra)
        _aggregate, maps, = run_and_capture_map(config)
        refute_empty maps, label
        assert_nil maps.last.instance_variable_get(:@mutant_sources), label
      end
    end
  end

  # AE2: the setting off keeps 1.9.0: both tests load and no line prints.
  def test_without_the_setting_every_test_is_captured
    with_repo do |dir, a_src, b_src, a_test, b_test|
      config = run_config(dir, [a_src, b_src], [a_test, b_test], paired: false)
      _aggregate, _maps, err = run_and_capture_map(config)
      assert_path_exists marker(dir, "a")
      assert_path_exists marker(dir, "b")
      refute_includes err, "--since: running"
    end
  end

  # AE6: no mutant on a changed line returns before the map, as in #396, and
  # prints no narrowing line.
  def test_an_empty_scope_still_returns_before_the_map
    with_repo do |dir, a_src, b_src, a_test, b_test|
      File.write(a_src, File.read(a_src).sub(" # touched", ""))
      File.write(a_src, File.read(a_src).sub("class ScopeA\n", "class ScopeA\n  # note\n"))
      config = run_config(dir, [a_src, b_src], [a_test, b_test])
      aggregate = nil
      _out, err = capture_io do
        Mutineer::CoverageMap.stub(:new, ->(**) { flunk "built the coverage map (#396)" }) do
          aggregate, = Mutineer::Runner.execute(config)
        end
      end
      assert_equal 0, aggregate.total
      refute_includes err, "--since: running"
    end
  end

  private

  def scope_config(**overrides)
    Mutineer::Config.new(**{ sources: ROWS.keys, tests: ALL_TESTS.dup, tests_by_source: ROWS.dup,
                             project_root: ROOT, since: "HEAD" }.merge(overrides))
  end

  def with_repo
    Dir.mktmpdir("mutineer-since-scope") do |dir|
      a_src = File.join(dir, "a.rb")
      b_src = File.join(dir, "b.rb")
      a_test = File.join(dir, "a_test.rb")
      b_test = File.join(dir, "b_test.rb")
      File.write(a_src, "class ScopeA\n  def add(x, y)\n    x + y\n  end\nend\n")
      File.write(b_src, "class ScopeB\n  def add(x, y)\n    x + y\n  end\nend\n")
      File.write(a_test, test_body(dir, "a", "ScopeA"))
      File.write(b_test, test_body(dir, "b", "ScopeB"))
      git(dir, "init", "-q")
      git(dir, "config", "user.email", "t@t")
      git(dir, "config", "user.name", "t")
      git(dir, "add", ".")
      git(dir, "commit", "-qm", "base")
      File.write(a_src, File.read(a_src).sub("x + y", "x + y # touched"))
      yield dir, a_src, b_src, a_test, b_test
    end
  end

  def test_body(dir, name, klass)
    <<~RUBY
      File.write(#{marker(dir, name).dump}, "loaded\\n", mode: "a")
      require "minitest/autorun"
      require_relative #{name.dump} unless defined?(#{klass})
      class #{klass}Test < Minitest::Test
        def test_add
          assert_equal 5, #{klass}.new.add(2, 3)
        end
      end
    RUBY
  end

  def marker(dir, name) = File.join(dir, "#{name}_loaded.txt")

  def clear_markers(dir)
    %w[a b].each { |n| FileUtils.rm_f(marker(dir, n)) }
  end

  def git(dir, *args)
    assert system("git", "-C", dir, *args, out: File::NULL, err: File::NULL), "git #{args.join(' ')}"
  end

  # Runs the config and returns the result, every CoverageMap the run built,
  # and stderr. Each map records the test files it captured ({captured}).
  # With `track_hits`, each map records the answer of `cache_hit?`.
  def run_and_capture_map(config, track_hits: false)
    maps = []
    real_new = Mutineer::CoverageMap.method(:new)
    aggregate = nil
    _out, err = capture_subprocess_io do
      Mutineer::CoverageMap.stub(:new, lambda { |**kwargs|
        map = real_new.call(**kwargs)
        captured = map.instance_variable_set(:@captured_tests, [])
        map.define_singleton_method(:capture) { |test_path| super(test_path).tap { captured << File.basename(test_path) } }
        if track_hits
          hits = map.instance_variable_set(:@hits, [])
          map.define_singleton_method(:cache_hit?) { |cached| super(cached).tap { |hit| hits << hit } }
        end
        maps << map
        map
      }) do
        aggregate, = Mutineer::Runner.execute(config)
      end
    end
    [aggregate, maps, err]
  end

  # The test files a standalone map captured, by base name, sorted.
  def captured(map) = map.instance_variable_get(:@captured_tests).sort

  def run_config(dir, sources, tests, strategy: "reload", boot: nil, cache: "cache", paired: true, since: "HEAD",
                 only: nil)
    rows = sources.zip(tests).to_h { |src, test| [src, [test]] }
    Mutineer::Config.new(
      sources: sources, tests: tests, tests_by_source: rows, project_root: dir, since: since, only: only,
      since_paired_tests: paired, operators: OPS, strategy: strategy, boot: boot, jobs: 1,
      cache_dir: File.join(dir, cache), framework: "minitest"
    )
  end
end
