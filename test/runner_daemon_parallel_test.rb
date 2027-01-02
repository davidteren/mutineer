# frozen_string_literal: true

require_relative "test_helper"
require_relative "rspec_daemon_helpers"
require "mutineer/config"
require "mutineer/runner"
require "tmpdir"

# #26/U6 — the R7 correctness gate (non-negotiable, KTD-9). N concurrent daemon
# workers, each pinned to its OWN isolated database, must produce verdicts IDENTICAL
# to serial: same score, same kill count, same survivor set — with no transactional-
# fixture cross-talk. Proven on SQLite here (Postgres is U10). This identity is what
# lets `--jobs N` become safe (and, later, default) under Rails.
class RunnerDaemonParallelTest < Minitest::Test
  include RspecDaemonHelpers

  APP = File.expand_path("fixtures/rails_app", __dir__)

  def config_for(test_file, jobs, fail_fast: false)
    Mutineer::Config.new(
      sources: [File.join(APP, "app/models/order.rb")],
      tests: [File.join(APP, "test/models/#{test_file}")],
      project_root: APP, boot: "config/environment",
      rails: true, daemon: true, strategy: "reload",
      framework: "minitest", jobs: jobs, fail_fast: fail_fast
    )
  end

  # Order-independent outcome identity: parallel finish order must not change it.
  # Each mutant id with its status, as the PostgreSQL and MySQL tests compare
  # (20-D2 U5): equal counts can hide two mutants that swapped verdicts.
  def identity(aggregate)
    aggregate.results.map { |result| [result.id, result.status] }.sort
  end

  def assert_parallel_matches_serial(test_file)
    serial = nil
    capture_io { serial, = Mutineer::Runner.execute(config_for(test_file, 1)) } # silence progress noise
    parallel = nil
    _out, err = capture_io do
      parallel, = Mutineer::Runner.execute(config_for(test_file, 2))
    end
    assert_equal identity(serial), identity(parallel),
                 "--jobs 2 must equal --jobs 1 (score/kills/survivors) on #{test_file}"
    assert_match(%r{\[mutineer\] \d+/\d+ mutants \(\d+%\)}, err,
                 "daemon parallel path must emit progress on stderr")
    [serial, parallel]
  end

  def test_rspec_jobs_4_matches_jobs_1
    skip "SQLite only" unless ENV["DB"].to_s.empty?

    assert_rspec_workers(4.times.map { |slot| "test-#{slot}.sqlite3" })
  end

  # #616: each worker daemon knows its number before the app boots, and its
  # tests see that number and the worker database that carries it.
  def test_each_worker_daemon_and_its_tests_see_its_worker_number
    skip "SQLite only" unless ENV["DB"].to_s.empty?

    Dir.mktmpdir("mutineer-worker") do |dir|
      log = File.join(dir, "worker.log")
      at_boot = File.join(dir, "at_boot.rb")
      File.write(at_boot, %(File.write(ENV.fetch("MUTINEER_WORKER_LOG"), "boot \#{Process.pid} \#{ENV['MUTINEER_WORKER']}\\n", mode: "a")\n))
      config = config_for("route_probe_test.rb", 2)
      config.require_paths = [at_boot]
      capture_io do
        with_env("MUTINEER_WORKER_LOG" => log, "MUTINEER_ROUTE_LOG" => File.join(dir, "route.log")) do
          Mutineer::Runner.execute(config)
        end
      end
      boots, tests = File.readlines(log).map(&:split).partition { |line| line.first == "boot" }
      number = boots.to_h { |_, pid, worker| [pid, worker] }
      # The database name tells a mutant fork from a coverage capture, which runs on the base database.
      mutants = tests.select { |line| line.last.match?(/\Atest-\d+\.sqlite3\z/) }
      assert_equal %w[0 1], mutants.map { |line| number.fetch(line[1]) }.uniq.sort
      tests.each { |_, pid, worker, _| assert_equal number.fetch(pid), worker }
      mutants.each { |_, _, worker, name| assert_equal "test-#{worker}.sqlite3", name }
    end
  end

  def test_strong_suite_jobs2_equals_jobs1_and_scores_100
    serial, parallel = assert_parallel_matches_serial("order_test.rb")
    assert_equal 100.0, parallel.mutation_score
    assert_empty parallel.surviving_mutants, "strong suite leaves no survivors under --jobs 2"
    assert_operator serial.killed_count, :>, 0
  end

  def test_weak_suite_jobs2_equals_jobs1_with_real_survivors
    serial, parallel = assert_parallel_matches_serial("order_weak_test.rb")
    refute_empty parallel.surviving_mutants, "weak suite should still leave survivors under --jobs 2"
    assert_operator parallel.mutation_score, :<, 100.0
    assert_operator serial.killed_count, :>, 0
  end

  # #495: the serial and the parallel daemon paths each report boot, coverage
  # and mutant-run phase seconds, and each killed mutant reports its run seconds.
  def test_both_paths_report_phase_and_mutant_seconds
    [1, 2].each do |jobs|
      aggregate = extras = nil
      capture_io { aggregate, _map, extras = Mutineer::Runner.execute(config_for("order_test.rb", jobs)) }
      timing = extras.fetch(:timing)
      %i[boot_seconds coverage_seconds mutants_seconds].each do |key|
        assert_kind_of Float, timing[key], "--jobs #{jobs} #{key}"
      end
      killed = aggregate.results.select(&:killed?)
      refute_empty killed
      killed.each { |r| assert_kind_of Float, r.seconds, "--jobs #{jobs} #{r.id}" }
    end
  end

  # The identity above only holds because --fail-fast forces the serial path even
  # under --jobs 2 (a wall-clock stop in the parallel path would make the survivor
  # set/score non-deterministic). Proves the guard, not just its absence of crashing.
  def test_fail_fast_jobs2_equals_fail_fast_jobs1
    serial,   = Mutineer::Runner.execute(config_for("order_weak_test.rb", 1, fail_fast: true))
    parallel, = Mutineer::Runner.execute(config_for("order_weak_test.rb", 2, fail_fast: true))
    assert_equal identity(serial), identity(parallel),
                 "--fail-fast --jobs 2 must equal --fail-fast --jobs 1 (guarded to serial)"
  end

  # #673: with `connects_to database: { writing: :primary }` in
  # ApplicationRecord, every test in a worker must run on that worker's own
  # database. The fixture tests log the file of the live connection.
  def test_connects_to_keeps_a_model_mutant_on_the_worker_database
    assert_route_on_worker_databases("app/models/order.rb", "route_probe_test.rb", eager: false)
  end

  # #673: a mutant of ApplicationRecord runs its `connects_to` again in the fork.
  def test_connects_to_keeps_an_application_record_mutant_on_the_worker_database
    assert_route_on_worker_databases("app/models/application_record.rb", "application_record_test.rb", eager: false)
  end

  # #673: the same with eager load on, where the class body ran at boot.
  def test_connects_to_keeps_an_eager_loaded_application_record_mutant_on_the_worker_database
    assert_route_on_worker_databases("app/models/application_record.rb", "application_record_test.rb", eager: true)
  end

  # Runs the source at --jobs 1 and --jobs 2 and checks the route log of each
  # run: not empty, each worker file and no other, and the same statuses at both counts.
  def assert_route_on_worker_databases(source, test_file, eager:)
    skip "SQLite route tests run only when DB is unset" if ENV["DB"] && !ENV["DB"].empty?

    statuses = [1, 2].map do |jobs|
      Dir.mktmpdir("mutineer-route") do |dir|
        log = File.join(dir, "route.log")
        aggregate = nil
        env = { "MUTINEER_CONNECTS_TO" => "writing", "MUTINEER_ROUTE_LOG" => log,
                "MUTINEER_EAGER_LOAD" => eager ? "1" : nil }
        with_env(env) do
          config = Mutineer::Config.new(
            sources: [File.join(APP, source)], tests: [File.join(APP, "test/models/#{test_file}")],
            project_root: APP, boot: "config/environment", rails: true, daemon: true,
            strategy: "reload", framework: "minitest", jobs: jobs
          )
          capture_io { aggregate, = Mutineer::Runner.execute(config) }
        end
        lines = File.exist?(log) ? File.readlines(log, chomp: true) : []
        refute_empty lines, "--jobs #{jobs}: the tests logged no route"
        workers = (0...jobs).map { |slot| "test-#{slot}.sqlite3" }
        assert_empty lines - workers, "--jobs #{jobs}: a test ran off its worker database: #{lines.tally}"
        assert_equal workers, lines.uniq.sort, "--jobs #{jobs}: the workers did not each use their own database: #{lines.tally}"
        statuses = aggregate.results.map(&:status)
        refute_empty statuses, "--jobs #{jobs}: the run gave no results"
        assert_empty statuses & %i[error timeout], "--jobs #{jobs}: a mutant errored or timed out: #{statuses.tally}"
        statuses.tally
      end
    end
    assert_equal statuses[0], statuses[1], "--jobs 2 must give the statuses of --jobs 1"
  end
end
