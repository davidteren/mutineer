# frozen_string_literal: true

require_relative "test_helper"
require "English"
require "minitest/mock"
require "timeout"
require "tmpdir"
require "open3"
require "json"
require "stringio"
require "fileutils"
require "mutineer/config"
require "mutineer/daemon_backend"

# #58: DaemonBackend calls JobPlan (#75) for the invariants both backends must
# share (job collection, --since, coverage selection, path helpers). The split turned
# those intra-class calls into a cross-module contract, and every test that exercises
# it lives in DAEMON_TESTS — excluded from the Rails-free suite. So renaming or
# privatising one of these would leave `rake test`, the load smoke and yard:strict
# all green while the daemon path raises at runtime. These checks are Rails-free and
# daemon-free on purpose: they run in the default suite and fail the moment the
# contract moves.
class DaemonBackendContractTest < Minitest::Test
  # #495: the daemon's clean check seconds reach the map from its coverage
  # reply. A reply without the key reads as nil, never 0.0.
  def test_coverage_reply_carries_clean_check_seconds
    config = Struct.new(:project_root, :framework) do
      def full_reload? = false
    end.new(Dir.pwd, "minitest")
    reply = { "map" => { "a.rb:1" => ["t.rb"] }, "failed_test_files" => [], "clean_check_seconds" => 1.5 }
    map = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config)
    assert_in_delta 1.5, map.clean_check_seconds
    old = reply.except("clean_check_seconds")
    assert_nil Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(old), config)
                                      .clean_check_seconds
  end

  # #728: the narrowed files of a wide retry that passed reach the map, so
  # the report can name them. An older reply without the key reads as nil.
  def test_coverage_reply_carries_the_narrowed_clean_failure
    config = Struct.new(:project_root, :framework).new(Dir.pwd, "minitest")
    reply = { "map" => { "a.rb:1" => ["t.rb"] }, "failed_test_files" => [],
              "narrowed_clean_failed" => %w[a_test.rb b_test.rb] }
    map = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config)
    assert_equal %w[a_test.rb b_test.rb], map.narrowed_clean_failed
    old = reply.except("narrowed_clean_failed")
    assert_nil Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(old), config)
                                      .narrowed_clean_failed
  end

  # #728: a failed cache save sends a fallback reply. It still names the wide
  # retry, so a JSON-only run sees it.
  def test_a_fallback_reply_keeps_the_narrowed_clean_failure
    config = Struct.new(:project_root, :framework).new(Dir.pwd, "minitest")
    reply = { "map" => {}, "failed_test_files" => [], "error" => "Errno::EACCES: x",
              "narrowed_clean_failed" => %w[a_test.rb] }
    map = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config)
    assert_equal %w[a_test.rb], map.narrowed_clean_failed
  end

  # #728: so does an empty map from a capture that worked, which a narrowed
  # run and a full_reload run keep as a real map.
  def test_an_empty_real_map_keeps_the_narrowed_clean_failure
    config = Struct.new(:project_root, :framework).new(Dir.pwd, "minitest")
    reply = { "map" => {}, "failed_test_files" => [], "narrowed_clean_failed" => %w[a_test.rb] }
    map = nil
    _out, err = capture_io do
      map = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config, narrowed: true)
    end
    refute_predicate map, :fallback?
    assert_equal %w[a_test.rb], map.narrowed_clean_failed
    assert_includes err, "Pass --no-since-paired-tests to check."
  end

  # A reply whose map is empty (no test covers the sources) still ran the
  # clean check, so its seconds reach the timing even though no map returns.
  def test_an_empty_coverage_reply_keeps_its_clean_check_seconds
    config = Struct.new(:project_root, :framework) do
      def full_reload? = false
    end.new(Dir.pwd, "minitest")
    reply = { "map" => {}, "failed_test_files" => [], "clean_check_seconds" => 2.5 }
    timing = {}
    map = nil
    capture_io do
      map = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config, timing)
    end
    assert_nil map
    assert_in_delta 2.5, timing[:clean_check_seconds]
  end

  # #739 review: under --capture-only an empty daemon map says that the run
  # stops, not that every mutant runs, and returns no map.
  def test_capture_only_empty_daemon_map_says_the_run_stops
    config = Struct.new(:project_root, :framework).new(Dir.pwd, "minitest")
    reply = { "map" => {}, "failed_test_files" => [] }
    map = :unset
    _, err = capture_io do
      map = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config, {},
                                         capture_only: true)
    end
    assert_nil map
    assert_includes err, "(empty map); --capture-only stops."
    refute_match(/every mutant/, err)
  end

  # #739 review: under --capture-only an unchecked fallback raises with the
  # capture-only consequence, not the one about every mutant.
  def test_capture_only_unchecked_fallback_says_the_run_stops
    config = Struct.new(:project_root, :framework).new(Dir.pwd, "minitest")
    reply = { "map" => {}, "error" => "boom", "fallback_unchecked" => true }
    error = assert_raises(Mutineer::SmokeCheckError) do
      Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config, {},
                                   capture_only: true)
    end
    assert_includes error.message, "--capture-only stops. Fix the cause and run again."
    refute_match(/every mutant/, error.message)
  end

  # The JobPlan methods DaemonBackend calls across the module boundary.
  SHARED = %i[collect_jobs filter_since scope_since coverage_selection load_verdict test_load_roots source_dirs
              sweep_orphans abort_if_unclean!].freeze

  # Cheapest possible tripwire: privatising or renaming any of them breaks the
  # daemon path at runtime, and nothing else in the Rails-free suite would notice.
  def test_job_plan_publicly_answers_every_shared_invariant
    SHARED.each do |m|
      assert_respond_to Mutineer::JobPlan, m,
                        "DaemonBackend calls JobPlan.#{m}; making it private or renaming it " \
                        "breaks the daemon backend without failing the Rails-free suite"
    end
  end

  # A require cycle between runner.rb and daemon_backend.rb warns on every -w load,
  # and both Rake tasks set warning = false, so only a child process can see it. The
  # exit status and the loaded path are asserted too, or a failed load would pass this
  # by printing no warning either.
  def test_loading_the_gem_emits_no_circular_require_warning
    lib = File.expand_path("../lib", __dir__)
    script = 'require "mutineer"; print $LOADED_FEATURES.grep(/daemon_backend/).first.to_s'
    out = IO.popen([RbConfig.ruby, "-w", "-I#{lib}", "-e", script], err: %i[child out], &:read)
    status = $CHILD_STATUS

    assert_predicate status, :success?, "the child failed to load Mutineer, so this proved nothing:\n#{out}"
    assert_includes out, File.join(lib, "mutineer/daemon_backend.rb"),
                    "the child did not load this working tree, so this proved nothing"
    refute_match(/circular require/, out,
                 "a require cycle between runner.rb and daemon_backend.rb warns on every -w load")
  end

  # #75: every require_relative edge in lib/mutineer forms a DAG. Loading every
  # file enters every load-time cycle, wherever it is, and Ruby warns on each one.
  def test_loading_every_lib_file_emits_no_circular_require_warning
    lib = File.expand_path("../lib", __dir__)
    files = Dir[File.join(lib, "mutineer/**/*.rb")]
    script = 'ARGV.sort.each { |f| require f }; print $LOADED_FEATURES.size'
    out = IO.popen([RbConfig.ruby, "-w", "-I#{lib}", "-e", script, *files], err: %i[child out], &:read)

    assert_predicate $CHILD_STATUS, :success?, "the child failed to load every file, so this proved nothing:\n#{out}"
    refute_match(/circular require/, out, "a require_relative cycle in lib/mutineer warns on every -w load")
  end

  # #75: daemon_backend.rb requires what it references, so loading it alone
  # defines the shared job vocabulary it calls.
  def test_daemon_backend_loads_job_plan_on_its_own
    lib = File.expand_path("../lib", __dir__)
    script = 'require "mutineer/daemon_backend"; print Mutineer::JobPlan.respond_to?(:collect_jobs)'
    out = IO.popen([RbConfig.ruby, "-w", "-I#{lib}", "-e", script], err: %i[child out], &:read)

    assert_equal "true", out
  end

  # Exercises the shared helpers for real rather than by respond_to? alone:
  # boot_config routes through JobPlan.test_load_roots and JobPlan.source_dirs.
  def test_boot_config_resolves_load_roots_and_source_dirs
    Dir.mktmpdir("mutineer-contract") do |root|
      FileUtils.mkdir_p(File.join(root, "app/models"))
      FileUtils.mkdir_p(File.join(root, "test/models"))
      source = File.join(root, "app/models/order.rb")
      test   = File.join(root, "test/models/order_test.rb")
      File.binwrite(source, "class Order; end\n")
      File.binwrite(test, "require \"test_helper\"\n")
      File.binwrite(File.join(root, "test/test_helper.rb"), "\n")

      config = Mutineer::Config.new(sources: [source], tests: [test], project_root: root,
                                    framework: "minitest", rails: true, require_paths: ["test/support/setup"])
      boot = Mutineer::DaemonBackend.boot_config(config, [test])

      assert_equal [File.join(root, "test/support/setup")], boot[:require_paths],
                   "#220: the daemon loads the --require files after the boot"
      assert_includes boot[:load_paths], File.join(root, "test"),
                      "the test_helper root must reach the daemon so `require \"test_helper\"` resolves in each fork"
      assert_equal [File.join(root, "app/models")], boot[:source_dirs]
      assert_equal File.join(root, ".mutineer"), boot[:cache_dir]
      refute boot.key?(:schema), "#317: the booted daemon asks Rails for the schema file; the tool does not guess"
      assert boot[:rails]
      refute boot[:coverage], "worker daemons boot with Coverage off; only the map-building daemon enables it"
      assert_nil boot[:capture_timeout], "no --capture-timeout: the daemon uses the default"
      assert_equal false, boot[:verbose], "#517: no --verbose, so the capture warning stays generic"
      config.verbose = true
      assert_equal true, Mutineer::DaemonBackend.boot_config(config, [test], coverage: true)[:verbose],
                   "#517: --verbose reaches the map-building daemon"
      config.verbose = false
      config.capture_timeout = 300
      assert_equal 300, Mutineer::DaemonBackend.boot_config(config, [test], coverage: true)[:capture_timeout],
                   "PR #183 review: the map-building daemon gets --capture-timeout"
    end
  end

  # #491: DaemonServer#boot! unshifts each load_paths entry in turn, so the
  # list carries the load_path directories reversed, then the test roots.
  # With no load_path the list is the test roots alone, as before.
  def test_boot_config_puts_load_path_directories_behind_the_test_roots
    Dir.mktmpdir("mutineer-contract") do |root|
      test = File.join(root, "test/models/order_test.rb")
      FileUtils.mkdir_p(File.dirname(test))
      File.binwrite(File.join(root, "test/test_helper.rb"), "\n")
      roots = Mutineer::JobPlan.test_load_roots([test])

      config = Mutineer::Config.new(sources: [], tests: [test], project_root: root, framework: "minitest")
      assert_equal roots, Mutineer::DaemonBackend.boot_config(config, [test])[:load_paths]

      config.extra_load_paths = ["a", "b", "/abs/c"]
      boot = Mutineer::DaemonBackend.boot_config(config, [test])
      assert_equal ["/abs/c", File.join(root, "b"), File.join(root, "a"), *roots], boot[:load_paths]
      assert_equal [File.join(root, "a"), File.join(root, "b"), "/abs/c"], boot[:extra_load_paths],
                   "the written order, for the coverage cache key"
    end
  end

  # Only a parallel worker daemon gets the shared names: one worker shares
  # nothing, so its daemon runs no shared-database check.
  def test_boot_config_sends_shared_databases_only_to_parallel_workers
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest",
                                  shared_databases: %w[cable])

    assert_equal %w[cable], Mutineer::DaemonBackend.boot_config(config, [], parallel: true)[:shared_databases]
    assert_empty Mutineer::DaemonBackend.boot_config(config, [])[:shared_databases]
    assert_empty Mutineer::DaemonBackend.boot_config(config, [], coverage: true)[:shared_databases]
  end

  # Each worker daemon of a parallel run checks the databases its tests used
  # (#337). Every other daemon is told it is not parallel.
  def test_boot_config_tells_only_parallel_workers_they_are_parallel
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest")

    assert_equal true, Mutineer::DaemonBackend.boot_config(config, [], parallel: true)[:parallel]
    assert_equal false, Mutineer::DaemonBackend.boot_config(config, [])[:parallel]
    assert_equal false, Mutineer::DaemonBackend.boot_config(config, [], coverage: true)[:parallel]
  end

  def test_boot_config_carries_the_worker_number
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest")

    assert_equal 0, Mutineer::DaemonBackend.boot_config(config, [])[:worker]
    assert_equal 2, Mutineer::DaemonBackend.boot_config(config, [], worker: 2)[:worker]
  end

  # #595: the report and the baseline reach the daemon's coverage map, so its
  # cache does not count them as changed project files. Both resolve against
  # the working directory, as Reporter and Baseline read them.
  def test_boot_config_sends_the_report_and_the_baseline_as_own_paths
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest")
    assert_equal [], Mutineer::DaemonBackend.boot_config(config, [])[:own_paths]

    config.output = "out/report.json"
    config.baseline = "/abs/baseline.json"
    assert_equal [File.expand_path("out/report.json"), "/abs/baseline.json"],
                 Mutineer::DaemonBackend.boot_config(config, [])[:own_paths]

    # A name that is not UTF-8 is left out, so the boot line is written and no
    # converted copy (report-?.json) can match another file.
    config.output = (+"/abs/report-\xFF.json").force_encoding(Encoding::UTF_8)
    boot = Mutineer::DaemonBackend.boot_config(config, [])
    assert_equal ["/abs/baseline.json"], boot[:own_paths]
    JSON.generate(boot)
  end

  # #594: only a --since run sends the sources that hold a mutant; a run
  # without it sends nil, so the daemon's clean check keeps every source.
  # A name that is not UTF-8 sends nil too: the wide check is the safe side.
  def test_boot_config_sends_the_sources_that_hold_a_mutant_only_when_given
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest")
    assert_nil Mutineer::DaemonBackend.boot_config(config, [], coverage: true)[:mutant_sources]
    assert_equal [File.expand_path("app/a.rb")],
                 Mutineer::DaemonBackend.boot_config(config, [], coverage: true, mutant_sources: ["app/a.rb"])[:mutant_sources]
    odd = (+"/abs/a-\xFF.rb").force_encoding(Encoding::UTF_8)
    boot = Mutineer::DaemonBackend.boot_config(config, [], coverage: true, mutant_sources: ["/abs/b.rb", odd])
    assert_nil boot[:mutant_sources]
    JSON.generate(boot)
  end

  # The daemon's database report, as RailsWorkerDb.database_names gives it
  # for Postgres or MySQL: each worker copies only the primary.
  TWO_DATABASES = { "names" => %w[primary cable], "primary" => "primary", "copied" => %w[primary] }.freeze

  def test_a_second_database_forces_one_worker_and_names_it
    count = nil
    _out, err = capture_io { count = worker_count_for(TWO_DATABASES, [], 4) }

    assert_equal 1, count
    assert_includes err, "each worker copies only primary; this app also has cable. Mutineer runs one worker."
    assert_includes err, "under shared_databases (Rails 7.1 or later): cable."
    assert_includes err, "SQLite file databases on Rails 7.1 or later"
  end

  # A report from an older daemon has no "copied": only the primary counts
  # as copied, so a second database still forces one worker.
  def test_a_report_without_copied_treats_only_the_primary_as_copied
    legacy = { "names" => %w[primary cable], "primary" => "primary" }
    count = nil
    _out, err = capture_io { count = worker_count_for(legacy, [], 4) }
    assert_equal 1, count
    assert_includes err, "each worker copies only primary; this app also has cable."
  end

  # On SQLite each worker copies every file database, so nothing is left to
  # share. A database the daemon did not copy still forces one worker.
  def test_copied_databases_need_no_shared_databases
    sqlite = { "names" => %w[primary cable], "primary" => "primary", "copied" => %w[primary cable] }
    mixed  = { "names" => %w[primary cable queue], "primary" => "primary", "copied" => %w[primary cable] }
    _out, sqlite_err = capture_io { assert_equal 4, worker_count_for(sqlite, [], 4) }
    assert_empty sqlite_err

    count = nil
    _out, err = capture_io { count = worker_count_for(mixed, [], 4) }

    assert_equal 1, count
    assert_includes err, "each worker copies only primary, cable; this app also has queue."
  end

  def test_fallback_warning_excludes_shared_files_from_the_copied_names
    mixed = { "names" => %w[primary cable queue], "primary" => "primary", "copied" => %w[primary cable] }
    count = nil
    _out, err = capture_io { count = worker_count_for(mixed, %w[cable], 4) }

    assert_equal 1, count
    assert_includes err, "each worker copies only primary; this app also has queue outside shared_databases."
    refute_includes err, "each worker copies only primary, cable"
  end

  def test_shared_databases_lifts_the_one_worker_limit
    count = nil
    _out, err = capture_io { count = worker_count_for(TWO_DATABASES, %w[cable], 4) }

    assert_equal 4, count
    assert_empty err
  end

  def test_one_database_or_one_worker_keeps_the_count_without_a_warning
    one = { "names" => %w[primary], "primary" => "primary" }
    _out, err = capture_io do
      assert_equal 4, worker_count_for(one, [], 4)
      assert_equal 1, worker_count_for(TWO_DATABASES, [], 1)
      assert_equal 3, worker_count_for(nil, [], 3), "no worker-DB adapter: nothing to count"
    end
    assert_empty err
  end

  # #640, #625: more than one worker and no database report. The run keeps
  # its workers and says that they share one store, once.
  UnroutedClient = Struct.new(:databases, :active_record)

  def test_a_rails_app_with_no_active_record_warns_and_keeps_the_count
    err = unrouted_warning(rails: true, active_record: false, workers: 4)
    assert_equal 1, err.lines.size, err
    assert_includes err, "no ActiveRecord database"
    assert_includes err, "4 workers"
    assert_includes err, "--jobs 1"
  end

  def test_a_boot_run_without_rails_in_an_active_record_app_warns
    err = unrouted_warning(rails: false, active_record: true, workers: 3)
    assert_equal 1, err.lines.size, err
    assert_includes err, "--boot without --rails"
    assert_includes err, "3 workers"
    assert_includes err, "or --rails if this is a Rails app"
    assert_includes err, "--jobs 1"
  end

  # A --rails daemon that could not load its worker-database code.
  def test_a_rails_run_with_active_record_and_no_report_warns_without_the_boot_cause
    err = unrouted_warning(rails: true, active_record: true, workers: 2)
    assert_equal 1, err.lines.size, err
    assert_includes err, "the workers get no database of their own in this run. Mutineer keeps 2 workers."
    refute_includes err, "--boot"
    refute_includes err, "no ActiveRecord database"
  end

  def test_no_unrouted_warning_for_one_worker_a_plain_boot_app_or_a_report
    assert_empty unrouted_warning(rails: true, active_record: false, workers: 1)
    assert_empty unrouted_warning(rails: false, active_record: false, workers: 4)
    one = { "names" => %w[primary], "primary" => "primary" }
    assert_empty unrouted_warning(rails: true, active_record: true, workers: 4, databases: one)
  end

  # #695: the workers connect from a hash, so a connects_to can move them
  # back to the base database. One worker shares with no one.
  def test_a_hash_route_warns_and_keeps_the_count
    hash_route = { "names" => %w[primary], "primary" => "primary", "hash_route" => true }
    err = unrouted_warning(rails: true, active_record: true, workers: 3, databases: hash_route)
    assert_equal 1, err.lines.size, err
    assert_includes err, "(#695)"
    assert_includes err, "3 workers"
    assert_includes err, "--jobs 1"
    assert_empty unrouted_warning(rails: true, active_record: true, workers: 1, databases: hash_route)
  end

  # The warning comes from prepare_run, which runs once for a run.
  def test_prepare_run_prints_the_unrouted_warning_once
    Dir.mktmpdir("mutineer-prepare") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root, framework: "minitest", rails: true)
      client = Object.new
      client.define_singleton_method(:start) { self }
      client.define_singleton_method(:databases) { nil }
      client.define_singleton_method(:active_record) { false }
      client.define_singleton_method(:provision) { |_count| nil }
      client.define_singleton_method(:coverage) do
        { "map" => { "app/order.rb:1" => ["test/order_test.rb"] }, "failed_test_files" => [] }
      end
      client.define_singleton_method(:quit) { nil }

      count = nil
      _out, err = capture_io do
        Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          _map, count, = Mutineer::DaemonBackend.send(:prepare_run, config, [], 4)
        end
      end
      assert_equal 4, count
      assert_equal 1, err.scan("no ActiveRecord database").size, err
    end
  end

  # A typo matches no config. The database it meant stays counted, so the run
  # keeps one worker, and the warning names the real configs.
  def test_an_unknown_shared_database_warns_and_lifts_nothing
    count = nil
    _out, err = capture_io { count = worker_count_for(TWO_DATABASES, %w[cabel], 4) }

    assert_equal 1, count
    assert_includes err, "shared_databases names no test database: cabel. This app has primary, cable."
    assert_includes err, "this app also has cable outside shared_databases. Mutineer runs one worker."
  end

  # A pool no worker can point at its own copy forces one worker before any
  # mutant runs, with one warning that names it (#337).
  def test_an_unrouted_pool_forces_one_worker_and_names_it
    unrouted = { "names" => %w[primary], "primary" => "primary", "unrouted" => ["InlineRecord (x)"] }
    count = nil
    _out, err = capture_io { count = worker_count_for(unrouted, [], 4) }

    assert_equal 1, count
    assert_equal 1, err.scan("Mutineer runs one worker").size
    assert_includes err, "a worker cannot point at its own copy: InlineRecord (x)."
    assert_includes err, "Pass --jobs 1 to stop this message."
    assert_includes err, "list it in shared_databases (Rails 7.1 or later) to run in parallel."

    _out, err = capture_io { assert_equal 1, worker_count_for(unrouted, [], 1) }
    assert_empty err, "one worker asked for: nothing to warn about"
  end

  # A label holds the config's database value. A URL in it keeps its password
  # out of the warning.
  def test_the_unrouted_warning_hides_a_password
    unrouted = { "names" => %w[primary], "primary" => "primary",
                 "unrouted" => ["InlineRecord (postgres://app:s3cr3t-pass@db.example/inline)"] }
    _out, err = capture_io { worker_count_for(unrouted, [], 4) }

    refute_includes err, "s3cr3t-pass"
    assert_includes err, "InlineRecord ("
  end

  # The rule order: a listed primary still stops the run, and the unrouted
  # warning comes before the uncopied-database one. A report from an older
  # daemon with no "unrouted" key counts as none.
  def test_unrouted_pools_keep_the_rule_order
    unrouted = TWO_DATABASES.merge("unrouted" => ["InlineRecord (x)"])
    assert_raises(Mutineer::ConfigError) { worker_count_for(unrouted, %w[primary], 4) }

    _out, err = capture_io { assert_equal 1, worker_count_for(unrouted, [], 4) }
    refute_includes err, "this app has 2 databases", "one warning, the first rule that applies"

    _out, err = capture_io { assert_equal 4, worker_count_for({ "names" => %w[primary], "primary" => "primary" }, [], 4) }
    assert_empty err
  end

  # Each worker copies the primary database. Sharing it would leave the other
  # database unisolated, so the run stops before any mutant, at any worker count.
  def test_listing_the_primary_database_is_a_config_error
    [4, 1].each do |workers|
      error = assert_raises(Mutineer::ConfigError) { worker_count_for(TWO_DATABASES, %w[primary cable], workers) }
      assert_includes error.message, "shared_databases lists primary, the database each worker copies."
    end
  end

  # The first daemon lists the databases. When it cannot boot, nobody counted
  # them, so the run must not start a second worker that could share one.
  # A --boot app without --rails has no database routing, so it keeps its workers.
  def test_a_failed_first_boot_keeps_one_worker_on_rails
    client = Object.new
    client.define_singleton_method(:start) { raise Mutineer::DaemonBootError, "boom" }
    results = {}
    _out, err = capture_io do
      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        [true, false].each do |rails|
          config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest",
                                        rails: rails)
          results[rails] = Mutineer::DaemonBackend.send(:prepare_run, config, [], 4)
        end
      end
    end

    # The fifth of six: the deadline of the check a worker must run (#733).
    assert_equal [nil, 1, nil, nil, 600, true], results[true]
    assert_equal [nil, 4, nil, nil, 600, true], results[false]
    assert_includes err, "daemon coverage map unavailable"
    assert_equal 1, err.scan("could not list this app's databases (the first daemon did not boot); " \
                             "Mutineer runs one worker.").size
  end

  # A stand-in first daemon whose provision raises WorkerDatabaseRefused.
  def refusing_client(detail, databases = { "names" => %w[primary], "primary" => "primary" })
    client = Object.new
    client.instance_variable_set(:@covered, false)
    client.instance_variable_set(:@base, false)
    def client.start = self
    def client.quit = nil
    client.define_singleton_method(:databases) { databases }
    def client.covered = @covered
    def client.base = @base
    def client.use_base_database = (@base = true)
    client.define_singleton_method(:provision) { |_slots| raise Mutineer::WorkerDatabaseRefused, detail }
    def client.coverage
      @covered = true
      { "map" => {}, "failed_test_files" => [] }
    end
    client
  end

  # 20-D2: a refused copy (here an in-memory database) never reaches a
  # mutant on a worker database. The default daemon takes the one-worker
  # fallback: routing off, one worker on the test database itself ("base"),
  # coverage on the same daemon. A written --daemon stops before coverage.
  def test_a_refused_copy_gives_the_default_daemon_one_worker_on_the_test_database
    detail = 'NotImplementedError: worker-DB isolation needs a file or named database (got ":memory:").'
    client = refusing_client(detail)
    config = Mutineer::Config.resolve({ rails: true, tests: ["test/order_test.rb"], jobs: 4 }, {})
    result = nil
    _out, err = capture_io do
      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        result = Mutineer::DaemonBackend.send(:prepare_run, config, [], 4)
      end
    end
    assert_equal [1, client, "base", nil, false], result[1..]
    assert client.base, "routing must be off before coverage"
    assert client.covered
    assert_equal 1, err.scan("This run uses one daemon worker on the test database itself.").size
    assert_includes err, detail

    written = refusing_client(detail)
    config = Mutineer::Config.resolve({ rails: true, daemon: true, tests: ["test/order_test.rb"], jobs: 4 }, {})
    error = assert_raises(Mutineer::WorkerDatabaseRefused) do
      Mutineer::DaemonClient.stub(:new, ->(**) { written }) do
        Mutineer::DaemonBackend.send(:prepare_run, config, [], 4)
      end
    end
    assert_equal detail, error.message
    refute written.covered, "a written --daemon must stop before coverage"
    refute written.base
  end

  # The shared-store warning names the count that runs, so it comes after the
  # fallback: a run on one worker must not also say that it keeps 4 (#695).
  def test_a_refused_copy_prints_no_hash_route_warning_for_the_requested_count
    client = refusing_client("refused", { "names" => %w[primary], "primary" => "primary", "hash_route" => true })
    config = Mutineer::Config.resolve({ rails: true, tests: ["test/order_test.rb"], jobs: 4 }, {})
    result = nil
    _out, err = capture_io do
      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        result = Mutineer::DaemonBackend.send(:prepare_run, config, [], 4)
      end
    end
    assert_equal 1, result[1]
    assert_includes err, "This run uses one daemon worker"
    refute_includes err, "keeps 4 workers"
  end

  # The "base" worker routes nothing, and the run lock is not its job.
  def test_boot_config_passes_the_base_role
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest", rails: true)
    assert_equal "base", Mutineer::DaemonBackend.boot_config(config, [], db_role: "base")[:db_role]
  end

  # R12: with no worker-DB adapter, Mutineer cannot isolate the workers'
  # data, so the default daemon runs one worker and says why. A written
  # --daemon keeps the count, as in 1.x (#640).
  def test_default_daemon_with_no_worker_database_adapter_runs_one_worker
    counts = nil
    _out, err = capture_io do
      counts = [true, false].map { |by_default| Mutineer::DaemonBackend.send(:worker_count_for, nil, [], 4, by_default: by_default) }
    end
    assert_equal [1, 4], counts
    assert_equal 1, err.scan("this app has no ActiveRecord database, so Mutineer cannot give each worker its own data. " \
                             "Mutineer runs one worker.").size
    _out, err = capture_io { Mutineer::DaemonBackend.send(:worker_count_for, nil, [], 1, by_default: true) }
    assert_empty err
  end

  # A failed lookup must not lift the guard: an uncounted database could be
  # shared without anyone listing it.
  def test_a_failed_database_lookup_keeps_one_worker
    failed = { "error" => "ActiveRecord::ConnectionNotEstablished: no pool" }
    count = nil
    _out, err = capture_io { count = worker_count_for(failed, %w[cable], 4) }

    assert_equal 1, count
    assert_includes err, "could not list this app's databases (ActiveRecord::ConnectionNotEstablished: no pool); " \
                         "Mutineer runs one worker."
    _out, err = capture_io { assert_equal 1, worker_count_for(failed, [], 1) }
    assert_empty err, "one worker was asked for, so nothing changes"
  end

  # A failed lookup that still names the primary keeps the usage error: the
  # run exits 2 instead of falling back to one worker.
  def test_a_failed_lookup_still_rejects_a_listed_primary
    failed = { "error" => "no pool", "primary" => "primary" }
    error = assert_raises(Mutineer::ConfigError) { worker_count_for(failed, %w[primary], 4) }
    assert_includes error.message, "shared_databases lists primary"

    _out, err = capture_io { assert_equal 1, worker_count_for(failed.merge("primary" => nil), %w[primary], 4) }
    assert_includes err, "could not list this app's databases (no pool)"
  end

  # Devin on #557 (#496): a narrowed run whose kept tests pass but cover no
  # source line gets an empty map from a capture that worked. That is a real
  # map: an uncovered mutant is no_coverage, as in the full run, where other
  # tests keep the map non-empty. Without narrowing, the 1.9.0 fallback (run
  # every test) stays.
  def test_a_narrowed_run_keeps_an_empty_daemon_map_as_a_real_map
    with_jobs do |jobs, config, source_map|
      reply = { "map" => {}, "failed_test_files" => [], "clean_check_seconds" => 1.0 }
      client = Struct.new(:coverage).new(reply)
      map = nil
      _out, err = capture_io do
        map = Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config, {}, narrowed: true)
      end
      refute_nil map, "a narrowed empty map must not fall back to every test"
      refute_includes err, "coverage map unavailable"
      assert_includes err, "kept cover no source line, so every mutant that did not run at load scores no_coverage"
      refute_predicate map, :fallback?
      never_runs = Object.new
      def never_runs.request(**) = raise("a mutant with no covering test must not run")
      result = Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, never_runs, 0, config, map, [], source_map)
      assert_predicate result, :no_coverage?, "job_result gives the coverage verdict, as in process"

      # The fallback map of a failed build still runs every kept test.
      broken = { "map" => {}, "error" => "boom", "load_lines" => ["app/other.rb:1"] }
      fallback = nil
      _out, err = capture_io do
        fallback = Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(broken), config,
                                                {}, narrowed: true)
      end
      assert_predicate fallback, :fallback?
      assert_includes err, "the test files since_paired_tests kept"
      runs = Object.new
      def runs.request(**) = "killed"
      def runs.last_cause = nil
      result = Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, runs, 0, config, fallback, [], source_map)
      assert_predicate result, :killed?

      capture_io do
        assert_nil Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config, {}),
                   "an empty map without narrowing keeps the full-suite fallback"
      end
      failed = { "map" => {}, "failed_test_files" => ["test/a_test.rb"] }
      assert_raises(Mutineer::SmokeCheckError, "no coverage and a failed capture stops the run, as in process") do
        Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(failed), config, {},
                                     narrowed: true)
      end
      error = { "map" => {}, "error" => "boom" }
      capture_io do
        assert_nil Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(error), config,
                                                {}, narrowed: true), "a failed capture still falls back"
      end
    end
  end

  # #729: a failed build whose fallback clean check could not run stops the
  # run. The fallback would run every --test file with each mutant, so a red
  # one would count as a kill. A build whose check ran keeps the fallback (#730).
  def test_a_failed_build_with_no_fallback_clean_check_stops_the_run
    with_jobs do |_jobs, config, _source_map|
      reply = { "map" => {}, "failed_test_files" => [], "fallback_unchecked" => true,
                "error" => "Errno::EACCES: Permission denied @ rb_sysopen - .mutineer/coverage.json.tmp" }
      error = assert_raises(Mutineer::SmokeCheckError) do
        Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config, {})
      end
      assert_includes error.message, "Errno::EACCES"
      assert_includes error.message, "a failing one would count as a kill"

      reply.delete("fallback_unchecked")
      reply["failed_clean_tests"] = []
      capture_io do
        assert_nil Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply),
                                                config, {}), "a green fallback clean check keeps the fallback"
      end

      reply["failed_clean_tests"] = [Mutineer::CoverageMap::FALLBACK_CLEAN_LABEL]
      error = assert_raises(Mutineer::SmokeCheckError) do
        Mutineer::DaemonBackend.send(:coverage_map_from_client, Struct.new(:coverage).new(reply), config, {})
      end
      assert_includes error.message, Mutineer::CoverageMap::FALLBACK_CLEAN_LABEL
    end
  end

  # #733: a daemon that dies during the build, or fails to boot, sends no
  # reply, so no clean check ran. #758: a finished build leaves the files whose
  # capture failed out of its check. An error reply, and an empty map with no
  # failed capture, checked every file.
  def test_a_build_that_did_not_check_every_file_is_unchecked
    with_jobs do |_jobs, config, _source_map|
      dead = Object.new
      def dead.coverage = nil
      gone = Object.new
      def gone.coverage = raise(Mutineer::DaemonBootError, "daemon is not running")
      reply = { "map" => {}, "failed_test_files" => [], "error" => "boom", "failed_clean_tests" => [] }
      green = { "map" => {}, "failed_test_files" => [], "failed_clean_tests" => [] }
      failed = green.merge("failed_test_files" => ["test/a_test.rb"])
      replies = Struct.new(:coverage)
      { dead => true, gone => true, replies.new(reply) => false, replies.new(green) => false,
        replies.new(failed) => true, replies.new(failed.merge("load_lines" => ["app/other.rb:1"])) => true }.each do |client, unchecked|
        flagged = no_reply = false
        _out, err = capture_io do
          map = Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config, {},
                                             on_unchecked: ->(_measured, lost) { flagged, no_reply = true, lost })
          assert map.nil? || map.fallback?, client.inspect
        end
        assert_equal unchecked, flagged, client.inspect
        assert_equal [dead, gone].include?(client), no_reply, client.inspect
        assert_equal unchecked, err.include?("; checking the unmutated tests first, then running every mutant"), err
      end
    end
  end

  # #733: prepare_run gives a build whose daemon died (no coverage reply) the
  # deadline of the worker's check, and a build with a map none. A failed
  # capture uses the deadline the daemon sent (#758).
  def test_prepare_run_gives_an_unchecked_build_the_check_deadline
    Dir.mktmpdir("mutineer-prepare") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root, framework: "minitest",
                                    capture_timeout: 5)
      failed = { "map" => {}, "failed_test_files" => ["test/a_test.rb"] }
      { nil => 25, { "map" => { "app/order.rb:1" => ["test/order_test.rb"] }, "failed_test_files" => [] } => nil,
        failed.merge("fallback_clean_timeout" => 44) => 44 }
        .each do |reply, seconds|
          client = Object.new
          client.define_singleton_method(:start) { self }
          client.define_singleton_method(:databases) { nil }
          client.define_singleton_method(:active_record) { false }
          client.define_singleton_method(:provision) { |_count| nil }
          client.define_singleton_method(:coverage) { reply }
          client.define_singleton_method(:quit) { nil }
          result = nil
          capture_io do
            Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
              result = Mutineer::DaemonBackend.send(:prepare_run, config, [], 1, {})
            end
          end
          seconds.nil? ? assert_nil(result[4], reply.inspect) : assert_equal(seconds, result[4], reply.inspect)
        end
    end
  end

  # #733, #728: execute hands the check deadline (nil for none) to both run paths, and the
  # build's narrowed files to the JSON report. The serial path also gets the database role (#245).
  def test_execute_passes_the_check_deadline_and_the_narrowed_files_on
    with_jobs do |jobs, config, source_map|
      map = Mutineer::CoverageMap.from_data(map: {}, failed_test_files: [], project_root: config.project_root,
                                           narrowed_clean_failed: %w[test/a_test.rb])
      { 1 => :run_serial, 2 => :run_parallel }.each do |count, path|
        [44, nil].each do |seconds|
          seen = role = nil
          Mutineer::JobPlan.stub(:collect_jobs, [jobs, [], source_map, {}]) do
            Mutineer::DaemonBackend.stub(:prepare_run, [map, count, nil, "base", seconds]) do
              Mutineer::DaemonBackend.stub(path, ->(*, clean_check:, db_role: nil, **) { seen, role = clean_check, db_role; [] }) do
                _aggregate, _map, extras = Mutineer::DaemonBackend.execute(config, [])
                assert_equal %w[test/a_test.rb], extras[:narrowed_clean_failed]
              end
            end
          end
          seconds.nil? ? assert_nil(seen, path) : assert_equal(seconds, seen, path)
          path == :run_serial ? assert_equal("base", role) : assert_nil(role)
        end
      end
    end
  end

  # #733: with clean_check, both paths run every kept test unmutated on the
  # first worker before any mutant, with the deadline it gets. A red,
  # timed-out or errored check stops the run before any mutant runs.
  def test_an_unchecked_fallback_runs_the_clean_check_before_any_mutant
    with_jobs do |jobs, config, source_map|
      config.capture_timeout = 3
      { "survived" => nil, "killed" => /Failed: combined suite \(every --test file\)/,
        "timeout" => /timed out after 15s.*above 3\. The check before the fallback waits at least 5 times --capture-timeout\./,
        "error" => /could not run the unmutated --test files before its fallback \(gone\)/ }
        .each do |verdict, message|
          %i[run_serial run_parallel].each do |path|
            sent = []
            client = Object.new
            client.define_singleton_method(:start) { self }
            client.define_singleton_method(:quit) { nil }
            client.define_singleton_method(:last_cause) { "gone" }
            client.define_singleton_method(:request) do |id:, payload:, tests:, timeout:, worker: 0|
              sent << [id, payload, tests, timeout, worker]
              sleep 0.001 if id.negative? # the clock ticks in microseconds on macOS
              id.negative? ? verdict : "killed"
            end
            args = path == :run_serial ? [jobs, config, %w[/t/a_test.rb], nil, source_map] :
                                         [jobs, 2, config, %w[/t/a_test.rb], nil, source_map]
            timing = { clean_check_seconds: 100.0 } # the build's own check (#758)
            run = lambda do
              Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
                Mutineer::DaemonBackend.send(path, *args, nil, timing, clean_check: 15)
              end
            end
            if message
              error = assert_raises(Mutineer::SmokeCheckError, "#{path} #{verdict}") { run.call }
              assert_match message, error.message
              assert_equal 1, sent.size, "#{path} #{verdict}: no mutant runs after a failed check"
            else
              assert_equal 2, run.call.size
              assert_equal 3, sent.size
            end
            assert_equal [-1, nil, %w[/t/a_test.rb], 15, 0], sent.first, "#{path} #{verdict}"
            assert_operator timing[:clean_check_seconds], :>, 100.0, "#{path} #{verdict}: the check adds to clean check time"
          end
        end
    end
  end

  # #496: with `since_paired_tests`, the coverage daemon gets only the tests
  # paired with the source that has a job, and still gets every source. With
  # `--baseline` (#552 item 3), it gets every test and nothing narrows.
  # With `--only`, the clean check keeps the tests of every source (#722).
  def test_since_paired_tests_narrows_the_tests_sent_to_the_daemon
    [nil, "base.json"].each { |baseline| assert_daemon_since_tests(baseline) }
    assert_daemon_since_tests(nil, only: "ScopeA#t")
  end

  # One `--daemon` run of {test_since_paired_tests_narrows_the_tests_sent_to_the_daemon}.
  def assert_daemon_since_tests(baseline, only: nil)
    Dir.mktmpdir("mutineer-daemon-since") do |root|
      FileUtils.mkdir_p(File.join(root, "app"))
      %w[a b].each { |n| File.write(File.join(root, "app/#{n}.rb"), "class Scope#{n.upcase}\n  def t(x) = x + 1\nend\n") }
      sources = %w[app/a.rb app/b.rb].map { |s| File.join(root, s) }
      tests = %w[test/a_test.rb test/b_test.rb]
      config = Mutineer::Config.new(sources: sources, tests: tests, project_root: root, framework: "minitest",
                                    since: "HEAD", since_paired_tests: true, rails: true, daemon: true,
                                    baseline: baseline, only: only, tests_by_source: sources.zip(tests.map { |t| [t] }).to_h)
      stop = Class.new(StandardError)
      boots = []
      narrowed_flags = []
      real_prepare = Mutineer::DaemonBackend.method(:prepare_run)
      seen_extras = nil
      keep_a = lambda { |jobs, ignored, *_rest, extras:, **_kw|
        seen_extras = extras
        [jobs.select { |s,| s.file.end_with?("a.rb") }, ignored, jobs.size]
      }
      _out, err = capture_io do
        Mutineer::JobPlan.stub(:scope_since, keep_a) do
          Mutineer::DaemonClient.stub(:new, lambda { |boot:, **|
            boots << boot
            raise stop
          }) do
            Mutineer::DaemonBackend.stub(:prepare_run, lambda { |*args, narrowed: false, **kwargs|
              narrowed_flags << narrowed
              real_prepare.call(*args, narrowed: narrowed, **kwargs)
            }) do
              assert_raises(stop) { Mutineer::DaemonBackend.execute(config, [Mutineer::Mutators::Arithmetic]) }
            end
          end
        end
      end

      assert_equal sources, boots.first[:sources]
      # #594: the daemon's clean check gets the source that holds a mutant,
      # and nil under --only, so the check keeps every source (#722).
      if only
        assert_nil boots.first[:mutant_sources]
      else
        assert_equal [File.join(root, "app/a.rb")], boots.first[:mutant_sources]
      end
      assert_equal tests, config.tests, "the caller's config keeps the full list"
      if baseline
        assert_equal tests.map { |t| File.join(root, t) }, boots.first[:tests]
        assert_equal File.join(root, ".mutineer"), boots.first[:cache_dir]
        refute_includes err, "--since: running"
        assert_equal [false], narrowed_flags
        assert_equal false, seen_extras[:tests_narrowed], "the JSON report gets tests_narrowed false (#552)"
      else
        assert_equal [File.join(root, "test/a_test.rb")], boots.first[:tests]
        assert_equal File.join(root, ".mutineer/since"), boots.first[:cache_dir],
                     "the daemon keeps the narrowed map in its own folder (#553)"
        assert_includes err, "running 1 of 2 test files"
        assert_equal [true], narrowed_flags, "the map build is told the list was narrowed"
        assert_equal true, seen_extras[:tests_narrowed], "the JSON report gets tests_narrowed true (#552)"
      end
    end
  end

  # Mutatable fixture for the daemon-path tests: one arithmetic operator, so the
  # Arithmetic mutator yields a real Mutation to send through job_result.
  SOURCE = "class Order\n  def total(a, b)\n    a + b\n  end\nend\n"

  # A real job pair, so the daemon paths run their actual code and the only stubbed
  # thing is the daemon itself. Stubbing job_result instead would bypass the very
  # rescue these tests exist to pin.
  def with_jobs
    Dir.mktmpdir("mutineer-daemon") do |root|
      FileUtils.mkdir_p(File.join(root, "app"))
      path = File.join(root, "app/order.rb")
      File.binwrite(path, SOURCE)
      subject = Mutineer::Project.discover([path]).first
      mutations = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, SOURCE)
      config = Mutineer::Config.new(sources: [path], tests: [], project_root: root, framework: "minitest")
      jobs = [[subject, mutations.first, "id-0"], [subject, mutations.first, "id-1"]]
      yield jobs, config, { path => SOURCE }
    end
  end

  # A daemon that dies on ONE mutant is DaemonClient's business: it respawns and
  # answers "error" for that mutant. The run must carry on, identically on both
  # paths, or --jobs N stops matching --jobs 1.
  def test_a_crash_running_one_mutant_is_an_error_verdict_on_both_paths
    with_jobs do |jobs, config, source_map|
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(id:, **) = id.zero? ? "error" : "killed"
      def client.last_cause = nil

      %i[run_serial run_parallel].each do |path|
        args = path == :run_serial ? [jobs, config, [], nil, source_map] : [jobs, 2, config, [], nil, source_map]
        results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          Mutineer::DaemonBackend.send(path, *args)
        end

        assert_equal 2, results.size, "#{path}: every input job must keep a slot"
        assert_predicate results[0], :error?
        assert_match(/daemon verdict: error/, results[0].details)
        # subject and mutation, not just id: the reporter needs all three to place
        # an errored mutant at its file and line, and dropping them still passes an
        # id-only assertion.
        assert_equal "id-0", results[0].id
        assert_equal jobs[0][0], results[0].subject
        assert_equal jobs[0][1], results[0].mutation
        assert_predicate results[1], :killed?
        assert_equal jobs[1][0], results[1].subject
      end
    end
  end

  # #388: the cause the daemon's child sent becomes the errored mutant's details.
  def test_a_daemon_cause_reaches_the_result_on_both_paths
    with_jobs do |jobs, config, source_map|
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(id:, **) = id.zero? ? "error" : "killed"
      def client.last_cause = "ArgumentError: enum declared twice"

      %i[run_serial run_parallel].each do |path|
        args = path == :run_serial ? [jobs, config, [], nil, source_map] : [jobs, 2, config, [], nil, source_map]
        results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          Mutineer::DaemonBackend.send(path, *args)
        end

        assert_equal "ArgumentError: enum declared twice", results[0].details, path
        assert_predicate results[1], :killed?
      end
    end
  end

  # #256: the daemon always reloads the whole file, and a concern's `included`
  # block does not run again in a class that already includes it. So a def in
  # that block is unplaceable and never sent to the daemon.
  def test_an_included_block_def_is_unplaceable_without_a_request
    with_jobs do |jobs, config, source_map|
      subject, mutation, id = jobs.first
      hook = subject.dup
      hook.hook_block = true
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(**) = raise("an unplaceable mutant must not reach the daemon")
      results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        Mutineer::DaemonBackend.send(:run_serial, [[hook, mutation, id]], config, [], nil, source_map)
      end

      assert_equal %i[unplaceable], results.map(&:status)
      assert_equal hook, results.first.subject

      # A :maybe selection stays no_coverage, as in-process (Runner.run).
      coverage_map = Object.new
      def coverage_map.map = { "app/order.rb:3" => ["test/order_test.rb"] }
      statuses = %i[maybe run].map do |kind|
        Mutineer::JobPlan.stub(:coverage_selection, [kind, ["test/order_test.rb"]]) do
          Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
            Mutineer::DaemonBackend.send(:run_serial, [[hook, mutation, id]], config, [], coverage_map, source_map)
          end
        end.first.status
      end
      assert_equal %i[no_coverage unplaceable], statuses
    end
  end

  # #297: a def in a concern's hook block that reload can place goes to the
  # daemon with the stored def in its code and the hook-def values to place it.
  def test_a_placeable_hook_def_sends_the_stored_def
    path = File.expand_path("fixtures/singleton/concern_class_methods.rb", __dir__)
    source = File.binread(path)
    subject = Mutineer::Project.discover([path], only: "ConcernPricing#doubled").first
    mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
    config = Mutineer::Config.new(sources: [path], tests: [], project_root: File.dirname(path), framework: "minitest")
    sent = []
    client = Object.new
    def client.start = self
    def client.quit = nil
    client.define_singleton_method(:request) do |payload:, **|
      sent << payload
      "killed"
    end
    results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
      Mutineer::DaemonBackend.send(:run_serial, [[subject, mutation, "id-0"]], config, [], nil, { path => source })
    end

    assert_equal %i[killed], results.map(&:status)
    assert_includes sent.first["code"], "::Mutineer::ConcernBlocks.store_hook_def do"
    assert_match(%r{store_hook_def do\n\s*def doubled\(x\)\s+x / 2\s+end\nend}, sent.first["code"])
    assert_equal({ "line" => 23, "name" => "doubled", "singleton" => false }, sent.first["hook_def"])
  end

  # #479 and #492: the payload carries the reload text with a call superclass
  # kept, and the run's callback-growth log when one is set, and only then.
  def test_the_payload_keeps_a_call_superclass_and_carries_the_growth_log
    path = File.expand_path("fixtures/call_superclass.rb", __dir__)
    source = File.binread(path)
    subject = Mutineer::Project.discover([path], only: "InclusionValue#switch?").first
    mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, source).first
    config = Mutineer::Config.new(sources: [path], tests: [], project_root: File.dirname(path), framework: "minitest")
    sent = []
    client = Object.new
    def client.start = self
    def client.quit = nil
    client.define_singleton_method(:request) do |payload:, **|
      sent << payload
      "killed"
    end
    [nil, "/tmp/growth.log"].each do |log|
      Mutineer::ReloadGuards.callback_growth_log = log
      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        Mutineer::DaemonBackend.send(:run_serial, [[subject, mutation, "id-0"]], config, [], nil, { path => source })
      end
    end

    assert_includes sent.first["code"], "kept_superclass(::Module.nesting.first, :InclusionValue)"
    refute sent.first.key?("callback_growth_log")
    assert_equal "/tmp/growth.log", sent.last["callback_growth_log"]
  ensure
    Mutineer::ReloadGuards.callback_growth_log = nil
  end

  # The reload text the daemon payload carries for the first mutant of `only`.
  #
  # @return [String]
  def payload_code(fixture, only, strategy: "reload", operator: Mutineer::Mutators::Comparison)
    path = File.expand_path("fixtures/#{fixture}", __dir__)
    source = File.binread(path)
    subject = Mutineer::Project.discover([path], only: only).first
    mutation = operator.new.mutations_for(subject, source).first
    config = Mutineer::Config.new(sources: [path], tests: [], project_root: File.dirname(path), framework: "minitest",
                                  strategy: strategy, daemon: true)
    sent = []
    client = Object.new
    def client.start = self
    def client.quit = nil
    client.define_singleton_method(:request) do |payload:, **|
      sent << payload
      "killed"
    end
    Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
      Mutineer::DaemonBackend.send(:run_serial, [[subject, mutation, "id-0"]], config, [], nil, { path => source })
    end
    sent.first["code"]
  end

  # #512: the payload wraps only the value a superclass local write sets, as
  # in process, so the daemon child still sets the local.
  def test_the_payload_keeps_a_superclass_that_sets_a_local
    code = payload_code("local_superclass.rb", "Quad#four?")
    assert_includes code, "(base = ::Mutineer::ReloadGuards.kept_superclass(::Module.nesting.first, :Quad) {"
  end

  # #503, #528: the payload keeps a builder constant the file assigns, and runs
  # its block again on the live class, as in process.
  def test_the_payload_keeps_a_superclass_constant_the_file_assigns
    code = payload_code("const_superclass.rb", "Row#three?")
    assert_includes code, "BaseRow = ::Mutineer::ReloadGuards.reopened_constant(::Module.nesting.first, :BaseRow, " \
                          "-> { Struct.new(:v) }) do"
  end

  # #529: the daemon reloads like the in-process child, so a def in the value
  # of a constant `||=` is unplaceable there too, and never reaches the daemon.
  # #573: so is a def that a `defined?(X) || ...` guard skips.
  def test_a_def_in_an_or_constant_is_unplaceable_without_a_request
    { "or_constant.rb" => "OrCell#one?", "guard_forms.rb" => "GuardTwo#two?" }.each do |file, name|
      path = File.expand_path("fixtures/#{file}", __dir__)
      source = File.binread(path)
      subject = Mutineer::Project.discover([path], only: name).first
      mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, source).first
      config = Mutineer::Config.new(sources: [path], tests: [], project_root: File.dirname(path), framework: "minitest")
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(**) = raise("an unplaceable mutant must not reach the daemon")
      results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        Mutineer::DaemonBackend.send(:run_serial, [[subject, mutation, "id-0"]], config, [], nil, { path => source })
      end
      assert_equal %i[unplaceable], results.map(&:status), name
      assert results.first.subject.not_reloaded, "the cause is the #529 or #573 mark"
    end
  end

  # #615: a `||=` in a lambda the load only stores is not marked, so the
  # daemon gets the request, as for any placeable mutant.
  def test_a_def_in_an_or_constant_in_a_stored_lambda_reaches_the_daemon
    path = File.expand_path("fixtures/lambda_or_builder.rb", __dir__)
    source = File.binread(path)
    subject = Mutineer::Project.discover([path], only: "LambdaOrPoint#value").first
    refute subject.not_reloaded
    mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
    config = Mutineer::Config.new(sources: [path], tests: [], project_root: File.dirname(path), framework: "minitest")
    client = Object.new
    def client.start = self
    def client.quit = nil
    def client.requests = (@requests ||= [])
    def client.request(**kwargs)
      requests << kwargs
      "killed"
    end
    results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
      Mutineer::DaemonBackend.send(:run_serial, [[subject, mutation, "id-0"]], config, [], nil, { path => source })
    end
    assert_equal %i[killed], results.map(&:status)
    assert_equal 1, client.requests.size, "the mutant reached the daemon"
  end

  # #187: the daemon's map ships the lines that ran at boot, and a survivor on
  # one of them is ran_at_load, as in-process. --fail-fast stops on a survivor
  # only, so it runs on past these.
  def test_a_survivor_on_a_line_that_ran_at_boot_is_ran_at_load
    with_jobs do |jobs, config, source_map|
      config.fail_fast = true
      cov = Object.new
      def cov.start = self
      def cov.quit = nil
      def cov.coverage = { "map" => { "app/order.rb:3" => ["test/order_test.rb"] }, "failed_test_files" => [],
                           "failed_clean_tests" => [], "load_lines" => ["app/order.rb:3"],
                           "load_methods" => ["app/order.rb:2:2"] }
      coverage_map = Mutineer::DaemonClient.stub(:new, ->(**) { cov }) do
        Mutineer::DaemonBackend.build_coverage_map(config, [])
      end
      assert coverage_map.ran_at_load?(File.join(config.project_root, "app/order.rb"), 3)
      assert coverage_map.method_ran_at_load?(File.join(config.project_root, "app/order.rb"), 2, 2)

      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(id:, **) = id.zero? ? "survived" : "killed"
      results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], coverage_map, source_map)
      end

      assert_equal %i[ran_at_load killed], results.map(&:status)
      assert_equal %w[id-0 id-1], results.map(&:id)
      # #286: it survived its test first, as in-process.
      assert_predicate results.first, :tested_at_load?
    end
  end

  # #712, R2 cover the siblings: the daemon path reads the placement record as
  # in-process (Runner.run). The sent text names the record's file. A child
  # that loaded the text and never ran the mutated def loses its verdict. A def
  # that ran keeps it, and so does a reply with no record.
  def test_the_placement_record_takes_the_verdict_of_a_mutant_the_daemon_did_not_place
    with_jobs do |jobs, config, source_map|
      coverage_map = Mutineer::CoverageMap.new(source_paths: config.sources, test_paths: [])
      { ["l", :run] => %i[unplaceable unplaceable], ["ld", :run] => %i[survived killed], ["", :run] => %i[survived killed],
        ["l", :maybe] => %i[no_coverage no_coverage] }.each do |(record, kind), statuses|
        sent = []
        client = Object.new
        client.define_singleton_method(:start) { self }
        client.define_singleton_method(:quit) { nil }
        client.define_singleton_method(:request) do |id:, payload:, **|
          path = payload["code"][/ReloadGuards\.mark_placement\("([^"]+)", "l"\)/, 1]
          sent << [payload["code"], path]
          File.write(path, record)
          id.zero? ? "survived" : "killed"
        end
        results = Mutineer::JobPlan.stub(:coverage_selection, [kind, ["/p/test/order_test.rb"]]) do
          Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
            Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], coverage_map, source_map)
          end
        end
        assert_equal statuses, results.map(&:status), [record, kind].inspect
        assert_equal 2, sent.size
        sent.each do |code, path|
          assert_includes code, "(begin; ::Mutineer::ReloadGuards.mark_placement(#{path.dump}, \"d\"); def total"
          refute File.exist?(path), "the record's file is removed after the job"
        end
      end
    end
  end

  # #712: no folder takes the placement record. The daemon writes its payload
  # beside the source, so the job still runs, without a probe in the text, and
  # the result says that nothing checked the placement.
  def test_a_job_runs_when_no_folder_takes_the_placement_record
    with_jobs do |jobs, config, source_map|
      sent = []
      client = Object.new
      client.define_singleton_method(:start) { self }
      client.define_singleton_method(:quit) { nil }
      client.define_singleton_method(:request) do |id:, payload:, **|
        sent << payload["code"]
        id.zero? ? "survived" : "killed"
      end
      results = Tempfile.stub(:create, ->(*) { raise Errno::EACCES }) do
        Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, source_map)
        end
      end
      assert_equal [[:survived, true], [:killed, true]], results.map { |r| [r.status, r.placement_unknown] }
      assert_equal 2, sent.size
      assert(sent.none? { |code| code.include?("mark_placement") })
    end
  end

  # #254: tests that may not have run the mutant (a `:maybe` selection) count a
  # kill, and a survivor is no_coverage, as in-process.
  def test_a_maybe_selection_turns_a_survivor_into_no_coverage
    with_jobs do |jobs, config, source_map|
      cov = Object.new
      def cov.start = self
      def cov.quit = nil
      def cov.coverage = { "map" => { "app/order.rb:3" => ["test/order_test.rb"] }, "failed_test_files" => [],
                           "failed_clean_tests" => [], "load_lines" => [] }
      coverage_map = Mutineer::DaemonClient.stub(:new, ->(**) { cov }) do
        Mutineer::DaemonBackend.build_coverage_map(config, [])
      end
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.sent = (@sent ||= [])
      def client.request(id:, tests:, **)
        sent << tests
        id.zero? ? "survived" : "killed"
      end
      results = Mutineer::JobPlan.stub(:coverage_selection, [:maybe, ["/p/test/order_test.rb"]]) do
        Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], coverage_map, source_map)
        end
      end

      assert_equal %i[no_coverage killed], results.map(&:status)
      assert_equal [["/p/test/order_test.rb"]] * 2, client.sent, "the daemon runs only the :maybe tests"
    end
  end

  # A combined clean check that timed out in the daemon reaches the user as a
  # timeout: the client must pass `clean_timeouts` on to the map, or a
  # --daemon run reports a red suite with the seed hint again (#476).
  def test_a_daemon_clean_check_timeout_is_reported_as_a_timeout
    with_jobs do |_jobs, config, _source_map|
      cov = Object.new
      def cov.start = self
      def cov.quit = nil
      def cov.coverage = { "map" => {}, "failed_test_files" => [], "failed_clean_tests" => ["combined suite"],
                           "clean_timeouts" => { "combined suite" => 180 } }
      err = assert_raises(Mutineer::SmokeCheckError) do
        Mutineer::DaemonClient.stub(:new, ->(**) { cov }) do
          Mutineer::DaemonBackend.build_coverage_map(config, [])
        end
      end
      assert_includes err.message, "timed out after 180s"
      refute_includes err.message, "not green"
    end
  end

  # #500: the coverage build and the clean check get the same RUBYOPT/RUBYLIB
  # note as a mutant (#491), for the Minitest and the RSpec error layouts.
  def test_daemon_coverage_load_errors_name_the_dropped_load_variables
    load_env = { "RUBYLIB" => "test/support", "BUNDLER_ORIG_RUBYLIB" => nil,
                 "RUBYOPT" => nil, "BUNDLER_ORIG_RUBYOPT" => nil }
    with_jobs do |_jobs, config, _source_map|
      { "minitest" => "1) Error:\nRedTest#test_x:\nLoadError: cannot load such file -- helpers",
        "rspec" => "An error occurred while loading ./spec/x_spec.rb.\nFailure/Error: require \"helpers\"\n\n" \
                   "LoadError:\n  cannot load such file -- helpers" }.each do |kind, detail|
        reply = { "map" => {}, "failed_test_files" => [], "failed_clean_tests" => ["red_test.rb"],
                  "failed_clean_details" => { "red_test.rb" => detail } }
        cov = Object.new
        cov.define_singleton_method(:coverage) { reply }
        err = with_env(load_env) do
          assert_raises(Mutineer::SmokeCheckError) { Mutineer::DaemonBackend.send(:coverage_map_from_client, cov, config) }
        end
        assert_includes err.message, "does not pass your RUBYLIB to the app", kind
        refute_includes err.message, "test/support", kind
      end

      cov = Object.new
      def cov.coverage = { "map" => {}, "failed_test_files" => [], "error" => "LoadError: cannot load such file -- helpers" }
      _out, warned = capture_io do
        with_env(load_env) { Mutineer::DaemonBackend.send(:coverage_map_from_client, cov, config) }
      end
      assert_match(/cannot load such file -- helpers \(the daemon does not pass your RUBYLIB/, warned)

      # A boot failure wraps the LoadError after its own class name.
      _out, warned = capture_io do
        with_env(load_env) do
          Mutineer::DaemonBackend.send(:warn_coverage_fallback,
                                       "Mutineer::DaemonBootError: boot failed: LoadError: cannot load such file -- x")
        end
      end
      assert_includes warned, "does not pass your RUBYLIB to the app"
    end
  end

  # The daemon side of the same contract: the coverage reply carries the map's
  # `clean_timeouts`, so the client above has something to read.
  def test_the_daemon_coverage_reply_carries_clean_timeouts
    require "coverage"
    require "mutineer/daemon_server"
    server = Mutineer::DaemonServer
    server.instance_variable_set(:@cfg, {})
    cmap = Object.new
    def cmap.build_via_fork(**) = self
    def cmap.map = {}
    def cmap.failed_test_files = []
    def cmap.failed_clean_tests = ["combined suite"]
    def cmap.failed_clean_details = {}
    def cmap.clean_timeouts = { "combined suite" => 241 }
    def cmap.clean_check_seconds = 0.5
    def cmap.fallback_clean_timeout = 44
    def cmap.narrowed_clean_failed = %w[a_test.rb b_test.rb]
    def cmap.load_lines = []
    def cmap.load_methods = []
    def cmap.stale_reach = {}
    def cmap.timings = {}
    reply = Coverage.stub(:running?, false) do
      Mutineer::CoverageMap.stub(:new, ->(**) { cmap }) { server.send(:build_coverage_map) }
    end
    assert_equal({ "combined suite" => 241 }, reply["clean_timeouts"])
    # #495: and the clean check seconds, which the tool reports as timing.
    assert_in_delta 0.5, reply["clean_check_seconds"]
    # #728: and the narrowed set that failed while the wide set passed.
    assert_equal %w[a_test.rb b_test.rb], reply["narrowed_clean_failed"]
    # #758: and the deadline for a worker's check of every --test file.
    assert_equal 44, reply["fallback_clean_timeout"]
  ensure
    server&.instance_variable_set(:@cfg, nil)
  end

  # An empty test map still falls back to the full --test set, but the boot
  # lines it came with must still classify a survivor on one of them.
  def test_an_empty_map_runs_every_test_and_keeps_the_boot_lines
    with_jobs do |jobs, config, source_map|
      cov = Object.new
      def cov.start = self
      def cov.quit = nil
      def cov.coverage = { "map" => {}, "failed_test_files" => [], "failed_clean_tests" => [],
                           "load_lines" => ["app/order.rb:3"] }
      coverage_map = nil
      _, err = capture_io do
        coverage_map = Mutineer::DaemonClient.stub(:new, ->(**) { cov }) do
          Mutineer::DaemonBackend.build_coverage_map(config, [])
        end
      end
      assert_match(/running every mutant against the full --test set/, err)

      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.tests = @tests ||= []
      def client.request(id:, tests:, **)
        self.tests << tests
        id.zero? ? "survived" : "killed"
      end
      results = Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        Mutineer::DaemonBackend.send(:run_serial, jobs, config, ["/abs/all_test.rb"], coverage_map, source_map)
      end

      assert_equal %i[ran_at_load killed], results.map(&:status)
      assert_equal [["/abs/all_test.rb"]] * 2, client.tests, "an empty map narrows nothing"
    end
  end

  # DaemonClient raises this only after exhausting its restart budget: the daemon is
  # gone, and close_io has already run, so every later request would fail too. Scoring
  # the rest against it would print a score covering a fraction of the run.
  def test_daemon_giving_up_ends_the_run_on_both_paths
    with_jobs do |jobs, config, source_map|
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(**) = raise(Mutineer::DaemonBootError, "daemon crashed 3 times; aborting the run")

      %i[run_serial run_parallel].each do |path|
        args = path == :run_serial ? [jobs, config, [], nil, source_map] : [jobs, 2, config, [], nil, source_map]
        assert_raises(Mutineer::DaemonBootError, "#{path} must not score a run the daemon abandoned") do
          Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
            Mutineer::DaemonBackend.send(path, *args)
          end
        end
      end
    end
  end

  # A fault in the tool-side work (apply, the Prism parse, coverage selection) is
  # deterministic: it hits every mutant. Turning it into N error verdicts would empty
  # the denominator and blame the daemon, so it must stay fatal.
  def test_a_tool_side_fault_still_ends_the_run
    with_jobs do |jobs, config, _source_map|
      client = Object.new
      def client.start = self
      def client.quit = nil
      def client.request(**) = "killed"

      # An empty source_map makes mutation.apply fail on nil, before the daemon call.
      assert_raises(StandardError) do
        Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, {})
        end
      end
    end
  end

  # DaemonBootError is not the only way a client dies: close_io nils the pipes before
  # a respawn, so a client whose respawn failed would otherwise fail per-mutant
  # forever and let the run score every remaining mutant against nothing.
  def test_a_client_whose_pipes_are_gone_reports_itself_dead
    client = Mutineer::DaemonClient.allocate
    client.instance_variable_set(:@stdin, nil)

    error = assert_raises(Mutineer::DaemonBootError) do
      client.request(id: 0, payload: {}, tests: [], timeout: 1)
    end
    assert_match(/not running/, error.message)
  end

  # `--since` matching nothing is the normal case for a docs-only PR, and README
  # documents that flag for PR CI. Booting the app once for the coverage map and
  # again per worker, to score zero mutants, is pure waste.
  def test_an_empty_job_list_boots_nothing
    Dir.mktmpdir("mutineer-empty") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root,
                                    framework: "minitest", jobs: 4)

      Mutineer::DaemonClient.stub(:new, ->(**) { flunk "booted a daemon for zero jobs" }) do
        aggregate, source_map = Mutineer::DaemonBackend.execute(config, [])

        assert_equal 0, aggregate.total
        assert_empty source_map
      end
    end
  end

  # The daemon sweeps its orphaned temps at boot. Nothing boots on an empty run, so
  # a file left by a hard-killed run would survive. One an older version left in
  # app/models without the dot breaks the app's own Zeitwerk boot (#253).
  def test_an_empty_job_list_still_sweeps_orphaned_daemon_temps
    Dir.mktmpdir("mutineer-sweep") do |root|
      FileUtils.mkdir_p(File.join(root, "app"))
      source = File.join(root, "app/order.rb")
      File.binwrite(source, SOURCE)
      orphan = File.join(root, "app/mutineer_daemon20260101-#{unused_pid}-abcdef.rb")
      File.binwrite(orphan, "class Order; end\n")

      config = Mutineer::Config.new(sources: [source], tests: [], project_root: root,
                                    framework: "minitest", only: ["NoSuchMethod"])

      Mutineer::DaemonClient.stub(:new, ->(**) { flunk "booted a daemon for zero jobs" }) do
        Mutineer::DaemonBackend.execute(config, [])
      end

      refute_path_exists orphan, "a zero-job run must still clear orphaned daemon temps"
    end
  end

  # #250: a daemon that crashes mid-mutant orphans its child, which lives on
  # until its watchdog fires. The run can end, or abort, first. The sweep
  # waits that moment out, so the file cannot break the app's next boot.
  def test_a_run_sweeps_a_daemon_temp_whose_child_dies_just_after_the_run
    with_jobs do |jobs, config, source_map|
      child = fork do
        sleep 0.3
        exit!(0)
      end
      Process.detach(child)
      orphan = File.join(config.project_root, "app/.mutineer_daemon20260101-#{child}-abcdef.rb")
      aborting_run = lambda do |*|
        File.binwrite(orphan, "class Order; end\n")
        raise Mutineer::DaemonBootError, "daemon gave up"
      end
      Mutineer::JobPlan.stub(:collect_jobs, [jobs, [], source_map, {}]) do
        Mutineer::DaemonBackend.stub(:prepare_run, [nil, 1]) do
          Mutineer::DaemonBackend.stub(:run_serial, aborting_run) do
            assert_raises(Mutineer::DaemonBootError) { Mutineer::DaemonBackend.execute(config, []) }
          end
        end
      end

      refute_path_exists orphan, "the run must clear the file once its child is gone"
    end
  end

  # Same input, same answer on the other backend that can know before it pays: the
  # smoke check runs the whole suite to calibrate a timeout no mutant would use.
  def test_an_empty_job_list_skips_the_external_smoke_check
    Dir.mktmpdir("mutineer-empty-ext") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root,
                                    framework: "minitest", test_command: "false")

      Mutineer::ExternalBackend.stub(:smoke_check!, ->(*) { flunk "ran the suite for zero jobs" }) do
        aggregate, = Mutineer::Runner.execute(config)

        assert_equal 0, aggregate.total
      end
    end
  end

  # #126: every backend suppresses by the ids collect_jobs computes and hands the
  # new-to-old id map back unchanged (migrate and the old-id warning read it).
  # All mutants are ignored, so neither backend boots or runs anything.
  def test_backends_carry_the_collect_jobs_ids_and_id_map
    Dir.mktmpdir("mutineer-ids") do |root|
      source = File.join(root, "order.rb")
      # `label` has no arithmetic, so it is the one method with no mutants (#386).
      text = SOURCE.sub(/end\n\z/, "\n  def label\n    :order\n  end\nend\n")
      File.binwrite(source, text)
      ops = Mutineer::MutatorRegistry.resolve(%w[arithmetic])
      probe = Mutineer::Config.new(sources: [source], project_root: root)
      jobs, = Mutineer::JobPlan.collect_jobs(probe, ops)
      refute_empty jobs
      ignore = jobs.map { |j| j[2] }

      config = ->(**kw) { Mutineer::Config.new(sources: [source], project_root: root, framework: "minitest",
                                                operators: %w[arithmetic], ignore: ignore, **kw) }
      _, expected_ignored, _, extras = Mutineer::JobPlan.collect_jobs(config.(), ops)
      refute extras.key?(:legacy_ignore_matches)

      daemon = Mutineer::DaemonClient.stub(:new, ->(**) { flunk "booted a daemon" }) do
        Mutineer::DaemonBackend.execute(config.(daemon: true), ops)
      end
      external = Mutineer::ExternalBackend.stub(:smoke_check!, ->(*) { flunk "ran the suite" }) do
        Mutineer::Runner.execute(config.(test_command: "false %{files}"))
      end
      [daemon, external].each do |aggregate, _, run_extras|
        assert_equal expected_ignored.map(&:id), aggregate.results.map(&:id)
        refute run_extras.key?(:legacy_ignore_matches)
        refute_empty extras[:id_map]
        assert_equal extras[:id_map], run_extras[:id_map]
        # The method counts (#386) reach every backend's report unchanged.
        assert_equal 2, extras[:subjects]
        assert_equal [{ subject: "Order#label", file: source, line: 6 }], extras[:unmutated_subjects]
        assert_equal extras[:subjects], run_extras[:subjects]
        assert_equal extras[:unmutated_subjects], run_extras[:unmutated_subjects]
      end
    end
  end

  # #374: a run that never forks still returns the dropped-copy ids collect_jobs recorded.
  def test_backends_carry_dropped_copy_ids
    Dir.mktmpdir("mutineer-copies") do |root|
      source = File.join(root, "str.rb")
      File.binwrite(source, "class Str\n  def a\n    \"hi\" # mutineer:disable-line\n  end\nend\n")
      ops = Mutineer::MutatorRegistry.resolve(%w[literal_mutation string_literal])
      config = lambda { |**kw|
        Mutineer::Config.new(sources: [source], project_root: root, framework: "minitest",
                             operators: %w[literal_mutation string_literal], **kw)
      }
      jobs, ignored, _map, extras = Mutineer::JobPlan.collect_jobs(config.call, ops)
      assert_empty jobs
      assert_equal 1, ignored.size
      refute_empty extras[:copies]

      daemon = Mutineer::DaemonClient.stub(:new, ->(**) { flunk "booted a daemon" }) do
        Mutineer::DaemonBackend.execute(config.call(daemon: true), ops)
      end
      external = Mutineer::ExternalBackend.stub(:smoke_check!, ->(*) { flunk "ran the suite" }) do
        Mutineer::Runner.execute(config.call(test_command: "false %{files}"))
      end
      [daemon, external].each do |_aggregate, _map, run_extras|
        assert_equal extras[:copies], run_extras[:copies]
        assert_equal extras[:dropped_id_map], run_extras[:dropped_id_map]
      end
    end
  end

  # A daemon that dies before accepting the boot payload makes the write raise
  # Errno::EPIPE. Left as a SystemCallError it reaches the CLI as the plain
  # system-error stop (exit 3), without the daemon's message.
  def test_a_daemon_that_dies_before_the_handshake_is_a_boot_error
    client = Mutineer::DaemonClient.allocate
    client.instance_variable_set(:@boot, {})
    client.instance_variable_set(:@app_root, Dir.pwd)
    client.instance_variable_set(:@errio, StringIO.new)
    def client.app_env = {}
    def client.send_line(_obj) = raise(Errno::EPIPE)

    error = assert_raises(Mutineer::DaemonBootError) { client.send(:spawn_daemon) }
    assert_match(/could not be started/, error.message)
  end

  # queue.clear is the only parallel-specific logic here, and deleting it left the
  # suite green: join re-raises either way. Pin the sibling stop with more jobs than
  # workers, so a healthy worker cannot quietly finish the whole queue.
  def test_a_dead_daemon_stops_the_other_workers
    with_jobs do |jobs, config, source_map| # rubocop:disable Lint/UnusedBlockArgument
      subject, mutation, = jobs.first
      many = Array.new(12) { |i| [subject, mutation, "id-#{i}"] }
      map = { subject.file => SOURCE }

      # Sending a signal before raising let the healthy worker take more jobs
      # before the rescue ran. Wait for the worker, then check it ended cleanly:
      # join alone can re-raise an unhandled error on the healthy thread.
      gate = Queue.new

      dying = Object.new
      dying.instance_variable_set(:@gate, gate)
      def dying.start = self
      def dying.quit = nil
      def dying.worker = @worker
      def dying.request(**)
        @worker = Thread.current
        @gate << @worker
        raise(Mutineer::DaemonBootError, "daemon crashed 3 times; aborting the run")
      end

      healthy = Object.new
      healthy.instance_variable_set(:@seen, [])
      healthy.instance_variable_set(:@gate, gate)
      def healthy.start = self
      def healthy.quit = nil
      def healthy.seen = @seen
      def healthy.request(id:, **)
        @seen << id
        @gate.pop.join if @seen.size == 1
        "killed"
      end

      queue = [dying, healthy]
      assert_raises(Mutineer::DaemonBootError) do
        Mutineer::DaemonClient.stub(:new, ->(**) { queue.shift }) do
          Mutineer::DaemonBackend.send(:run_parallel, many, 2, config, [], nil, map)
        end
      end

      assert_equal false, dying.worker.status, "an unhandled error escaped the worker"
      assert_operator healthy.seen.size, :<=, 1,
                      "the healthy worker kept draining the queue after the daemon gave up " \
                      "(#{healthy.seen.size} of #{many.size} jobs)"
    end
  end

  # Not only a dead daemon: any error that escapes a worker, a plain defect or
  # one outside StandardError, stops the other workers. Every daemon has quit
  # before the error leaves, so the end-of-run sweep sees each child gone.
  def test_any_worker_error_stops_the_other_workers_and_quits_every_daemon
    with_jobs do |jobs, config, source_map| # rubocop:disable Lint/UnusedBlockArgument
      subject, mutation, = jobs.first
      many = Array.new(12) { |i| [subject, mutation, "id-#{i}"] }
      map = { subject.file => SOURCE }

      [RuntimeError, SystemStackError].each do |error|
        gate = Queue.new
        quits = Queue.new

        dying = Object.new
        dying.instance_variable_set(:@gate, gate)
        dying.instance_variable_set(:@error, error)
        dying.instance_variable_set(:@quits, quits)
        def dying.start = self
        def dying.quit = @quits << :dying
        def dying.worker = @worker
        def dying.request(**)
          @worker = Thread.current
          @gate << @worker
          raise @error, "a defect"
        end

        healthy = Object.new
        healthy.instance_variable_set(:@seen, [])
        healthy.instance_variable_set(:@gate, gate)
        healthy.instance_variable_set(:@quits, quits)
        def healthy.start = self
        def healthy.quit = @quits << :healthy
        def healthy.seen = @seen
        def healthy.request(id:, **)
          @seen << id
          @gate.pop.join if @seen.size == 1
          "killed"
        end

        # The dying worker comes second, so the main thread joins the healthy one
        # first. Only the dying worker's own queue.clear can stop it there.
        queue = [healthy, dying]
        assert_raises(error) do
          Mutineer::DaemonClient.stub(:new, ->(**) { queue.shift }) do
            Mutineer::DaemonBackend.send(:run_parallel, many, 2, config, [], nil, map)
          end
        end

        assert_equal false, dying.worker.status, "an unhandled error escaped the worker"
        assert_operator healthy.seen.size, :<=, 1, "#{error}: the healthy worker kept draining the queue"
        assert_equal %i[dying healthy], Array.new(quits.size) { quits.pop }.uniq.sort,
                     "#{error}: every daemon must quit before the error leaves run_parallel"
      end
    end
  end

  # A Ctrl-C while the second daemon boots must still quit the first one.
  def test_an_interrupt_during_parallel_startup_quits_every_started_daemon
    with_jobs do |jobs, config, source_map|
      quits = []
      first = Object.new
      first.instance_variable_set(:@quits, quits)
      def first.start = self
      def first.quit = @quits << :first
      second = Object.new
      second.instance_variable_set(:@quits, quits)
      def second.start = raise(Interrupt)
      def second.quit = @quits << :second

      queue = [first, second]
      assert_raises(Interrupt) do
        Mutineer::DaemonClient.stub(:new, ->(**) { queue.shift }) do
          Mutineer::DaemonBackend.send(:run_parallel, jobs, 2, config, [], nil, source_map)
        end
      end

      assert_equal %i[first second], quits.uniq.sort, "each daemon that began to boot must quit"
    end
  end

  # Ctrl-C lands in the main thread while every worker waits on its daemon.
  # Each worker still quits its daemon before the Interrupt leaves.
  def test_a_ctrl_c_while_workers_run_quits_every_daemon
    with_jobs do |jobs, config, source_map|
      quits = Queue.new
      clients = Array.new(2) { |n| waiting_client(n, quits) }

      interrupt_main_after([0.2]) do
        assert_raises(Interrupt) do
          Mutineer::DaemonClient.stub(:new, ->(**) { clients.shift }) do
            Mutineer::DaemonBackend.send(:run_parallel, jobs, 2, config, [], nil, source_map)
          end
        end
      end

      assert_equal [0, 1], Array.new(quits.size) { quits.pop }.uniq.sort
    end
  end

  # An exception raised into the main thread from outside (a caller's
  # Timeout) ends the run at once. It is not mistaken for a worker's error,
  # which would let the workers score every remaining mutant first.
  def test_a_callers_timeout_ends_a_parallel_run_at_once
    with_jobs do |jobs, config, source_map|
      subject, mutation, = jobs.first
      many = Array.new(40) { |i| [subject, mutation, "id-#{i}"] }
      scored = Queue.new
      clients = Array.new(2) do
        client = Object.new
        client.define_singleton_method(:start) { self }
        client.define_singleton_method(:quit) { nil }
        client.define_singleton_method(:request) do |**|
          scored << 1
          sleep 0.1
          "killed"
        end
        client
      end

      assert_raises(Timeout::Error) do
        Mutineer::DaemonClient.stub(:new, ->(**) { clients.shift }) do
          Timeout.timeout(0.3) { Mutineer::DaemonBackend.send(:run_parallel, many, 2, config, [], nil, source_map) }
        end
      end
      assert_operator scored.size, :<, 20, "the run kept scoring after the caller's timeout"
    end
  end

  # A refused thread (EAGAIN under a high --jobs) can leave a started worker
  # killed before its block ran, so its own ensure never quits its daemon.
  # Every daemon must still quit.
  def test_a_refused_worker_thread_still_quits_every_daemon
    Dir.mktmpdir("mutineer-threads") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root, framework: "minitest")
      quits = []
      pending = Array.new(3) do |n|
        client = Object.new
        client.define_singleton_method(:start) { self }
        client.define_singleton_method(:quit) { quits << n }
        client
      end
      real_new = Thread.method(:new)
      calls = 0
      refuse_second = lambda do |*args, &block|
        calls += 1
        raise ThreadError, "can't create Thread: Resource temporarily unavailable" if calls == 2

        real_new.call(*args, &block)
      end

      assert_raises(ThreadError) do
        Mutineer::DaemonClient.stub(:new, ->(**) { pending.shift }) do
          Thread.stub(:new, refuse_second) do
            Mutineer::DaemonBackend.send(:run_parallel, [], 3, config, [], nil, {})
          end
        end
      end
      assert_equal [0, 1, 2], quits.uniq.sort
    end
  end

  # A second Ctrl-C during that cleanup exits at once. It does not wait for a
  # daemon that is slow to quit.
  def test_a_second_ctrl_c_does_not_wait_for_slow_daemon_quits
    with_jobs do |jobs, config, source_map|
      clients = Array.new(2) { |n| waiting_client(n, Queue.new, quit_delay: 3) }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      interrupt_main_after([0.2, 0.3]) do
        assert_raises(Interrupt) do
          Mutineer::DaemonClient.stub(:new, ->(**) { clients.shift }) do
            Mutineer::DaemonBackend.send(:run_parallel, jobs, 2, config, [], nil, source_map)
          end
        end
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_operator elapsed, :<, 2, "a second Ctrl-C must exit without waiting for each quit"
    end
  end

  # A daemon file whose owner stays alive (here: this test process, as for a
  # concurrent run) stays in place. The sweep waits SWEEP_GRACE, then gives up.
  def test_the_end_of_run_sweep_gives_up_on_a_live_owner_after_its_grace
    Dir.mktmpdir("mutineer-sweep") do |root|
      FileUtils.mkdir_p(File.join(root, "app"))
      source = File.join(root, "app/order.rb")
      File.binwrite(source, SOURCE)
      live = File.join(root, "app/.mutineer_daemon20260101-#{Process.pid}-abcdef.rb")
      File.binwrite(live, "class Order; end\n")
      config = Mutineer::Config.new(sources: [source], tests: [], project_root: root,
                                    framework: "minitest", only: ["NoSuchMethod"])

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Mutineer::DaemonClient.stub(:new, ->(**) { flunk "booted a daemon for zero jobs" }) do
        Mutineer::DaemonBackend.execute(config, [])
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_path_exists live, "a file a live process owns must stay"
      assert_operator elapsed, :>=, Mutineer::DaemonBackend::SWEEP_GRACE
      assert_operator elapsed, :<, Mutineer::DaemonBackend::SWEEP_GRACE + 2, "the sweep must give up"
    end
  end

  # #416: a serial Rails run keeps the prepare daemon until its last mutant
  # has run, so a lock still covers the databases while the worker respawns.
  def test_a_serial_rails_run_keeps_the_prepare_daemon_until_the_last_mutant
    with_jobs do |jobs, config, source_map|
      config.rails = true
      order = []
      prepare = Object.new
      prepare.define_singleton_method(:quit) { order << :prepare_quit }
      worker = Object.new
      worker.define_singleton_method(:start) { order << :worker_start; self }
      worker.define_singleton_method(:quit) { order << :worker_quit }
      worker.define_singleton_method(:request) { |**| order << :request; "killed" }

      Mutineer::DaemonClient.stub(:new, ->(**) { worker }) do
        Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, source_map, prepare)
      end
      assert_equal %i[worker_start request request prepare_quit worker_quit], order
    end
  end

  # A run without --rails takes no database lock, so it does not keep an idle
  # booted app: the prepare daemon quits once the worker has booted.
  def test_a_serial_run_without_rails_quits_the_prepare_daemon_after_the_worker_boots
    with_jobs do |jobs, config, source_map|
      order = []
      prepare = Object.new
      prepare.define_singleton_method(:quit) { order << :prepare_quit }
      worker = Object.new
      worker.define_singleton_method(:start) { order << :worker_start; self }
      worker.define_singleton_method(:quit) { order << :worker_quit }
      worker.define_singleton_method(:request) { |**| order << :request; "killed" }

      Mutineer::DaemonClient.stub(:new, ->(**) { worker }) do
        Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, source_map, prepare)
      end
      assert_equal %i[worker_start prepare_quit request request worker_quit], order
    end
  end

  # #416: a mutant request that raises ends the run, and both daemons still quit.
  def test_a_serial_request_that_raises_still_quits_both_daemons
    with_jobs do |jobs, config, source_map|
      config.rails = true
      order = []
      prepare = Object.new
      prepare.define_singleton_method(:quit) { order << :prepare_quit }
      worker = Object.new
      worker.define_singleton_method(:start) { self }
      worker.define_singleton_method(:quit) { order << :worker_quit }
      worker.define_singleton_method(:request) { |**| raise Mutineer::DaemonBootError, "daemon crashed 4 times" }

      assert_raises(Mutineer::DaemonBootError) do
        Mutineer::DaemonClient.stub(:new, ->(**) { worker }) do
          Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, source_map, prepare)
        end
      end
      assert_equal %i[prepare_quit worker_quit], order
    end
  end

  # A prepare daemon whose quit raises must not leave the worker daemon up:
  # the worker's quit sits in an inner ensure.
  def test_a_failing_prepare_quit_still_quits_the_worker
    with_jobs do |jobs, config, source_map|
      config.rails = true
      order = []
      prepare = Object.new
      prepare.define_singleton_method(:quit) { order << :prepare_quit; raise IOError, "closed stream" }
      worker = Object.new
      worker.define_singleton_method(:start) { self }
      worker.define_singleton_method(:quit) { order << :worker_quit }
      worker.define_singleton_method(:request) { |**| "killed" }

      error = assert_raises(IOError) do
        Mutineer::DaemonClient.stub(:new, ->(**) { worker }) do
          Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, source_map, prepare)
        end
      end
      assert_equal "closed stream", error.message
      assert_equal %i[prepare_quit worker_quit], order
    end
  end

  # The prepare daemon holds the database lock. In a parallel run it must stay
  # up until each worker daemon has booted, then quit. Quitting first lets
  # another run drop the worker databases.
  def test_a_parallel_run_keeps_the_prepare_daemon_until_workers_boot
    with_jobs do |jobs, config, source_map|
      order = []
      prepare = Object.new
      prepare.define_singleton_method(:quit) { order << :prepare_quit }
      workers = Array.new(2) do
        client = Object.new
        client.define_singleton_method(:start) { order << :worker_start; self }
        client.define_singleton_method(:quit) { order << :worker_quit }
        client.define_singleton_method(:request) { |**| "killed" }
        client
      end
      queue = workers.dup
      Mutineer::DaemonClient.stub(:new, ->(**) { queue.shift }) do
        Mutineer::DaemonBackend.send(:run_parallel, jobs, 2, config, [], nil, source_map, prepare)
      end
      assert_equal %i[worker_start worker_start], order[0, 2]
      assert order.index(:prepare_quit) > order.rindex(:worker_start)
      assert order.index(:prepare_quit) < order.index(:worker_quit)
    end
  end

  # #416, gap 3: with no prepare daemon, a Rails run's one worker boots as
  # "solo", so it takes the exclusive lock and copies its own database. A
  # --boot run without --rails, or a run with a prepare daemon, keeps "worker".
  def test_a_serial_run_without_a_prepare_daemon_boots_a_solo_worker_on_rails
    with_jobs do |jobs, config, source_map|
      roles = []
      worker = Object.new
      worker.define_singleton_method(:start) { self }
      worker.define_singleton_method(:quit) { nil }
      worker.define_singleton_method(:request) { |**| "killed" }
      prepare = Object.new
      prepare.define_singleton_method(:quit) { nil }
      new_client = lambda do |boot:, **|
        roles << boot[:db_role]
        worker
      end

      Mutineer::DaemonClient.stub(:new, new_client) do
        [[true, nil], [false, nil], [true, prepare]].each do |rails, prepare_client|
          config.rails = rails
          Mutineer::DaemonBackend.send(:run_serial, jobs, config, [], nil, source_map, prepare_client)
        end
      end
      assert_equal %w[solo worker worker], roles
    end
  end

  # #416, gap 3: a "solo" daemon provisions exactly one slot at boot. An
  # unknown role provisions the default two, so this fails without the branch.
  def test_a_solo_daemon_provisions_one_slot_at_boot
    require "mutineer/daemon_server"
    require "mutineer/rails_worker_db"
    slots = []
    Mutineer::RailsWorkerDb.stub(:available?, true) do
      Mutineer::RailsWorkerDb.stub(:ruby_schema_path, nil) do
        Mutineer::RailsWorkerDb.stub(:provision, ->(count) { slots << count }) do
          Mutineer::RailsWorkerDb.stub(:prepare_worker!, -> { flunk "a solo daemon must not take only the shared lock" }) do
            Mutineer::DaemonServer.send(:setup_worker_db, { "db_role" => "solo" })
          end
        end
      end
    end
    assert_equal [1], slots
  ensure
    %i[@worker_db @schema_path @shared_databases @slot_ready].each do |ivar|
      Mutineer::DaemonServer.instance_variable_set(ivar, nil)
    end
  end

  # #416 review: a solo daemon copies its database inside setup_worker_db. A
  # LoadError from that copy (a MySQL schema.rb that requires a missing file)
  # must raise out of setup_worker_db, so boot! replies ready false. Rescued
  # as "routing unavailable", it would let the daemon run mutants against the
  # app's own test database.
  def test_a_load_error_while_a_solo_daemon_copies_raises_out_of_setup
    require "mutineer/daemon_server"
    require "mutineer/rails_worker_db"
    errio = StringIO.new
    Mutineer::DaemonServer.instance_variable_set(:@errio, errio)
    failing_copy = ->(_count) { raise LoadError, "cannot load such file -- missing_schema_helper" }
    Mutineer::RailsWorkerDb.stub(:available?, true) do
      Mutineer::RailsWorkerDb.stub(:ruby_schema_path, nil) do
        Mutineer::RailsWorkerDb.stub(:provision, failing_copy) do
          error = assert_raises(LoadError) do
            Mutineer::DaemonServer.send(:setup_worker_db, { "db_role" => "solo" })
          end
          assert_includes error.message, "missing_schema_helper"
        end
      end
    end
    refute_includes errio.string, "worker-DB routing unavailable"
  ensure
    %i[@worker_db @schema_path @shared_databases @slot_ready @errio].each do |ivar|
      Mutineer::DaemonServer.instance_variable_set(ivar, nil)
    end
  end

  # #416 review (cubic): a LoadError while the daemon finds the schema file
  # (ruby_schema_path reaches ActiveRecord::Tasks) must fail the boot, not turn
  # routing off. Drives the real DaemonServer.run in a child process: the boot
  # reply is ready false, the daemon exits 1, and the mutant request after it
  # gets no verdict, so no mutant runs against the app's own test database.
  def test_a_load_error_while_finding_the_schema_fails_the_boot_before_any_mutant
    lib = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      require "mutineer/daemon_server"
      require "mutineer/rails_worker_db"
      db = Mutineer::RailsWorkerDb
      db.define_singleton_method(:available?) { true }
      db.define_singleton_method(:ruby_schema_path) { raise LoadError, "cannot load such file -- active_record/tasks/missing" }
      db.define_singleton_method(:provision) { |_slots| nil }
      db.define_singleton_method(:prepare_worker!) { nil }
      Mutineer::DaemonServer.run
    RUBY
    Dir.mktmpdir("mutineer-boot") do |root|
      boot = { cmd: "boot", project_root: root, rails: true, db_role: "worker", framework: "minitest" }
      mutant = { id: 1, worker: 0, timeout: 5, tests: [], payload: { code: "", source_file: File.join(root, "a.rb") } }
      input = "#{JSON.generate(boot)}\n#{JSON.generate(mutant)}\n"
      out, err, status = Open3.capture3({ "LANG" => "C.UTF-8" }, RbConfig.ruby, "-I#{lib}", "-e", script,
                                        stdin_data: input, unsetenv_others: true)
      replies = out.lines.map { |line| JSON.parse(line) }
      assert_equal 1, status.exitstatus, "#{out}\n#{err}"
      assert_equal [false], replies.map { |r| r["ready"] }, "the boot must fail and no verdict may follow\n#{out}"
      assert_includes replies.first["error"], "LoadError: cannot load such file -- active_record/tasks/missing"
      refute_includes err, "worker-DB routing unavailable"
    end
  end

  # #777: from Ruby 4.1 the app's bundle can have no prism. The daemon still
  # builds the map and runs a mutant. Without prism it cannot compare a changed
  # source with the saved map, so it captures every test and says why.
  def test_the_daemon_runs_in_a_bundle_without_prism
    Dir.mktmpdir("mutineer-no-prism") do |dir|
      root = File.realpath(dir) # /var is a symlink on macOS
      { "price" => "n * 2", "shelf" => "n + 1" }.each do |name, body|
        File.write(File.join(root, "#{name}.rb"), "class No#{name.capitalize}\n  def of(n)\n    #{body}\n  end\nend\n")
        File.write(File.join(root, "#{name}_test.rb"), <<~RUBY)
          require "minitest/autorun"
          class No#{name.capitalize}Test < Minitest::Test
            def test_of = assert_equal(4, No#{name.capitalize}.new.of(#{name == "price" ? 2 : 3}))
          end
        RUBY
      end
      File.write(File.join(root, "boot.rb"), "require_relative 'price'\nrequire_relative 'shelf'\n")

      map, verdict, err = run_real_daemon(root, prism: false)
      assert_nil map["error"], err
      assert_equal({ "price.rb:3" => ["price_test.rb"], "shelf.rb:3" => ["shelf_test.rb"] },
                   map["map"].slice("price.rb:3", "shelf.rb:3"))
      assert_equal "killed", verdict["verdict"], err

      File.write(File.join(root, "price.rb"), File.read(File.join(root, "price.rb")).sub("n * 2", "n + n"))
      map, _verdict, err = run_real_daemon(root, prism: false)
      assert_nil map["error"], err
      assert_includes err, "[mutineer] coverage cache: #{Mutineer::CoverageMap::Cache::NO_PRISM}; capturing every test."
      assert_equal ["price_test.rb"], map["map"]["price.rb:3"]

      # The saved map has no shape to compare once the bundle gets prism.
      File.write(File.join(root, "price.rb"), File.read(File.join(root, "price.rb")).sub("n + n", "n * 2"))
      map, _verdict, err = run_real_daemon(root, prism: true)
      assert_equal ["price_test.rb"], map["map"]["price.rb:3"], err
      assert_includes err, "[mutineer] coverage cache: the saved map has no record of the shape of price.rb; capturing every test."
    end
  end

  # Runs the real daemon: one coverage request, then one mutant of price.rb.
  # Without prism, `require "prism"` fails and the app has a Prism.parse of its
  # own, which must not run.
  #
  # @param root [String] the app folder.
  # @param prism [Boolean] whether the prism gem loads.
  # @return [Array(Hash, Hash, String)] the coverage reply, the verdict and stderr.
  def run_real_daemon(root, prism:)
    without_prism = <<~RUBY
      module NoPrism
        def require(name) = name == "prism" ? raise(LoadError, "cannot load such file -- prism") : super
      end
      Object.prepend(NoPrism)
      module Prism
        def self.parse(*) = abort("the parser of the app was called")
      end
      at_exit { abort "prism was loaded" if defined?(Prism::ParseResult) }
    RUBY
    script = <<~RUBY
      #{without_prism unless prism}
      require "mutineer/daemon_server"
      Mutineer::DaemonServer.run
    RUBY
    boot = { cmd: "boot", project_root: root, boot: "boot.rb", framework: "minitest", coverage: true,
             sources: %w[price.rb shelf.rb], tests: %w[price_test.rb shelf_test.rb] }
    mutant = { id: 1, worker: 0, timeout: 30, tests: ["price_test.rb"],
               payload: { code: "class NoPrice\n  def of(n)\n    n * 3\n  end\nend\n",
                          source_file: File.join(root, "price.rb") } }
    input = [boot, { cmd: "coverage" }, mutant, { cmd: "quit" }].map { |line| JSON.generate(line) }.join("\n")
    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{File.expand_path('../lib', __dir__)}", "-e", script,
                                      stdin_data: input)
    assert_predicate status, :success?, "#{out}\n#{err}"
    ready, map, verdict = out.lines.map { |line| JSON.parse(line) }
    assert_equal true, ready["ready"], err
    [map, verdict, err]
  end

  def test_prepare_run_keeps_the_client_until_the_caller_quits_it
    Dir.mktmpdir("mutineer-prepare") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root, framework: "minitest")
      quits = 0
      client = Object.new
      client.define_singleton_method(:start) { self }
      client.define_singleton_method(:databases) { nil }
      client.define_singleton_method(:active_record) { false }
      client.define_singleton_method(:provision) { |_count| nil }
      client.define_singleton_method(:coverage) do
        { "map" => { "app/order.rb:1" => ["test/order_test.rb"] }, "failed_test_files" => [] }
      end
      client.define_singleton_method(:quit) { quits += 1 }

      returned = nil
      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        _map, count, returned = Mutineer::DaemonBackend.send(:prepare_run, config, [], 2)
        assert_equal 2, count
        assert_equal 0, quits
        assert_same client, returned
      end
      returned.quit
      assert_equal 1, quits
    end
  end

  def test_prepare_run_quits_the_client_when_provision_is_interrupted
    Dir.mktmpdir("mutineer-prepare") do |root|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: root, framework: "minitest")
      stop = Class.new(Exception) # rubocop:disable Lint/InheritException
      quits = 0
      client = Object.new
      client.define_singleton_method(:start) { self }
      client.define_singleton_method(:databases) { nil }
      client.define_singleton_method(:active_record) { false }
      client.define_singleton_method(:provision) { |_count| raise stop }
      client.define_singleton_method(:quit) { quits += 1 }

      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        assert_raises(stop) { Mutineer::DaemonBackend.send(:prepare_run, config, [], 2) }
      end
      assert_equal 1, quits
    end
  end

  def test_a_failed_worker_boot_still_quits_the_prepare_daemon
    order = []
    prepare = Object.new
    prepare.define_singleton_method(:quit) { order << :prepare_quit }
    worker = Object.new
    worker.define_singleton_method(:start) { order << :worker_start; raise "boot failed" }
    worker.define_singleton_method(:quit) { order << :worker_quit }

    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest")
    assert_raises(RuntimeError) do
      Mutineer::DaemonClient.stub(:new, ->(**) { worker }) do
        Mutineer::DaemonBackend.send(:run_serial, [], config, [], nil, {}, prepare)
      end
    end
    # The worker is quit too: a daemon whose boot was interrupted must not stay up.
    assert_equal %i[worker_start prepare_quit worker_quit], order
  end

  # #392: a mutant that Ruby cannot load is skipped tool-side and never sent to
  # the daemon, where it would fail to load.
  def test_a_mutant_ruby_cannot_load_is_skipped_without_a_daemon_request
    with_jobs do |jobs, config, source_map|
      subject, mutation, = jobs[0]
      client = Object.new
      def client.request(**) = raise("the daemon must not receive an invalid mutant")
      job = [subject, mutation.with(replacement: "("), "id-0"]
      result = Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, nil, [], source_map)
      assert_predicate result, :skipped?
      assert_equal "id-0", result.id
    end
  end

  public

  # @return [String] the stderr of DaemonBackend.warn_unrouted_workers, a private helper.
  def unrouted_warning(rails:, active_record:, workers:, databases: nil)
    config = Struct.new(:rails).new(rails)
    client = UnroutedClient.new(databases, active_record)
    _out, err = capture_io { Mutineer::DaemonBackend.send(:warn_unrouted_workers, config, client, workers) }
    err
  end

  # @return [Integer] DaemonBackend.worker_count_for, a private helper.
  def worker_count_for(databases, shared, workers)
    Mutineer::DaemonBackend.send(:worker_count_for, databases, shared, workers)
  end

  # A stub daemon client whose request blocks until its worker thread is killed.
  def waiting_client(name, quits, quit_delay: 0)
    client = Object.new
    client.instance_variable_set(:@name, name)
    client.instance_variable_set(:@quits, quits)
    client.instance_variable_set(:@quit_delay, quit_delay)
    def client.start = self
    def client.request(**) = sleep
    def client.quit
      sleep @quit_delay
      @quits << @name
    end
    client
  end

  def test_a_full_reload_payload_is_the_mutated_file_with_no_hook_def
    with_jobs do |jobs, config, source_map|
      config.strategy = "full_reload"
      config.daemon = true
      subject = jobs.first[0]
      hooked = Mutineer::Subject.new(file: subject.file, namespace: subject.namespace, name: subject.name,
                                     singleton: subject.singleton, def_node: subject.def_node,
                                     hook_block: true, reload_hook_call: Object.new)
      sent = []
      client = payload_client(sent)
      Mutineer::DaemonBackend.send(:job_result, [hooked, jobs.first[1], "id"], 0, client, 0, config, nil, [],
                                   source_map)
      code = sent.first["code"]
      refute_includes code, "store_hook_def"
      refute_includes code, "ReloadGuards"
      refute sent.first.key?("hook_def")
    end
  end

  # A full reload has no placement record (#712), so an absent one says nothing.
  def test_a_full_reload_verdict_is_not_marked_placement_unknown
    with_jobs do |jobs, config, source_map|
      config.strategy = "full_reload"
      config.daemon = true
      %w[killed survived].each do |verdict|
        client = payload_client([])
        client.define_singleton_method(:request) { |**| verdict }
        result = Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, client, 0, config, nil, [], source_map)
        assert_equal verdict, result.status.to_s
        assert_nil result.placement_unknown, verdict
      end
    end
  end

  # #655: a constant that outlives the reload skips the `||=`, so the text must
  # raise as it does under reload. Without the check, the mutant survives.
  def test_a_full_reload_payload_checks_a_constant_a_stored_lambda_builds
    code = payload_code("lambda_or_builder.rb", "LambdaOrPoint#value", strategy: "full_reload",
                        operator: Mutineer::Mutators::Arithmetic)
    assert_includes code, '(::Mutineer::ReloadGuards.raise_built("LambdaOrPoint", "LAMBDA_OR_FACTORY") ' \
                          "if defined?(LambdaOrPoint) && " \
                          "(::Mutineer::ReloadGuards.autoload_pending?([*Module.nesting, ::Object], :LambdaOrPoint) " \
                          "|| LambdaOrPoint)); LAMBDA_OR_FACTORY = "
  end

  def test_full_reload_sends_a_def_that_reload_cannot_place
    with_jobs do |jobs, config, source_map|
      subject = jobs.first[0]
      blocked = Mutineer::Subject.new(file: subject.file, namespace: subject.namespace, name: subject.name,
                                      singleton: subject.singleton, def_node: subject.def_node,
                                      in_superclass_block: true)
      job = [blocked, jobs.first[1], "id"]
      config.strategy = "reload"
      refused = Object.new
      def refused.request(**) = raise("reload must not send an unplaceable def")
      result = Mutineer::DaemonBackend.send(:job_result, job, 0, refused, 0, config, nil, [], source_map)
      assert_predicate result, :unplaceable?

      config.strategy = "full_reload"
      config.daemon = true
      sent = []
      result = Mutineer::DaemonBackend.send(:job_result, job, 0, payload_client(sent), 0, config, nil, [], source_map)
      assert_predicate result, :killed?
      assert_equal 1, sent.size
    end
  end

  def test_full_reload_keeps_the_reach_probe
    with_jobs do |jobs, config, source_map|
      config.strategy = "full_reload"
      config.daemon = true
      map = Mutineer::CoverageMap.from_data(map: {}, failed_test_files: [], project_root: config.project_root)
      def map.tests_for(*) = []
      sent = []
      Mutineer::JobPlan.stub(:coverage_selection, [:maybe, ["test/order_test.rb"]]) do
        Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, payload_client(sent), 0, config, map, [], source_map)
      end
      assert sent.first["reach_path"]
      assert sent.first["reach_key"]
      assert_includes sent.first["code"], sent.first["reach_path"], "the snippet must hold the probe"
    end
  end

  def test_an_unmanaged_source_is_unplaceable_without_a_request
    with_jobs do |jobs, config, source_map|
      config.strategy = "full_reload"
      config.daemon = true
      real = File.realpath(jobs.first[0].file)
      client = Object.new
      def client.request(**) = raise("an unmanaged source must not run")
      client.define_singleton_method(:unmanaged_sources) { [real] }
      result = Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, client, 0, config, nil, [], source_map)
      assert_predicate result, :unplaceable?
    end
  end

  def test_unmanaged_sources_warn_once_with_a_count
    with_jobs do |_jobs, config, _source_map|
      config.strategy = "full_reload"
      config.daemon = true
      reply = { "map" => { "a.rb:1" => ["t.rb"] }, "failed_test_files" => [] }
      one = Object.new
      one.define_singleton_method(:coverage) { reply }
      one.define_singleton_method(:unmanaged_sources) { ["/app/lib/fixture_rounding.rb"] }
      _out, err = capture_io do
        Mutineer::DaemonBackend.send(:coverage_map_from_client, one, config)
      end
      assert_equal 1, err.scan("not managed by the Rails autoloader").size
      assert_includes err, "1 source is not managed"
      assert_includes err, "fixture_rounding.rb"
      assert_includes err, "each daemon boots with class reloading on"

      four = Object.new
      four.define_singleton_method(:coverage) { reply }
      four.define_singleton_method(:unmanaged_sources) { %w[/a.rb /b.rb /c.rb /d.rb] }
      _out, err = capture_io do
        Mutineer::DaemonBackend.send(:coverage_map_from_client, four, config)
      end
      assert_includes err, "4 sources are not managed"
      assert_includes err, "and 1 more"
      refute_includes err, "/d.rb"
    end
  end

  # #739: an empty map from a capture that worked fails a --capture-only run
  # (exit 3), except under full_reload, where it is a real map: the run saves
  # it and exits 0.
  def test_capture_only_with_an_empty_daemon_map_exits_three_except_under_full_reload
    { "reload" => 3, "full_reload" => 0 }.each do |strategy, code|
      client = Object.new
      client.define_singleton_method(:start) { self }
      %i[quit databases provision].each { |name| client.define_singleton_method(name) { |*| nil } }
      client.define_singleton_method(:unmanaged_sources) { [] }
      client.define_singleton_method(:coverage) do
        { "map" => {}, "failed_test_files" => [], "clean_check_seconds" => 1.0 }
      end
      status, err = run_cli_with_daemon(client, strategy: strategy, capture_only: true)
      assert_equal code, status, "#{strategy}: #{err}"
      saved = /^\[mutineer\] coverage map saved to /
      if code.zero?
        assert_match saved, err
      else
        assert_match(/daemon coverage map unavailable \(empty map\); --capture-only stops\./, err)
        assert_match(/^mutineer: --capture-only could not build the coverage map/, err)
        refute_match saved, err
      end
    end
  end

  # A --capture-only run on the default daemon that cannot boot, or that dies
  # during the build, names --no-daemon, as a full run does. An empty map does
  # not: the daemon worked. A written --daemon does not either.
  def test_capture_only_names_no_daemon_when_the_default_daemon_fails
    hint = "Pass --no-daemon (or daemon: false) to run in-process."
    cases = [[:start, true, true], [:coverage, true, true], [nil, true, false], [:start, false, false]]
    cases.each do |fails, by_default, named|
      client = Object.new
      client.define_singleton_method(:start) { fails == :start ? raise(Mutineer::DaemonBootError, "boom") : self }
      %i[quit databases provision].each { |name| client.define_singleton_method(name) { |*| nil } }
      client.define_singleton_method(:coverage) do
        raise Mutineer::DaemonBootError, "boom" if fails == :coverage

        { "map" => {}, "failed_test_files" => [], "clean_check_seconds" => 1.0 }
      end
      config = Mutineer::Config.new(strategy: "reload", capture_only: true)
      config.define_singleton_method(:daemon_by_default?) { by_default }
      status, err = run_cli_with_daemon(client, config: config)
      assert_equal 3, status, err
      assert_match(/^mutineer: --capture-only could not build the coverage map/, err)
      assert_equal named, err.include?(hint), "#{fails.inspect} #{by_default}: #{err}"
    end
  end

  # A failed capture makes the map unchecked (#758), and a run with mutants
  # then checks the tests on a worker. The daemon worked, so a --capture-only
  # run on the default daemon names no --no-daemon.
  def test_capture_only_names_no_flag_when_a_capture_failed_on_a_working_daemon
    client = Object.new
    client.define_singleton_method(:start) { self }
    %i[quit databases provision].each { |name| client.define_singleton_method(name) { |*| nil } }
    client.define_singleton_method(:coverage) { { "map" => {}, "failed_test_files" => ["a_test.rb"] } }
    config = Mutineer::Config.new(strategy: "reload", capture_only: true)
    config.define_singleton_method(:daemon_by_default?) { true }
    status, err = run_cli_with_daemon(client, config: config)
    assert_equal 3, status, err
    assert_includes err, "capture failed for a_test.rb"
    assert_match(/^mutineer: --capture-only could not build the coverage map/, err)
    refute_includes err, "--no-daemon"
    capture_io do
      Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
        assert_raises(Mutineer::SmokeCheckError) { Mutineer::DaemonBackend.send(:capture_map, config) }
      end
    end
  end

  # A capture-only run builds no matrix, so --matrix with a written --daemon
  # is no conflict (exit 2): the run says that the flag has no effect.
  def test_capture_only_ignores_matrix_with_a_written_daemon
    err = nil
    Dir.mktmpdir do |dir|
      %w[a.rb a_test.rb].each { |f| File.write(File.join(dir, f), "") }
      config = Mutineer::Config.resolve({ sources: ["a.rb"], tests: ["a_test.rb"], project_root: dir, boot: "a.rb",
                                          daemon: true, matrix: true, capture_only: true }, {})
      executed = false
      _out, err = capture_io do
        Dir.chdir(dir) { Mutineer::CLI.stub(:execute, ->(_config) { executed = true }) { Mutineer::CLI.run(config) } }
      end
      assert executed, err
    end
    assert_includes err, "[mutineer] --matrix has no effect with --capture-only (no mutant runs); ignoring it."
  end

  # #733: a red or broken clean check before the daemon fallback is an
  # untrustworthy run (exit 3), not weak tests (exit 1).
  def test_a_failed_clean_check_before_the_fallback_exits_three
    { "killed" => /^mutineer: the unmutated suite is not green/,
      "timeout" => /^mutineer: .*timed out/,
      "error" => /^mutineer: the daemon could not run the unmutated --test files before its fallback \(gone\)/ }
      .each do |verdict, message|
        boots = 0
        sent = []
        client = Object.new
        client.define_singleton_method(:start) do
          boots += 1
          raise Mutineer::DaemonBootError, "boom" if boots == 1 # the coverage daemon: no map, no clean check

          self
        end
        client.define_singleton_method(:quit) { nil }
        client.define_singleton_method(:last_cause) { "gone" }
        client.define_singleton_method(:unmanaged_sources) { [] }
        client.define_singleton_method(:request) do |id:, **|
          sent << id
          verdict
        end
        %w[reload full_reload].each do |strategy|
          boots = 0
          sent.clear
          status, err = run_cli_with_daemon(client, strategy: strategy)
          assert_equal 3, status, "#{verdict}: #{err}"
          assert_match message, err
          assert_equal [Mutineer::DaemonBackend::CLEAN_CHECK_REQUEST_ID], sent, "no mutant runs after a failed check"
          note = strategy == "full_reload" && verdict == "killed" # a reload does not explain a timeout
          assert_equal note, err.include?("so each check reloads the app first"), "#{strategy} #{verdict}: #{err}"
        end
      end
  end

  def test_a_full_reload_run_keeps_an_empty_daemon_map_as_a_real_map
    with_jobs do |jobs, config, source_map|
      config.strategy = "full_reload"
      config.daemon = true
      reply = { "map" => {}, "failed_test_files" => [], "clean_check_seconds" => 1.0 }
      client = Object.new
      client.define_singleton_method(:coverage) { reply }
      client.define_singleton_method(:unmanaged_sources) { [] }
      map = nil
      _out, err = capture_io do
        map = Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config)
      end
      refute_nil map
      refute_predicate map, :fallback?
      assert_includes err, "no test ran a line of the sources after the reload"
      never = Object.new
      def never.request(**) = raise("no covering test must not run")
      def never.unmanaged_sources = []
      result = Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, never, 0, config, map, [], source_map)
      assert_predicate result, :no_coverage?
    end
  end

  # A test that ran old code through a stored block prints no stale-reach line,
  # so the warning must not send the reader to one (#668).
  def test_the_empty_full_reload_map_warning_names_a_line_above_only_when_one_is_printed
    with_jobs do |_jobs, config, _source_map|
      config.strategy = "full_reload"
      config.daemon = true
      source = config.sources.first
      warning = lambda do |reach|
        reply = { "map" => {}, "failed_test_files" => [], "stale_reach" => reach }
        client = Object.new
        client.define_singleton_method(:coverage) { reply }
        client.define_singleton_method(:unmanaged_sources) { [] }
        _out, err = capture_io { Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config) }
        err
      end

      [{}, nil].each do |none|
        err = warning.call(none)
        refute_includes err, "line above"
        refute_includes err, "through a class from before the reload"
        assert_includes err, "such as a stored block (#668). Set that reference in config.to_prepare, or run " \
                             "without --strategy full_reload to compare."
      end
      err = warning.call({ "test/a_test.rb" => [source] })
      assert_operator err.index("through a class from before the reload"), :<, err.index("Read the line above")
      assert_includes err, "Read the line above about classes from before the reload, or run without " \
                           "--strategy full_reload to compare."
      refute_includes err, "stored block"
    end
  end

  # Under full_reload an empty map with a failed capture stops the run before
  # the fallback, so the worker check of #758 never runs.
  def test_a_full_reload_run_with_an_empty_map_and_a_failed_capture_stops_before_the_fallback
    with_jobs do |_jobs, config, _source_map|
      config.strategy = "full_reload"
      config.daemon = true
      client = Object.new
      client.define_singleton_method(:coverage) { { "map" => {}, "failed_test_files" => ["test/a_test.rb"] } }
      client.define_singleton_method(:unmanaged_sources) { [] }
      unchecked = false
      _out, err = capture_io do
        assert_raises(Mutineer::SmokeCheckError) do
          Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config, {},
                                       on_unchecked: ->(*) { unchecked = true })
        end
      end
      refute unchecked
      refute_includes err, "running every mutant"
    end
  end

  def test_stale_reach_warns_once_with_counts
    with_jobs do |_jobs, config, _source_map|
      config.strategy = "full_reload"
      config.daemon = true
      reply = {
        "map" => { "a.rb:1" => ["t.rb"] }, "failed_test_files" => [],
        "stale_reach" => { "test/models/stale_note_test.rb" => ["app/models/stale_note.rb"],
                           "test/models/stale_mixed_test.rb" => ["app/models/stale_note.rb"] }
      }
      client = Object.new
      client.define_singleton_method(:coverage) { reply }
      client.define_singleton_method(:unmanaged_sources) { [] }
      _out, err = capture_io { Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config) }
      assert_equal 1, err.scan("class from before the reload").size
      assert_includes err, "2 test files ran code of 1 source"
      assert_includes err, "app/models/stale_note.rb"
    end
  end

  def test_boot_config_carries_the_strategy
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, strategy: "full_reload",
                                  framework: "minitest", rails: true)
    assert_equal "full_reload", Mutineer::DaemonBackend.boot_config(config, [])[:strategy]
  end

  # Runs the CLI on a small project with `client` as every daemon.
  # Returns the exit status and the stderr text.
  def run_cli_with_daemon(client, config: Mutineer::Config.new, **options)
    Dir.mktmpdir("mutineer-daemon-exit") do |root|
      File.write(File.join(root, "a.rb"), "class A; def x = 1 + 2; end\n")
      File.write(File.join(root, "a_test.rb"), "")
      { sources: [File.join(root, "a.rb")], tests: ["a_test.rb"], project_root: root, framework: "minitest",
        daemon: true, boot: "a.rb", jobs: 1, cache_dir: File.join(root, "cache"), **options }
        .each { |name, value| config[name] = value }
      status = nil
      _out, err = capture_io do
        Mutineer::DaemonClient.stub(:new, ->(**) { client }) do
          status = assert_raises(SystemExit) { Mutineer::CLI.run(config) }.status
        end
      end
      return [status, err]
    end
  end

  def payload_client(sent)
    client = Object.new
    client.define_singleton_method(:request) do |payload:, **|
      sent << payload
      "killed"
    end
    client.define_singleton_method(:last_cause) { nil }
    client.define_singleton_method(:unmanaged_sources) { [] }
    client
  end

  # Raises Interrupt in the calling thread after each delay, like Ctrl-C, while
  # the block runs. The interrupter stops when the block ends, so a stray
  # Interrupt cannot reach the test runner.
  def interrupt_main_after(delays)
    main = Thread.current
    interrupter = Thread.new do # rubocop:disable ThreadSafety/NewThread
      delays.each do |delay|
        sleep delay
        main.raise(Interrupt)
      end
    end
    yield
  ensure
    interrupter&.kill
  end

  # #397: a macro mutant runs every captured test, covering files first.
  def test_macro_selection_is_every_captured_test_file_in_order_tests_order
    with_macro_app do |root, subject, _config, _source|
      models = File.join(root, "test/models")
      names = %w[card_test.rb other_cover_test.rb a_extra_test.rb z_extra_test.rb]
      files = names.map { |name| File.join(models, name) }
      files.each { |path| File.write(path, "class T; end\n") }
      rel = files.to_h { |path| [path, Mutineer::ProjectPath.relative(path, root)] }
      source_rel = Mutineer::ProjectPath.relative(subject.file, root)
      map = Mutineer::CoverageMap.from_data(
        map: { "#{source_rel}:2" => [rel[files[0]], rel[files[1]]] },
        failed_test_files: [], project_root: root
      )
      mode, chosen = Mutineer::JobPlan.macro_selection(subject, files.reverse, map, project_root: root)
      assert_equal :run, mode
      # card_test is paired with card.rb, so it is first. The other files stay
      # in path order. A file that ran a line is not pulled ahead of them.
      assert_equal [files[0], files[2], files[1], files[3]], chosen
    end
  end

  def test_macro_selection_leaves_out_a_failed_capture_and_a_stale_reach_test
    with_macro_app do |root, subject, _config, _source|
      models = File.join(root, "test/models")
      keep, failed, stale, other = %w[keep_test.rb failed_test.rb stale_test.rb other_stale_test.rb].map do |name|
        path = File.join(models, name)
        File.write(path, "class T; end\n")
        path
      end
      rel = ->(path) { Mutineer::ProjectPath.relative(path, root) }
      source_rel = rel.call(subject.file)
      map = Mutineer::CoverageMap.from_data(
        map: { "#{source_rel}:2" => [rel.call(keep)] },
        failed_test_files: [rel.call(failed)], project_root: root,
        stale_reach: { rel.call(stale) => [source_rel], rel.call(other) => ["app/other.rb"] }
      )
      mode, chosen = Mutineer::JobPlan.macro_selection(subject, [keep, failed, stale, other], map, project_root: root)
      assert_equal :run, mode
      assert_equal [keep, other].map { |path| rel.call(path) }.sort, chosen.map { |path| rel.call(path) }.sort
      refute_includes chosen, failed
      refute_includes chosen, stale

      mode, result = Mutineer::JobPlan.macro_selection(subject, [failed], map, project_root: root)
      assert_equal [:verdict, :uncapturable], [mode, result.status]

      stale_only = Mutineer::CoverageMap.from_data(
        map: {}, failed_test_files: [], project_root: root,
        stale_reach: { rel.call(stale) => [source_rel] }
      )
      mode, result = Mutineer::JobPlan.macro_selection(subject, [stale], stale_only, project_root: root)
      assert_equal [:verdict, :no_coverage], [mode, result.status]

      assert_equal [:run, [keep, failed]], Mutineer::JobPlan.macro_selection(subject, [keep, failed], nil, project_root: root)
      fallback = Mutineer::CoverageMap.from_data(
        map: {}, failed_test_files: [rel.call(failed)], project_root: root, fallback: true
      )
      assert_equal [:run, [keep, failed]],
                   Mutineer::JobPlan.macro_selection(subject, [keep, failed], fallback, project_root: root)
    end
  end

  def test_a_macro_mutant_request_carries_every_test_and_no_probe
    with_macro_job do |job, config, source_map, tests|
      sent = []
      client = Object.new
      client.define_singleton_method(:request) do |payload:, tests:, **|
        sent << [payload, tests]
        "killed"
      end
      client.define_singleton_method(:last_cause) { nil }
      client.define_singleton_method(:unmanaged_sources) { [] }
      result = Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, nil, tests, source_map)
      assert_predicate result, :killed?
      payload, ran = sent.first
      assert_equal tests, ran
      assert_equal job[1].apply(source_map[job[0].file]), payload["code"]
      refute_includes payload["code"], "MUTINEER_REACH"
      refute payload.key?("reach_path")
      refute payload.key?("hook_def")
    end
  end

  def test_a_macro_survivor_is_survived_not_ran_at_load
    with_macro_job do |job, config, source_map, tests|
      source_rel = Mutineer::ProjectPath.relative(job[0].file, config.project_root)
      map = Mutineer::CoverageMap.from_data(
        map: {}, failed_test_files: [], project_root: config.project_root,
        load_lines: ["#{source_rel}:2"]
      )
      client = Object.new
      client.define_singleton_method(:request) { |**| "survived" }
      client.define_singleton_method(:last_cause) { nil }
      client.define_singleton_method(:unmanaged_sources) { [] }
      boom = ->(*) { flunk "a macro mutant does not use the def-body verdict" }
      result = Mutineer::JobPlan.stub(:load_verdict, boom) do
        Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, map, tests, source_map)
      end
      assert_predicate result, :survived?
    end
  end

  def test_a_macro_mutant_never_calls_the_def_selection
    with_macro_job do |job, config, source_map, tests|
      client = Object.new
      client.define_singleton_method(:request) { |**| "killed" }
      client.define_singleton_method(:last_cause) { nil }
      client.define_singleton_method(:unmanaged_sources) { [] }
      boom = ->(*) { flunk "a macro mutant does not use def selection" }
      result = Mutineer::JobPlan.stub(:coverage_selection, boom) do
        Mutineer::JobPlan.stub(:stored_block_candidate?, boom) do
          Mutineer::JobPlan.stub(:load_verdict, boom) do
            Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, nil, tests, source_map)
          end
        end
      end
      assert_predicate result, :killed?
    end
  end

  def test_macro_timeout_reads_the_timings_of_the_coverage_reply
    with_macro_job do |job, config, source_map, tests|
      rels = tests.map { |path| Mutineer::ProjectPath.relative(path, config.project_root) }
      reply = { "map" => { "app/models/card.rb:2" => rels }, "failed_test_files" => [],
                "timings" => { rels[0] => 15, rels[1] => 25 } }
      client = Object.new
      client.define_singleton_method(:coverage) { reply }
      client.define_singleton_method(:unmanaged_sources) { [] }
      map = nil
      capture_io do
        map = Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config)
      end
      assert_empty map.timings, "method-mutant order must not see these timings"
      assert_in_delta 40, map.capture_timings.values.sum
      seen = nil
      client.define_singleton_method(:request) do |timeout:, **|
        seen = timeout
        "killed"
      end
      client.define_singleton_method(:last_cause) { nil }
      Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, map, tests, source_map)
      assert_equal 120, seen
    end
  end

  def test_macro_timeout_table
    with_macro_job do |_job, config, _source_map, tests|
      rels = tests.map { |path| Mutineer::ProjectPath.relative(path, config.project_root) }
      rows = [
        [{ rels[0] => 4, rels[1] => 6 }, nil, 60],
        [{ rels[0] => 20, rels[1] => 20 }, nil, 120],
        [{ rels[0] => 40, rels[1] => 40 }, 30, 240],
        [{ rels[0] => 40, rels[1] => 40 }, 90, 240],
        [{ rels[0] => 10 }, 90, 90],
        [{ rels[0] => 10 }, 30, 60]
      ]
      rows.each do |timings, written, want|
        config.timeout = written
        assert_equal want, Mutineer::JobPlan.macro_timeout(config, tests, timings), [timings, written].inspect
      end
    end
  end

  def test_mutant_timeout_is_the_written_timeout_but_never_below_60
    { nil => 60, 10 => 60, 60 => 60, 61 => 61, 300 => 300 }.each do |written, want|
      config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, timeout: written)
      assert_equal want, Mutineer::DaemonBackend.mutant_timeout(config), written.inspect
    end
  end

  # #639: a method mutant, so the macro rule plays no part.
  def test_a_written_timeout_reaches_the_daemon_request
    Dir.mktmpdir do |dir|
      dir = File.realpath(dir)
      file = File.join(dir, "calc.rb")
      File.write(file, "class Calc\n  def add(a, b) = a + b\nend\n")
      config = Mutineer::Config.new(sources: [file], tests: [], project_root: dir, framework: "minitest",
                                    strategy: "reload", timeout: 90)
      jobs, _, source_map, = Mutineer::JobPlan.collect_jobs(config, [Mutineer::Mutators::Arithmetic])
      seen = nil
      client = Object.new
      client.define_singleton_method(:unmanaged_sources) { [] }
      client.define_singleton_method(:last_cause) { nil }
      client.define_singleton_method(:request) do |timeout:, **|
        seen = timeout
        "killed"
      end
      Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, client, 0, config, nil, [], source_map)
      assert_equal 90, seen
    end
  end

  def test_an_unmanaged_source_makes_a_macro_mutant_unplaceable_without_a_request
    with_macro_job do |job, config, source_map, tests|
      config.strategy = "full_reload"
      client = Object.new
      client.define_singleton_method(:request) { |**| flunk "an unmanaged macro must not run" }
      client.define_singleton_method(:unmanaged_sources) { [File.realpath(job[0].file)] }
      result = Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, nil, tests, source_map)
      assert_predicate result, :unplaceable?
    end
  end

  def test_a_not_reloaded_macro_is_unplaceable_without_a_request
    with_macro_job do |job, config, source_map, tests|
      config.strategy = "full_reload"
      job[0].not_reloaded = true
      client = Object.new
      client.define_singleton_method(:request) { |**| flunk "a guarded macro must not run" }
      client.define_singleton_method(:unmanaged_sources) { [] }
      result = Mutineer::DaemonBackend.send(:job_result, job, 0, client, 0, config, nil, tests, source_map)
      assert_predicate result, :unplaceable?
    end
  end

  def test_boot_config_asks_for_every_test_only_when_the_caller_says_the_run_has_a_macro_job
    config = Mutineer::Config.new(sources: [], tests: [], project_root: Dir.pwd, framework: "minitest")
    refute Mutineer::DaemonBackend.boot_config(config, [])[:check_every_test]
    config.operators = %w[arithmetic macro_removal]
    refute Mutineer::DaemonBackend.boot_config(config, [])[:check_every_test]
    assert Mutineer::DaemonBackend.boot_config(config, [], macros: true)[:check_every_test]
  end

  # `--only` on a method leaves the macro operators in the config and no macro
  # job. The clean check must not cover every test file for that run (#397).
  def test_a_method_only_does_not_check_every_test_when_macro_operators_are_configured
    with_macro_app do |root, _subject, config, _source|
      path = File.join(root, "app/models/card.rb")
      File.write(path, "class Card\n  validates :name, presence: true\n  def total(a, b)\n    a + b\n  end\nend\n")
      config.operators = %w[arithmetic macro_removal]
      ops = Mutineer::MutatorRegistry.resolve(config.operators)
      assert_equal true, coverage_boot_flag(config, ops)

      config.only = "Card#total"
      assert_equal false, coverage_boot_flag(config, ops)
    end
  end

  def test_the_empty_map_line_of_a_macro_run_does_not_say_every_mutant
    with_macro_job do |_job, config, _source_map, _tests|
      config.strategy = "full_reload"
      reply = { "map" => {}, "failed_test_files" => [] }
      client = Object.new
      client.define_singleton_method(:coverage) { reply }
      client.define_singleton_method(:unmanaged_sources) { [] }
      _out, err = capture_io do
        Mutineer::DaemonBackend.send(:coverage_map_from_client, client, config, {}, macros: true)
      end
      assert_includes err, "every method mutant that did not run at load scores no_coverage"
      assert_includes err, "Macro mutants still run the test files of the run, except a failed capture " \
                           "and a test that reached the source before the reload."
      refute_includes err, "every mutant that did not run at load"
    end
  end

  def test_the_macro_cost_line_prints_once_with_both_counts
    jobs = Array.new(37) { macro_job("macro_removal") } + [macro_job("macro_option_removal")]
    files = Array.new(108) { |i| "test/models/m#{i}_test.rb" }
    line = Mutineer::JobPlan.macro_notice(jobs, files, project_root: Dir.pwd, cost: true)
    kept = "except a failed capture and a test that reached the source before the reload"
    assert_includes line, "38 macro mutants (macro_removal, macro_option_removal): each runs the 108 test files of the run, #{kept}"
    one = Mutineer::JobPlan.macro_notice([macro_job("macro_removal")], files, project_root: Dir.pwd, cost: true)
    assert_includes one, "1 macro mutant (macro_removal): it runs the 108 test files of the run, #{kept}"
    single = Mutineer::JobPlan.macro_notice(jobs, ["test/models/m0_test.rb"], project_root: Dir.pwd, cost: true)
    assert_includes single, "each runs the one test file of the run, unless its capture failed"
    refute_includes single, "1 here"
    dry = Mutineer::JobPlan.macro_notice(jobs, [], project_root: Dir.pwd, cost: true)
    assert_includes dry, "each runs the test files of the run, #{kept}"
    refute_includes dry, "0"

    with_macro_app do |root, _subject, config, _source|
      config.daemon = true
      config.strategy = "full_reload"
      config.tests = [File.join(root, "test/models/card_test.rb")]
      File.write(config.tests.first, "class CardTest; end\n")
      _out, err = capture_io do
        Mutineer::DaemonBackend.stub(:prepare_run, [nil, 1, nil, nil]) do
          Mutineer::DaemonBackend.stub(:run_serial, []) do
            Mutineer::DaemonBackend.execute(config, Mutineer::MutatorRegistry.resolve(config.operators))
          end
        end
      end
      assert_equal 1, err.lines.grep(/\A\[mutineer\] \d+ macro mutant/).size, err
      assert_includes err, "the one test file of the run"
    end
  end

  def test_a_run_without_macro_operators_sends_the_same_payload_and_boot_config_as_before
    with_jobs do |jobs, config, source_map|
      boot = Mutineer::DaemonBackend.boot_config(config, [])
      assert_equal false, boot[:check_every_test]
      refute boot.key?(:timings)
      sent = []
      seen = nil
      client = payload_client(sent)
      client.define_singleton_method(:request) do |payload:, timeout:, **|
        sent << payload
        seen = timeout
        "killed"
      end
      result = Mutineer::DaemonBackend.send(:job_result, jobs.first, 0, client, 0, config, nil, [], source_map)
      assert_predicate result, :killed?
      assert_equal [nil, nil], [sent.first["reach_path"], sent.first["hook_def"]]
      assert_equal Mutineer::DaemonBackend::DEFAULT_TIMEOUT, seen
    end
  end

  def coverage_boot_flag(config, ops)
    boots = []
    stop = Class.new(StandardError)
    capture_io do
      Mutineer::DaemonClient.stub(:new, lambda { |boot:, **|
        boots << boot
        raise stop
      }) do
        assert_raises(stop) { Mutineer::DaemonBackend.execute(config, ops) }
      end
    end
    boots.fetch(0)[:check_every_test]
  end

  def with_macro_app
    Dir.mktmpdir("mutineer-macro-daemon") do |root|
      FileUtils.mkdir_p(File.join(root, "app/models"))
      FileUtils.mkdir_p(File.join(root, "test/models"))
      path = File.join(root, "app/models/card.rb")
      source = "class Card\n  validates :name, presence: true\n  has_many :parts, dependent: :destroy\nend\n"
      File.write(path, source)
      config = Mutineer::Config.new(sources: [path], tests: [], project_root: root,
                                    operators: %w[macro_removal macro_option_removal],
                                    strategy: "full_reload", daemon: true, framework: "minitest")
      subject = Mutineer::Project.discover([path], macros: true).find(&:macro?)
      yield root, subject, config, source
    end
  end

  def with_macro_job
    with_macro_app do |root, subject, config, source|
      jobs, = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[macro_removal]))
      job = jobs.find { |found, _mutation, _id| found.qualified_name == subject.qualified_name }
      tests = %w[a_test.rb b_test.rb].map do |name|
        path = File.join(root, "test/models", name)
        File.write(path, "class T; end\n")
        path
      end
      yield job, config, { subject.file => source }, tests
    end
  end

  def macro_job(operator)
    mutation = Mutineer::Mutation.new(start_offset: 0, end_offset: 1, replacement: "nil", operator: operator)
    [nil, mutation, "id"]
  end
end
