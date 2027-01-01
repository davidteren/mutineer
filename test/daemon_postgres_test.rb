# frozen_string_literal: true

require_relative "test_helper"
require_relative "run_lock_helpers"
require "mutineer/daemon_client"
require "mutineer/rails_worker_db"
require "mutineer/runner"
require "mutineer/cli"
require "open3"
require "tmpdir"
require "json"
require "fileutils"

# Postgres worker databases. Skipped unless DB=postgres. The CI job sets that
# and provides Postgres 16. These tests use the fixture app's pg client.
class DaemonPostgresTest < Minitest::Test
  include RunLockHelpers

  APP = File.expand_path("fixtures/rails_app", __dir__)
  ROOT = File.expand_path("..", __dir__)
  ORDER = File.join(APP, "app/models/order.rb")
  TEST_FILE = File.join(APP, "test/models/order_test.rb")
  SPEC_FILE = File.join(APP, "spec/models/order_spec.rb")
  WORKER_DB = File.expand_path("../lib/mutineer/rails_worker_db.rb", __dir__)
  BASE = ENV.fetch("PGDATABASE", "mutineer_rails_test")

  def setup
    skip "set DB=postgres to run Postgres worker-database tests" unless ENV["DB"] == "postgres"
  end

  def config_for(jobs, tests: [TEST_FILE], framework: "minitest")
    Mutineer::Config.new(
      sources: [ORDER], tests: tests, project_root: APP, boot: "config/environment",
      rails: true, daemon: true, strategy: "reload", framework: framework, jobs: jobs
    )
  end

  # #673: with `connects_to database: { writing: :primary }` in
  # ApplicationRecord, each test runs on its worker's own database. The
  # fixture test logs the database of the live connection.
  def test_connects_to_keeps_each_test_on_the_worker_database
    Dir.mktmpdir("mutineer-route") do |dir|
      log = File.join(dir, "route.log")
      config = config_for(2)
      config.tests = [File.join(APP, "test/models/route_probe_test.rb")]
      aggregate = nil
      with_env("MUTINEER_CONNECTS_TO" => "writing", "MUTINEER_ROUTE_LOG" => log) do
        capture_subprocess_io { aggregate, = Mutineer::Runner.execute(config) }
      end
      workers = [0, 1].map { |slot| Mutineer::RailsWorkerDb.postgres_worker_database(BASE, slot) }
      lines = File.exist?(log) ? File.readlines(log, chomp: true) : []
      refute_empty lines, "the tests logged no route"
      refute_includes lines, BASE, "a test ran on the base database"
      assert_empty lines - workers, "a test ran off its worker database: #{lines.tally}"
      assert_equal workers.sort, lines.uniq.sort, "the two workers did not each use their own database: #{lines.tally}"
      refute_empty aggregate.results, "the run gave no results"
      assert_empty aggregate.results.map(&:status) & %i[error timeout], "a mutant errored or timed out"
    end
  end

  def boot_config(slots: 2, role: nil, cache_dir: nil)
    boot = {
      project_root: APP,
      boot: File.join(APP, "config/environment"),
      load_paths: [File.join(APP, "test")],
      source_dirs: [File.join(APP, "app/models")],
      framework: "minitest",
      rails: true,
      require_paths: [File.join(APP, "test/support/seed_setup")],
      slots: slots
    }
    boot[:db_role] = role if role
    boot[:cache_dir] = cache_dir if cache_dir
    boot
  end

  def app_env
    Mutineer::DaemonClient.new(boot: boot_config, app_root: APP).send(:app_env)
  end

  def fixture_ruby(script, extra_env: {}, args: [])
    Open3.capture2e(app_env.merge(extra_env), "bundle", "exec", "ruby", "-e", script, *args,
                    chdir: APP, unsetenv_others: true)
  end

  def statuses(aggregate)
    aggregate.results.map { |result| [result.id, result.status] }.sort
  end

  def test_four_slots_copy_the_base_rows
    client = Mutineer::DaemonClient.new(boot: boot_config(slots: 4), app_root: APP).start
    client.quit
    names = 4.times.map { |slot| Mutineer::RailsWorkerDb.postgres_worker_database(BASE, slot) }
    script = <<~RUBY
      require "pg"
      #{names.inspect}.each do |name|
        conn = PG.connect(#{pg_connect_literal("dbname: name")})
        count = conn.exec("SELECT COUNT(*) FROM seeded_rows").getvalue(0, 0)
        puts "\#{name}=\#{count}"
      end
    RUBY
    out, status = fixture_ruby(script)
    assert status.success?, out
    names.each { |name| assert_includes out, "#{name}=1" }
  end

  def test_provision_runs_again_when_coverage_is_cached
    Dir.mktmpdir("mutineer-pg-cache") do |dir|
      config = config_for(1)
      config.cache_dir = dir
      capture_subprocess_io { Mutineer::Runner.execute(config) }
      aggregate = nil
      _out, err = capture_subprocess_io { aggregate = Mutineer::Runner.execute(config).first }
      assert_equal 100.0, aggregate.mutation_score
      assert_includes err, "provisioned 1 postgres worker database(s) from #{BASE}"
    end
  end

  def test_jobs_8_matches_jobs_1
    serial = nil
    parallel = nil
    capture_subprocess_io do
      serial = Mutineer::Runner.execute(config_for(1)).first
      parallel = Mutineer::Runner.execute(config_for(8)).first
    end
    assert_equal statuses(serial), statuses(parallel)
    assert_equal 100.0, parallel.mutation_score
    assert_operator parallel.killed_count, :>, 0
  end

  def test_rspec_jobs_4_matches_jobs_1
    serial = nil
    parallel = nil
    err = capture_subprocess_io do
      serial = Mutineer::Runner.execute(config_for(1, tests: [SPEC_FILE], framework: "rspec")).first
      parallel = Mutineer::Runner.execute(config_for(4, tests: [SPEC_FILE], framework: "rspec")).first
    end.last
    assert_includes err, "provisioned 4 postgres worker database(s) from #{BASE}"
    assert_equal statuses(serial), statuses(parallel)
    assert_equal 100.0, parallel.mutation_score
  end

  def test_a_restarted_worker_reconnects_without_provisioning_again
    client = nil
    primer = Mutineer::DaemonClient.new(boot: boot_config(slots: 1), app_root: APP).start
    primer.quit
    client = Mutineer::DaemonClient.new(boot: boot_config(slots: 1, role: "worker"), app_root: APP).start
    pid = client.instance_variable_get(:@wait_thr).pid
    Process.kill("KILL", pid)
    code = File.read(ORDER)
    assert_equal "error", request(client, 1, code)
    assert_equal "survived", request(client, 2, code)
  ensure
    client&.quit
  end

  def test_an_open_session_on_the_base_stops_before_mutants
    holder = spawn_holder(<<~RUBY)
      require "pg"
      PG.connect(#{pg_connect_literal("dbname: #{BASE.inspect}")})
      $stdout.puts "HELD"
      $stdout.flush
      sleep 180
    RUBY
    out, status = run_cli(1)
    assert_equal 3, status.exitstatus, out
    assert_includes out, BASE
    assert_match(/being accessed|other users|could not provision/i, out)
    refute_match(/mutation score/i, out)
  ensure
    stop_holder(holder)
  end

  def test_a_role_without_createdb_stops_and_names_the_permission
    out, status = fixture_ruby(<<~RUBY)
      require "pg"
      conn = PG.connect(#{pg_connect_literal("dbname: #{BASE.inspect}")})
      if conn.exec("SELECT 1 FROM pg_roles WHERE rolname = 'mutineer_no_createdb'").ntuples.positive?
        conn.exec("REASSIGN OWNED BY mutineer_no_createdb TO CURRENT_USER")
        conn.exec("DROP OWNED BY mutineer_no_createdb CASCADE")
        conn.exec("DROP ROLE mutineer_no_createdb")
      end
      conn.exec("CREATE ROLE mutineer_no_createdb LOGIN NOSUPERUSER NOCREATEDB PASSWORD 'mutineer_no_createdb'")
      conn.exec("GRANT CONNECT ON DATABASE postgres TO mutineer_no_createdb")
      conn.exec("GRANT CONNECT ON DATABASE #{BASE} TO mutineer_no_createdb")
      conn.exec("GRANT USAGE, CREATE ON SCHEMA public TO mutineer_no_createdb")
      conn.exec("DROP TABLE IF EXISTS seeded_rows")
      # A leftover slot belongs to the superuser. Drop it first so this run
      # fails on CREATE DATABASE, which is the missing CREATEDB permission.
      #{(0..7).map { |slot| Mutineer::RailsWorkerDb.postgres_worker_database(BASE, slot) }.inspect}.each do |name|
        quoted = '"' + name.gsub('"', '""') + '"'
        conn.exec("DROP DATABASE IF EXISTS " + quoted)
      end
      conn.exec("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO mutineer_no_createdb")
    RUBY
    assert status.success?, out

    out, status = run_cli(1, env: { "PGUSER" => "mutineer_no_createdb", "PGPASSWORD" => "mutineer_no_createdb" })
    assert_equal 3, status.exitstatus, out
    assert_match(/permission denied/i, out)
    assert_includes out, BASE
  ensure
    fixture_ruby(<<~RUBY)
      require "pg"
      conn = PG.connect(#{pg_connect_literal("dbname: #{BASE.inspect}")})
      if conn.exec("SELECT 1 FROM pg_roles WHERE rolname = 'mutineer_no_createdb'").ntuples.positive?
        conn.exec("REASSIGN OWNED BY mutineer_no_createdb TO CURRENT_USER")
        conn.exec("DROP OWNED BY mutineer_no_createdb CASCADE")
        conn.exec("DROP ROLE mutineer_no_createdb")
      end
    RUBY
  end

  # 20-D2 (thread T19 of #245): the same role with the default daemon. The
  # real PostgreSQL permission error has kind "refused", so the run keeps the
  # daemon with one worker on the test database itself, scores, and names the
  # grant that brings parallel workers back. The fixture's test_helper loads
  # the schema with `force: true`, so the role must own the tables. They go
  # back to the current user afterwards, before DROP OWNED, which would drop them.
  def test_a_role_without_createdb_gets_one_worker_on_the_test_database_by_default
    out, status = fixture_ruby(<<~RUBY)
      require "pg"
      conn = PG.connect(#{pg_connect_literal("dbname: #{BASE.inspect}")})
      if conn.exec("SELECT 1 FROM pg_roles WHERE rolname = 'mutineer_no_createdb'").ntuples.positive?
        conn.exec("REASSIGN OWNED BY mutineer_no_createdb TO CURRENT_USER")
        conn.exec("DROP OWNED BY mutineer_no_createdb CASCADE")
        conn.exec("DROP ROLE mutineer_no_createdb")
      end
      conn.exec("CREATE ROLE mutineer_no_createdb LOGIN NOSUPERUSER NOCREATEDB PASSWORD 'mutineer_no_createdb'")
      conn.exec("GRANT CONNECT ON DATABASE postgres TO mutineer_no_createdb")
      conn.exec("GRANT CONNECT ON DATABASE #{BASE} TO mutineer_no_createdb")
      conn.exec("GRANT USAGE, CREATE ON SCHEMA public TO mutineer_no_createdb")
      conn.exec("DROP TABLE IF EXISTS seeded_rows")
      #{(0..7).map { |slot| Mutineer::RailsWorkerDb.postgres_worker_database(BASE, slot) }.inspect}.each do |name|
        quoted = '"' + name.gsub('"', '""') + '"'
        conn.exec("DROP DATABASE IF EXISTS " + quoted)
      end
      # A table's own sequences follow it.
      conn.exec("SELECT tablename FROM pg_tables WHERE schemaname = 'public'").each do |row|
        quoted = '"' + row["tablename"].gsub('"', '""') + '"'
        conn.exec("ALTER TABLE public." + quoted + " OWNER TO mutineer_no_createdb")
      end
    RUBY
    assert status.success?, out

    Dir.mktmpdir do |dir|
      report = File.join(dir, "report.json")
      out, status = run_resolved_cli(4, report, env: { "PGUSER" => "mutineer_no_createdb",
                                                       "PGPASSWORD" => "mutineer_no_createdb" })
      assert_equal 0, status.exitstatus, out
      # The server's error text spans lines, so the warning is read whole.
      assert_equal 1, out.scan("This run uses one daemon worker on the test database itself.").size, out
      assert_match(/permission denied to create database/i, out)
      assert_includes out, 'ALTER ROLE "mutineer_no_createdb" CREATEDB;'
      summary = JSON.parse(File.read(report)).fetch("summary")
      assert_equal %w[daemon reload], summary.values_at("backend", "strategy")
      assert_equal 100.0, summary["score"], out
      assert_operator summary["killed"], :>, 0
      assert_equal 0, summary["errored"], out
    end
  ensure
    fixture_ruby(<<~RUBY)
      require "pg"
      conn = PG.connect(#{pg_connect_literal("dbname: #{BASE.inspect}")})
      if conn.exec("SELECT 1 FROM pg_roles WHERE rolname = 'mutineer_no_createdb'").ntuples.positive?
        conn.exec("REASSIGN OWNED BY mutineer_no_createdb TO CURRENT_USER")
        conn.exec("DROP OWNED BY mutineer_no_createdb CASCADE")
        conn.exec("DROP ROLE mutineer_no_createdb")
      end
    RUBY
  end

  def test_a_second_run_stops_while_the_first_holds_the_lock
    holder = spawn_holder(<<~RUBY)
      require "./config/environment"
      require #{WORKER_DB.inspect}
      Mutineer::RailsWorkerDb.prepare_worker!
      $stdout.puts "READY"
      $stdout.flush
      sleep 180
    RUBY
    out, status = run_cli(1)
    assert_equal 3, status.exitstatus, out
    assert_includes out, "another Mutineer run is using #{BASE}"
  ensure
    stop_holder(holder)
  end

  # #556: the run lock is never free while provision moves from exclusive to
  # shared. A second session asks for the exclusive lock after every statement
  # of the lock session. It must never get it.
  def test_provision_never_frees_the_run_lock
    out, status = fixture_ruby(<<~RUBY)
      require "./config/environment"
      require "pg"
      require #{WORKER_DB.inspect}
      db = Mutineer::RailsWorkerDb
      keys = db.lock_keys(#{BASE.inspect})
      probe = PG.connect(#{pg_connect_literal('dbname: Mutineer::RailsWorkerDb::MAINTENANCE_DATABASE')})
      ask = ->(function) { probe.exec_params("SELECT \#{function}($1, $2)", keys).getvalue(0, 0) == "t" }
      seen = []
      free_after = []
      open_session = db.method(:open_maintenance_connection)
      db.define_singleton_method(:open_maintenance_connection) do |hash, base|
        conn = open_session.call(hash, base)
        %i[exec exec_params].each do |name|
          conn.define_singleton_method(name) do |*args|
            result = super(*args)
            seen << args.first
            if ask.call("pg_try_advisory_lock")
              free_after << args.first
              ask.call("pg_advisory_unlock")
            end
            result
          end
        end
        conn
      end
      db.provision(1)
      puts "LOCK_STATEMENTS=\#{seen.count { |sql| sql.include?("advisory") }}"
      puts "FREE_AFTER=\#{free_after.inspect}"
      second_run = ask.call("pg_try_advisory_lock")
      puts "WORKER_JOINS=\#{ask.call("pg_try_advisory_lock_shared")} SECOND_RUN_STARTS=\#{second_run}"
    RUBY
    assert status.success?, out
    assert_includes out, "LOCK_STATEMENTS=3"
    assert_includes out, "FREE_AFTER=[]"
    assert_includes out, "WORKER_JOINS=true SECOND_RUN_STARTS=false"
  end

  # A mutant fork frees its copy of the lock client at its next GC. That must
  # not end the parent's session, or a second run could drop live databases.
  def test_the_lock_survives_a_fork_child_that_frees_its_copy
    holder = spawn_holder(<<~RUBY)
      require "./config/environment"
      require #{WORKER_DB.inspect}
      Mutineer::RailsWorkerDb.prepare_worker!
      child = fork do
        Mutineer::RailsWorkerDb.forget_lock_connection_after_fork!
        3.times { Array.new(100_000) { "x" * 10 } && GC.start(full_mark: true, immediate_sweep: true) }
        exit!(0)
      end
      Process.wait(child)
      $stdout.puts "READY"
      $stdout.flush
      sleep 180
    RUBY
    out, status = run_cli(1)
    assert_equal 3, status.exitstatus, out
    assert_includes out, "another Mutineer run is using #{BASE}"
  ensure
    stop_holder(holder)
  end

  def test_a_killed_run_does_not_block_the_next_run
    holder = spawn_holder(<<~RUBY)
      require "./config/environment"
      require #{WORKER_DB.inspect}
      Mutineer::RailsWorkerDb.provision(2)
      $stdout.puts "READY"
      $stdout.flush
      sleep 180
    RUBY
    stop_holder(holder, signal: "KILL")
    holder = nil
    aggregate = nil
    capture_subprocess_io { aggregate = Mutineer::Runner.execute(config_for(1)).first }
    assert_equal 100.0, aggregate.mutation_score
  ensure
    stop_holder(holder)
  end

  # #416, gap 3: a run whose first daemon did not boot takes the exclusive
  # lock in its one worker daemon, so it stops beside another run.
  def test_a_fallback_run_stops_while_another_run_holds_the_lock
    holder = spawn_holder(<<~RUBY)
      require "./config/environment"
      require #{WORKER_DB.inspect}
      Mutineer::RailsWorkerDb.prepare_worker!
      $stdout.puts "READY"
      $stdout.flush
      sleep 180
    RUBY
    Dir.mktmpdir do |dir|
      out, status = run_cli(1, boot: write_coverage_failing_boot(dir, APP))
      assert_equal 3, status.exitstatus, out
      assert_includes out, "daemon coverage map unavailable"
      assert_includes out, "another Mutineer run is using #{BASE}"
      refute_match(/mutation score/i, out)
    end
  ensure
    stop_holder(holder)
  end

  # #416, gap 3: alone, the fallback run's one daemon boots as "solo" and
  # copies its own worker database before any mutant runs.
  def test_a_fallback_run_alone_copies_its_worker_database_in_a_solo_daemon
    Dir.mktmpdir do |dir|
      roles = File.join(dir, "roles.log")
      out, status = run_cli(1, boot: write_coverage_failing_boot(dir, APP),
                               require_paths: [write_role_file(dir, roles)])
      assert_equal 0, status.exitstatus, out
      assert_includes out, "daemon coverage map unavailable"
      assert_includes out, "provisioned 1 postgres worker database(s) from #{BASE}"
      # A number, not "N/A": at least one mutant ran against the copied database.
      assert_match(/Mutation score: \d/, out)
      # The coverage daemon failed in its boot file, before the --require files.
      assert_equal ["solo"], File.readlines(roles, chomp: true).map { |line| line.split(" ", 2).last }
    end
  end

  # #416, gap 3: a respawn of the solo daemon asks for the exclusive lock
  # and copies again. Nothing its dead daemon left behind may hold the lock.
  def test_a_fallback_run_survives_a_respawn_of_its_solo_daemon
    pid = nil
    Dir.mktmpdir do |dir|
      roles = File.join(dir, "roles.log")
      log = File.join(dir, "run.log")
      pid = spawn_fixture_run(log, app: APP, source: ORDER, test: TEST_FILE,
                                   boot: write_coverage_failing_boot(dir, APP),
                                   require_paths: [write_hold_file(dir), write_role_file(dir, roles)])
      assert wait_for_mutant_phase(pid, log), "the run never reached its mutants\n#{File.read(log)}"
      Process.kill("KILL", daemon_pids(roles, "solo").fetch(0))
      status = wait_child(pid, timeout: 240)
      out = File.read(log)
      assert_equal 0, status.exitstatus, out
      assert_includes out, "respawning (1/3)"
      refute_includes out, "another Mutineer run"
      assert_equal 2, out.scan("provisioned 1 postgres worker database(s)").size, out
      assert_equal 2, daemon_pids(roles, "solo").size, "the respawn booted as solo\n#{File.read(roles)}"
    end
  ensure
    stop_holder(pid, signal: "KILL")
  end

  private

  def request(client, id, code)
    client.request(id: id, worker: 0, timeout: 60,
                   payload: { "code" => code, "source_file" => ORDER }, tests: [TEST_FILE])
  end

  # Keyword arguments for PG.connect, from the current environment.
  def pg_connect_literal(extra)
    parts = [extra]
    parts << "host: #{ENV['PGHOST'].inspect}" if ENV["PGHOST"] && !ENV["PGHOST"].empty?
    parts << "port: #{ENV['PGPORT'].inspect}" if ENV["PGPORT"] && !ENV["PGPORT"].empty?
    parts << "user: #{ENV['PGUSER'].inspect}" if ENV["PGUSER"] && !ENV["PGUSER"].empty?
    parts << "password: #{ENV['PGPASSWORD'].inspect}" if ENV["PGPASSWORD"] && !ENV["PGPASSWORD"].empty?
    parts.join(", ")
  end

  def spawn_holder(script)
    read, write = IO.pipe
    pid = spawn(app_env, "bundle", "exec", "ruby", "-e", script,
                chdir: APP, unsetenv_others: true, out: write, pgroup: true)
    write.close
    line = read.gets
    read.close
    flunk("holder did not start: #{line.inspect}") unless line&.start_with?("HELD", "READY")
    pid
  end

  def stop_holder(pid, signal: "TERM")
    return unless pid

    Process.kill(signal, -pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::EPERM, Errno::ECHILD
    nil
  end

  # The command a user types, under the app's own bundle: an in-process
  # --rails run loads the app in the Mutineer process, so it needs the app's
  # gems (rails), which the gem's own bundle does not have. No daemon value is
  # written, so the daemon is the --rails default. Writes a JSON report.
  def run_resolved_cli(jobs, report, env: {})
    Open3.capture2e(app_env.merge("DATABASE_URL" => nil, "RAILS_ENV" => "test").merge(env),
                    "bundle", "exec", "mutineer", "run", ORDER, "--test", TEST_FILE, "--rails",
                    "--jobs", jobs.to_s, "--format", "json", "--output", report,
                    chdir: APP, unsetenv_others: true)
  end

  def run_cli(jobs, env: {}, boot: "config/environment", require_paths: [])
    script = <<~RUBY
      require "mutineer"
      config = Mutineer::Config.new(
        sources: [#{ORDER.inspect}],
        tests: [#{TEST_FILE.inspect}],
        project_root: #{APP.inspect},
        boot: #{boot.inspect}, require_paths: #{require_paths.inspect},
        rails: true, daemon: true, strategy: "reload", framework: "minitest", jobs: #{jobs}
      )
      Mutineer::CLI.run(config)
    RUBY
    Open3.capture2e(fixture_run_env(env), "bundle", "exec", "ruby", "-Ilib", "-e", script,
                    chdir: ROOT)
  end

  def test_full_reload_matches_reload_on_order
    reloaded = full = nil
    capture_subprocess_io do
      reloaded = Mutineer::Runner.execute(config_for(1)).first
      full = Mutineer::Runner.execute(config_for(1).tap { |config| config.strategy = "full_reload" }).first
    end
    assert_equal statuses(reloaded), statuses(full)
    assert_operator full.killed_count, :>, 0
    assert_equal 0, full.errored_count
  end

  def test_full_reload_connects_to_uses_the_worker_database
    log = File.join(APP, "tmp", "postgres-routes-#{Process.pid}")
    FileUtils.rm_f(log)
    prior = {
      "MUTINEER_CONNECTS_TO" => ENV["MUTINEER_CONNECTS_TO"],
      "MUTINEER_ROUTE_LOG" => ENV["MUTINEER_ROUTE_LOG"]
    }
    ENV["MUTINEER_CONNECTS_TO"] = "writing"
    ENV["MUTINEER_ROUTE_LOG"] = log
    config = config_for(2)
    config.strategy = "full_reload"
    config.tests = [File.join(APP, "test/models/route_probe_test.rb")]
    capture_subprocess_io { Mutineer::Runner.execute(config) }
    expected = [0, 1].map { |slot| Mutineer::RailsWorkerDb.postgres_worker_database(BASE, slot) }
    lines = File.readlines(log, chomp: true)
    assert_equal expected.sort, lines.uniq.sort
  ensure
    prior&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.rm_f(log) if log
  end

end
