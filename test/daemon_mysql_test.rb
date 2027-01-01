# frozen_string_literal: true

require_relative "test_helper"
require_relative "rspec_daemon_helpers"
require_relative "run_lock_helpers"
require "mutineer/daemon_client"
require "mutineer/rails_worker_db"
require "mutineer/runner"
require "mutineer/cli"
require "open3"
require "tmpdir"
require "fileutils"

# MySQL worker databases. Skipped unless DB=mysql. The CI job sets that and
# provides MySQL 8. These tests use the fixture app's mysql2 client.
class DaemonMysqlTest < Minitest::Test
  include RunLockHelpers
  include RspecDaemonHelpers

  APP = File.expand_path("fixtures/rails_app", __dir__)
  ROOT = File.expand_path("..", __dir__)
  ORDER = File.join(APP, "app/models/order.rb")
  TEST_FILE = File.join(APP, "test/models/order_test.rb")
  WORKER_DB = File.expand_path("../lib/mutineer/rails_worker_db.rb", __dir__)
  BASE = ENV.fetch("MYSQL_DATABASE", "mutineer_rails_test")

  def setup
    skip "set DB=mysql to run MySQL worker-database tests" unless ENV["DB"] == "mysql"
  end

  def config_for(jobs)
    Mutineer::Config.new(
      sources: [ORDER], tests: [TEST_FILE], project_root: APP, boot: "config/environment",
      rails: true, daemon: true, strategy: "reload", framework: "minitest", jobs: jobs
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
      workers = [0, 1].map { |slot| Mutineer::RailsWorkerDb.mysql_worker_database(BASE, slot) }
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

  def fixture_ruby(script, extra_env: {})
    Open3.capture2e(app_env.merge(extra_env), "bundle", "exec", "ruby", "-e", script,
                    chdir: APP, unsetenv_others: true)
  end

  def statuses(aggregate)
    aggregate.results.map { |result| [result.id, result.status] }.sort
  end

  def test_jobs_3_worker_databases_hold_the_base_rows_during_the_run
    client = nil
    client = Mutineer::DaemonClient.new(boot: boot_config(slots: 3), app_root: APP).start
    names = 3.times.map { |slot| Mutineer::RailsWorkerDb.mysql_worker_database(BASE, slot) }
    script = <<~RUBY
      require "mysql2"
      conn = Mysql2::Client.new(#{mysql_connect_literal("nil")})
      #{names.inspect}.each do |name|
        quoted = "`" + name.gsub("`", "``") + "`"
        count = conn.query("SELECT COUNT(*) AS c FROM \#{quoted}.seeded_rows", as: :hash).first["c"]
        puts "\#{name}=\#{count}"
      end
    RUBY
    out, status = fixture_ruby(script)
    assert status.success?, out
    names.each { |name| assert_includes out, "#{name}=1" }
  ensure
    client&.quit
  end

  def test_provision_runs_again_when_coverage_is_cached
    Dir.mktmpdir("mutineer-mysql-cache") do |dir|
      config = config_for(1)
      config.cache_dir = dir
      capture_subprocess_io { Mutineer::Runner.execute(config) }
      aggregate = nil
      _out, err = capture_subprocess_io { aggregate = Mutineer::Runner.execute(config).first }
      assert_equal 100.0, aggregate.mutation_score
      assert_includes err, "provisioned 1 mysql worker database(s) from #{BASE}"
      refute_match(/is not tested with the daemon|is not supported\. The daemon needs MySQL 8\.0|could not read the MySQL server version/, err)
    end
  end

  def test_rspec_jobs_4_matches_jobs_1
    databases = 4.times.map { |slot| Mutineer::RailsWorkerDb.mysql_worker_database(BASE, slot) }
    err = assert_rspec_workers(databases)
    assert_includes err, "provisioned 4 mysql worker database(s) from #{BASE}"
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

  def test_structure_sql_worker_schema_matches_the_base
    path = File.join(APP, "db", "structure.sql")
    File.write(path, <<~SQL)
      CREATE TABLE structure_marks (
        id int NOT NULL,
        label varchar(20) NOT NULL,
        PRIMARY KEY (id)
      ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    SQL
    script = <<~RUBY
      require "./config/environment"
      require "mysql2"
      require #{WORKER_DB.inspect}
      load #{File.join(APP, "db/schema.rb").inspect}
      begin
        ActiveRecord::Base.connection.execute("DELETE FROM orders")
        ActiveRecord::Base.connection.execute("INSERT INTO orders (quantity, unit_price_cents, rush, created_at, updated_at) VALUES (3, 4, 0, NOW(), NOW())")
        ActiveRecord.schema_format = :sql
        Mutineer::RailsWorkerDb.provision(1)
        name = Mutineer::RailsWorkerDb.mysql_worker_database(#{BASE.inspect}, 0)
        conn = Mysql2::Client.new(#{mysql_connect_literal(BASE.inspect)})
        def column_list(conn, schema, table)
          sql = "SELECT COLUMN_NAME AS n, COLUMN_TYPE AS t, IS_NULLABLE AS nullable, EXTRA AS extra " \
                "FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '\#{conn.escape(schema)}' " \
                "AND TABLE_NAME = '\#{conn.escape(table)}' ORDER BY ORDINAL_POSITION"
          conn.query(sql, as: :hash).map { |row| [row["n"], row["t"], row["nullable"], row["extra"]].join(":") }.join(",")
        end
        quoted = "`" + name.gsub("`", "``") + "`"
        mark = conn.query("SELECT COUNT(*) AS c FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\#{conn.escape(name)}' AND TABLE_NAME = 'structure_marks'", as: :hash).first["c"]
        base_count = conn.query("SELECT COUNT(*) AS c FROM orders", as: :hash).first["c"]
        slot_count = conn.query("SELECT COUNT(*) AS c FROM \#{quoted}.orders", as: :hash).first["c"]
        base_cols = column_list(conn, #{BASE.inspect}, "orders")
        slot_cols = column_list(conn, name, "orders")
        puts "orders_match=\#{base_cols == slot_cols}"
        puts "mark=\#{mark}"
        puts "rows=\#{base_count}:\#{slot_count}"
      ensure
        # Later tests copy the test database, so leave orders as the schema load left it.
        Mysql2::Client.new(#{mysql_connect_literal(BASE.inspect)}).query("DELETE FROM orders")
      end
    RUBY
    out, status = fixture_ruby(script)
    assert status.success?, out
    assert_includes out, "orders_match=true", out
    assert_includes out, "mark=1", out
    assert_match(/rows=(\d+):\1\b/, out)
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  # The schema load creates the triggers in the slot before the copy. They must
  # not fire on the copied rows, and they must exist again after the copy, in
  # the same order, sql_mode, and collation. PRECEDES makes the firing order
  # differ from both name order and file order. New sessions start in
  # ANSI_QUOTES, so names read back must still parse in the triggers' modes.
  # The audit trigger uses the mysqldump form of a Rails structure dump.
  def test_structure_sql_triggers_do_not_fire_during_the_copy
    path = File.join(APP, "db", "structure.sql")
    File.write(path, <<~SQL)
      CREATE TABLE trigger_audits (
        id int NOT NULL AUTO_INCREMENT,
        item_id int NOT NULL,
        PRIMARY KEY (id)
      ) ENGINE=InnoDB;
      CREATE TABLE trigger_items (
        id int NOT NULL,
        label varchar(20) NOT NULL,
        PRIMARY KEY (id)
      ) ENGINE=InnoDB;
      CREATE TRIGGER trigger_items_label BEFORE INSERT ON trigger_items FOR EACH ROW SET NEW.label = 'from trigger';
      CREATE TRIGGER trigger_items_mark BEFORE INSERT ON trigger_items FOR EACH ROW PRECEDES trigger_items_label SET NEW.label = CONCAT(NEW.label, '!');
      SET SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION', collation_connection = 'utf8mb4_unicode_ci';
      DELIMITER ;;
      /*!50003 CREATE*/ /*!50017 DEFINER=CURRENT_USER*/ /*!50003 TRIGGER trigger_items_audit AFTER INSERT ON trigger_items FOR EACH ROW BEGIN
        INSERT INTO trigger_audits (item_id) VALUES (NEW.id);
      END */;;
      DELIMITER ;
    SQL
    script = <<~RUBY
      require "./config/environment"
      require "mysql2"
      require #{WORKER_DB.inspect}
      conn = Mysql2::Client.new(#{mysql_connect_literal(BASE.inspect)})
      global_mode = conn.query("SELECT @@GLOBAL.sql_mode AS m", as: :hash).first["m"]
      begin
        conn.query("SET GLOBAL sql_mode = CONCAT_WS(',', NULLIF(@@GLOBAL.sql_mode, ''), 'ANSI_QUOTES')")
        # The same mysql client load Rails gives each slot, so both sides have the same triggers.
        ActiveRecord::Tasks::DatabaseTasks.structure_load(ActiveRecord::Base.connection_db_config, #{path.inspect})
        conn.query("INSERT INTO trigger_items (id, label) VALUES (1, 'a'), (2, 'b')")
        conn.query("UPDATE trigger_items SET label = CONCAT('base ', id)")
        ActiveRecord.schema_format = :sql
        Mutineer::RailsWorkerDb.provision(2)
        dump = lambda do |sql|
          conn.query(sql, as: :array).map { |row| row.join(":") }.join(",")
        end
        triggers = lambda do |schema|
          dump.call("SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER, " \\
                    "ACTION_STATEMENT, SQL_MODE, COLLATION_CONNECTION, CHARACTER_SET_CLIENT, DEFINER " \\
                    "FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '\#{conn.escape(schema)}' ORDER BY TRIGGER_NAME")
        end
        base_triggers = triggers.call(#{BASE.inspect})
        2.times do |slot|
          name = Mutineer::RailsWorkerDb.mysql_worker_database(#{BASE.inspect}, slot)
          quoted = "`" + name.gsub("`", "``") + "`"
          %w[trigger_items trigger_audits].each do |table|
            base_rows = dump.call("SELECT * FROM \#{table} ORDER BY id")
            slot_rows = dump.call("SELECT * FROM \#{quoted}.\#{table} ORDER BY id")
            puts "slot\#{slot} \#{table}=\#{base_rows} slot=\#{slot_rows} match=\#{base_rows == slot_rows}"
          end
          slot_triggers = triggers.call(name)
          puts "slot\#{slot} triggers=\#{base_triggers.inspect} slot=\#{slot_triggers.inspect} match=\#{base_triggers == slot_triggers}"
        end
      ensure
        conn.query("DROP TABLE IF EXISTS trigger_items")
        conn.query("DROP TABLE IF EXISTS trigger_audits")
        conn.query("SET GLOBAL sql_mode = '\#{conn.escape(global_mode)}'")
      end
    RUBY
    out, status = fixture_ruby(script)
    assert status.success?, out
    2.times do |slot|
      assert_match(/^slot#{slot} trigger_items=1:base 1,2:base 2 slot=.* match=true$/, out)
      assert_match(/^slot#{slot} trigger_audits=1:1,2:2 slot=.* match=true$/, out)
      assert_match(/^slot#{slot} triggers="trigger_items_audit:.*trigger_items_label:.*trigger_items_mark:.* match=true$/, out)
    end
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def test_generated_column_and_foreign_key_copy_without_error
    script = <<~RUBY
      require "./config/environment"
      require "mysql2"
      require #{WORKER_DB.inspect}
      conn = Mysql2::Client.new(#{mysql_connect_literal(BASE.inspect)})
      conn.query("DROP TABLE IF EXISTS children")
      conn.query("DROP TABLE IF EXISTS parents")
      conn.query("CREATE TABLE parents (id bigint NOT NULL PRIMARY KEY, name varchar(50) NOT NULL) ENGINE=InnoDB")
      conn.query("CREATE TABLE children (id bigint NOT NULL PRIMARY KEY, parent_id bigint NOT NULL, qty int NOT NULL, price int NOT NULL, total int GENERATED ALWAYS AS (qty * price) STORED, CONSTRAINT fk_children_parent FOREIGN KEY (parent_id) REFERENCES parents (id)) ENGINE=InnoDB")
      conn.query("INSERT INTO parents (id, name) VALUES (1, 'ada')")
      conn.query("INSERT INTO children (id, parent_id, qty, price) VALUES (1, 1, 2, 5)")
      Mutineer::RailsWorkerDb.provision(1)
      name = Mutineer::RailsWorkerDb.mysql_worker_database(#{BASE.inspect}, 0)
      slot = Mysql2::Client.new(#{mysql_connect_literal("name")})
      row = slot.query("SELECT p.name AS name, c.qty AS qty, c.total AS total FROM children c JOIN parents p ON p.id = c.parent_id", as: :hash).first
      puts "copied=\#{row["name"]} \#{row["qty"]} \#{row["total"]}"
    RUBY
    out, status = fixture_ruby(script)
    assert status.success?, out
    assert_includes out, "copied=ada 2 10"
  ensure
    fixture_ruby(<<~RUBY)
      require "mysql2"
      conn = Mysql2::Client.new(#{mysql_connect_literal(BASE.inspect)})
      conn.query("DROP TABLE IF EXISTS children")
      conn.query("DROP TABLE IF EXISTS parents")
    RUBY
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
      assert_includes out, "provisioned 1 mysql worker database(s) from #{BASE}"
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
      assert_equal 2, out.scan("provisioned 1 mysql worker database(s)").size, out
      assert_equal 2, daemon_pids(roles, "solo").size, "the respawn booted as solo\n#{File.read(roles)}"
    end
  ensure
    stop_holder(pid, signal: "KILL")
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
    log = File.join(APP, "tmp", "mysql-routes-#{Process.pid}")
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
    expected = [0, 1].map { |slot| Mutineer::RailsWorkerDb.mysql_worker_database(BASE, slot) }
    lines = File.readlines(log, chomp: true)
    assert_equal expected.sort, lines.uniq.sort
  ensure
    prior&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.rm_f(log) if log
  end

  private

  def request(client, id, code)
    client.request(id: id, worker: 0, timeout: 60,
                   payload: { "code" => code, "source_file" => ORDER }, tests: [TEST_FILE])
  end

  # Keyword arguments for Mysql2::Client.new. `database_expr` is Ruby source.
  def mysql_connect_literal(database_expr)
    parts = []
    parts << "host: #{ENV['MYSQL_HOST'].inspect}" if ENV["MYSQL_HOST"] && !ENV["MYSQL_HOST"].empty?
    parts << "port: #{Integer(ENV['MYSQL_PORT'])}" if ENV["MYSQL_PORT"] && !ENV["MYSQL_PORT"].empty?
    parts << "username: #{ENV['MYSQL_USER'].inspect}" if ENV["MYSQL_USER"] && !ENV["MYSQL_USER"].empty?
    parts << "password: #{ENV['MYSQL_PASSWORD'].inspect}" if ENV.key?("MYSQL_PASSWORD")
    parts << "database: #{database_expr}" unless database_expr == "nil"
    parts.join(", ")
  end

  def spawn_holder(script)
    read, write = IO.pipe
    pid = spawn(app_env, "bundle", "exec", "ruby", "-e", script,
                chdir: APP, unsetenv_others: true, out: write, pgroup: true)
    write.close
    line = read.gets
    read.close
    flunk("holder did not start: #{line.inspect}") unless line&.start_with?("READY")
    pid
  end

  def stop_holder(pid, signal: "TERM")
    return unless pid

    Process.kill(signal, -pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::EPERM, Errno::ECHILD
    nil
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

end
