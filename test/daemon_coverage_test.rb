# frozen_string_literal: true

require_relative "test_helper"
require "mutineer/config"
require "mutineer/runner"
require "mutineer/daemon_client"
require "tmpdir"
require "stringio"

# #26/U7 — coverage narrowing restored on the daemon path. The daemon builds the
# coverage map app-side (Coverage started before boot) and ships it to the tool, which
# then runs each mutant against ONLY its covering tests and marks mutants on uncovered
# lines no_coverage (the Phase 1 regression, fixed). Proven against the fixture app.
class DaemonCoverageTest < Minitest::Test
  APP = File.expand_path("fixtures/rails_app", __dir__)

  def config_for(test_file)
    Mutineer::Config.new(
      sources: [File.join(APP, "app/models/order.rb")],
      tests: [File.join(APP, "test/models/#{test_file}")],
      project_root: APP, boot: "config/environment",
      rails: true, daemon: true, strategy: "reload", framework: "minitest"
    )
  end

  def boot_config(test_file)
    {
      project_root: APP, boot: File.join(APP, "config/environment"),
      load_paths: [File.join(APP, "test")], source_dirs: [File.join(APP, "app/models")],
      framework: "minitest", rails: true, schema: File.join(APP, "db/schema.rb"),
      coverage: true,
      sources: [File.join(APP, "app/models/order.rb")],
      tests: [File.join(APP, "test/models/#{test_file}")]
    }
  end

  # The daemon builds the map app-side and returns it over IPC (the U7 machinery).
  def test_daemon_builds_and_ships_a_coverage_map
    client = Mutineer::DaemonClient.new(boot: boot_config("order_test.rb"), app_root: APP).start
    data = begin
      client.coverage
    ensure
      client.quit
    end
    refute_nil data, "daemon returns a coverage payload"
    refute_empty data["map"], "the map is non-empty"
    assert data["map"].keys.any? { |k| k.start_with?("app/models/order.rb:") },
           "the map covers order.rb lines"
  end

  # #228: the map-building daemon suspends Coverage once the map is built, so a
  # mutant forked after it does not pay for it. The payload raises (an `error`
  # verdict) if Coverage still runs in the mutant.
  def test_coverage_is_suspended_in_a_mutant_after_the_map_is_built
    src = File.join(APP, "app/models/order.rb")
    client = Mutineer::DaemonClient.new(boot: boot_config("order_test.rb"), app_root: APP).start
    begin
      refute_empty client.coverage["map"]
      code = %(raise "Coverage is running" if Coverage.running?\n#{File.read(src)})
      verdict = client.request(id: 1, payload: { "code" => code, "source_file" => src },
                               tests: [File.join(APP, "test/models/order_test.rb")], timeout: 30)
      assert_equal "survived", verdict
    ensure
      client.quit
    end
  end

  # #248: SimpleCov in a test helper calls `Coverage.start` when Coverage is not
  # running. On the suspended Coverage of #228 that raised, and every mutant
  # scored `error`. The payload makes the same call before the tests load.
  def test_a_helper_can_start_coverage_in_a_mutant_after_the_map_is_built
    src = File.join(APP, "app/models/order.rb")
    client = Mutineer::DaemonClient.new(boot: boot_config("order_test.rb"), app_root: APP).start
    begin
      refute_empty client.coverage["map"]
      code = %(Coverage.start(lines: true) unless Coverage.running?\n#{File.read(src)})
      verdict = client.request(id: 1, payload: { "code" => code, "source_file" => src },
                               tests: [File.join(APP, "test/models/order_test.rb")], timeout: 30)
      assert_equal "survived", verdict
    ensure
      client.quit
    end
  end

  # #187: PriceList's class body runs at boot (a to_prepare initializer), so its
  # `price` line ran before any test. The daemon ships those load lines, and the
  # mutant is ran_at_load, not a false no_coverage.
  def test_a_line_that_ran_at_boot_is_ran_at_load_on_the_daemon_path
    config = Mutineer::Config.new(
      sources: [File.join(APP, "app/models/price_list.rb")],
      tests: [File.join(APP, "test/models/price_list_test.rb")],
      project_root: APP, boot: "config/environment",
      rails: true, daemon: true, strategy: "reload", framework: "minitest"
    )
    aggregate, = Mutineer::Runner.execute(config)
    statuses = aggregate.results.to_h { |r| [r.subject.name, r.status] }
    assert_equal({ price: :ran_at_load, discount: :killed }, statuses)
    assert_equal 100.0, aggregate.mutation_score
  end

  # #220: the daemon loads the --require files after the boot. TaxTable.rate runs
  # only when test/support/tax_setup.rb loads, so its mutant is ran_at_load, and
  # the test that reads that file's constant passes on the unmutated suite.
  def test_the_daemon_loads_the_require_files
    Dir.mktmpdir("mutineer-daemon-require") do |dir|
      config = Mutineer::Config.new(
        sources: [File.join(APP, "app/models/tax_table.rb")],
        tests: [File.join(APP, "test/models/tax_table_test.rb")],
        require_paths: ["test/support/tax_setup"], cache_dir: dir,
        project_root: APP, boot: "config/environment",
        rails: true, daemon: true, strategy: "reload", framework: "minitest"
      )
      aggregate, = Mutineer::Runner.execute(config)
      statuses = aggregate.results.to_h { |r| [r.subject.name, r.status] }
      assert_equal({ rate: :ran_at_load, round: :killed }, statuses)
      assert_equal 100.0, aggregate.mutation_score
    end
  end

  # #222: the coverage capture's worker DB starts as a copy of the base test DB
  # after the daemon boots, so the clean run sees the row the --require file
  # wrote (in a table with no fixture) and the run is not aborted as unclean.
  # DaemonWorkerDbTest proves the mutant forks on each worker slot.
  def test_worker_dbs_see_rows_written_while_the_daemon_boots
    [1, 2].each do |jobs|
      Dir.mktmpdir("mutineer-daemon-seed") do |dir|
        config = Mutineer::Config.new(
          sources: [File.join(APP, "app/models/tax_table.rb")],
          tests: [File.join(APP, "test/models/seeded_row_test.rb")],
          require_paths: ["test/support/seed_setup"], cache_dir: dir, jobs: jobs,
          project_root: APP, boot: "config/environment",
          rails: true, daemon: true, strategy: "reload", framework: "minitest"
        )
        aggregate, = Mutineer::Runner.execute(config)
        statuses = aggregate.results.to_h { |r| [r.subject.name, r.status] }
        assert_equal({ rate: :no_coverage, round: :killed }, statuses, "--jobs #{jobs}")
      end
    end
  end

  # R8: a mutant on a line no provided test exercises is no_coverage (excluded from
  # score), NOT run as a false survivor. The subtotal-only suite leaves total_cents
  # and free_shipping? uncovered, so their mutants must be no_coverage.
  def test_uncovered_lines_are_no_coverage_on_the_daemon_path
    aggregate, = Mutineer::Runner.execute(config_for("order_subtotal_only_test.rb"))
    assert_operator aggregate.no_coverage_count, :>, 0,
                    "mutants on the uncovered methods come back no_coverage"
    assert_operator aggregate.covered_count, :>, 0,
                    "subtotal_cents mutants are still run (covered)"
  end

  # A valid cached map cannot hide a routing failure from a newly registered
  # boot pool. The configuration cause must survive before clean tests run.
  def test_boot_inline_pool_reports_its_routing_error_with_a_cached_map
    previous = ENV.delete("MUTINEER_BOOT_INLINE_DB")
    # The SQLite pool check runs on a SQLite primary only (#332, KTD6).
    skip "SQLite primary only" if %w[postgres mysql].include?(ENV["DB"])

    Dir.mktmpdir("mutineer-boot-inline") do |dir|
      setup = File.join(dir, "inline_setup.rb")
      File.write(setup, <<~RUBY)
        if ENV["MUTINEER_BOOT_INLINE_DB"]
          class BootInlineRecord < ActiveRecord::Base
            self.abstract_class = true
            database = ENV.fetch("MUTINEER_BOOT_INLINE_DB")
            database = ActiveRecord::Base.connection_db_config.database if database == "primary"
            establish_connection(adapter: "sqlite3", database: database)
          end
        end
      RUBY
      config = config_for("order_subtotal_only_test.rb")
      config.cache_dir = File.join(dir, "cache")
      config.require_paths = [setup]
      Mutineer::Runner.execute(config)
      cache = File.join(config.cache_dir, "coverage.json")
      before = File.binread(cache)
      ["primary", File.join(dir, "inline.sqlite3"), "file:#{File.join(dir, 'inline.sqlite3')}"].each do |database|
        ENV["MUTINEER_BOOT_INLINE_DB"] = database
        error = nil
        capture_subprocess_io do
          error = assert_raises(Mutineer::DaemonBootError) { Mutineer::Runner.execute(config) }
        end
        assert_includes error.message, "config/database.yml"
        assert_includes error.message, database.start_with?("file:") ? "SQLite file: URI" : "inline SQLite database"
        refute_includes error.message, "unmutated suite is not green"
        assert_equal before, File.binread(cache)
      end
    end
  ensure
    previous ? ENV["MUTINEER_BOOT_INLINE_DB"] = previous : ENV.delete("MUTINEER_BOOT_INLINE_DB")
  end

  # #398: on a cache hit the daemon checks only the tests that cover the
  # sources. price_list_test.rb is red but covers no line of billing/fee.rb, so
  # no mutant can run it: the hit goes on, and a fresh capture still stops on it.
  # (Every test here loads Order through `fixtures :all`, so order.rb would not do.)
  def test_cache_hit_skips_a_red_test_that_covers_no_source_on_the_daemon_path
    Dir.mktmpdir("mutineer-daemon-hit") do |dir|
      tests = %w[billing/fee_test.rb price_list_test.rb].map { |t| File.join(APP, "test/models", t) }
      boot = boot_config("order_test.rb").merge(sources: [File.join(APP, "app/models/billing/fee.rb")], tests: tests)
      build = lambda do |cache|
        client = Mutineer::DaemonClient.new(boot: boot.merge(cache_dir: cache), app_root: APP).start
        begin
          client.coverage
        ensure
          client.quit
        end
      end
      build.(File.join(dir, "cache"))
      ENV["MUTINEER_FLUNK_PRICE_LIST"] = "1"
      hit = build.(File.join(dir, "cache"))
      miss = build.(File.join(dir, "fresh"))

      refute_empty hit["map"]
      refute_includes hit["map"].values.flatten, "test/models/price_list_test.rb"
      assert_empty hit["failed_clean_tests"]
      assert_equal %w[test/models/price_list_test.rb], miss["failed_clean_tests"], "the test really is red"
    ensure
      ENV.delete("MUTINEER_FLUNK_PRICE_LIST")
    end
  end

  # #594: under --since the daemon's clean check runs only the tests of the
  # sources that hold a mutant. price_list_test.rb is red and covers order.rb
  # (through `fixtures :all`), which holds no mutant: the hit goes on. Without
  # mutant_sources the same hit checks order.rb's tests and stops on it.
  def test_since_cache_hit_checks_only_the_tests_of_the_sources_that_hold_a_mutant_on_the_daemon_path
    Dir.mktmpdir("mutineer-daemon-594") do |dir|
      fee = File.join(APP, "app/models/billing/fee.rb")
      tests = %w[billing/fee_test.rb price_list_test.rb].map { |t| File.join(APP, "test/models", t) }
      boot = boot_config("order_test.rb").merge(sources: [fee, File.join(APP, "app/models/order.rb")], tests: tests)
      build = lambda do |cache, mutant_sources|
        client = Mutineer::DaemonClient.new(boot: boot.merge(cache_dir: cache, mutant_sources: mutant_sources),
                                            app_root: APP).start
        begin
          client.coverage
        ensure
          client.quit
        end
      end
      cache = File.join(dir, "cache")
      build.(cache, [fee])
      ENV["MUTINEER_FLUNK_PRICE_LIST"] = "1"
      assert_empty build.(cache, [fee])["failed_clean_tests"]
      assert_equal %w[test/models/price_list_test.rb], build.(cache, nil)["failed_clean_tests"]
    ensure
      ENV.delete("MUTINEER_FLUNK_PRICE_LIST")
    end
  end

  # #595: a new project file that git lists (here a YAML file the app could
  # read) refuses the saved map on the daemon path. The run captures every
  # test, so the red price_list_test.rb runs and is caught, where a cache hit
  # would skip it. The fixture app is a folder below the git root.
  def test_a_new_project_file_captures_every_test_on_the_daemon_path
    probe = File.join(APP, "config/probe_595.yml")
    Dir.mktmpdir("mutineer-daemon-595") do |dir|
      tests = %w[billing/fee_test.rb price_list_test.rb].map { |t| File.join(APP, "test/models", t) }
      boot = boot_config("order_test.rb").merge(sources: [File.join(APP, "app/models/billing/fee.rb")], tests: tests,
                                                cache_dir: File.join(dir, "cache"))
      build = lambda do
        client = Mutineer::DaemonClient.new(boot: boot, app_root: APP).start
        begin
          client.coverage
        ensure
          client.quit
        end
      end
      build.call
      File.write(probe, "probe: 1\n")
      ENV["MUTINEER_FLUNK_PRICE_LIST"] = "1"
      assert_equal %w[test/models/price_list_test.rb], build.call["failed_clean_tests"]
    ensure
      ENV.delete("MUTINEER_FLUNK_PRICE_LIST")
      FileUtils.rm_f(probe)
    end
  end

  def test_daemon_writes_the_coverage_cache_to_cache_dir
    Dir.mktmpdir("mutineer-daemon-cache") do |dir|
      config = config_for("order_subtotal_only_test.rb")
      config.cache_dir = dir
      Mutineer::Runner.execute(config)
      assert_path_exists File.join(dir, "coverage.json")
    end
  end

  # #517: --verbose reaches the map-building daemon, so its capture warning
  # shows the real error. The tool-side drain then adds the load note, because
  # the daemon cannot see the RUBYLIB it dropped. No load path finds
  # test_helper here, so every capture fails the way a dropped -Itest does.
  def test_capture_warning_shows_the_error_and_the_load_note_with_and_without_verbose
    [true, false].each do |verbose|
      Dir.mktmpdir("mutineer-daemon-517") do |dir|
        boot = boot_config("order_test.rb").merge(load_paths: [], cache_dir: dir, verbose: verbose)
        errio = StringIO.new
        with_env("RUBYLIB" => "test", "BUNDLER_ORIG_RUBYLIB" => nil) do
          client = Mutineer::DaemonClient.new(boot: boot, app_root: APP, errio: errio).start
          begin
            assert_equal %w[test/models/order_test.rb], client.coverage["failed_test_files"]
          ensure
            client.quit
          end
        end
        line = errio.string.lines.grep(/coverage skipped for test\/models\/order_test\.rb/).first.to_s
        # #537: the error and the note show in both modes; the frame only with --verbose.
        assert_includes line, "fork capture failed: LoadError: cannot load such file -- test_helper"
        # RUBYOPT is the caller's; it may also hold a -I, so the note may name both.
        assert_match(/\(the daemon does not pass your (RUBYOPT or )?RUBYLIB to the app;/, line)
        verbose ? assert_includes(line, " @ ") : refute_includes(line, " @ ")
      end
    end
  end
end
