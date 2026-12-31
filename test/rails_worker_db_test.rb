# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "mutineer/rails_worker_db"
require "open3"
require "tmpdir"

# #26/U5 — Rails-free unit coverage for the pure parts of the worker-DB adapter. The
# path-munging is the one bit of non-trivial logic that could break silently, so it
# gets a fast check here; the AR-backed routing is proven end-to-end in
# test/daemon_worker_db_test.rb (daemon suite, under the fixture app bundle).
class RailsWorkerDbTest < Minitest::Test
  def test_route_again_reconnects_the_declared_config_when_the_database_moved
    with_route_again(current: "test.sqlite3", stored: "test-0.sqlite3") do |calls, target|
      assert_equal [target], calls
      assert_equal "test-0.sqlite3", target.database
    end
  end

  def test_route_again_does_nothing_when_the_declared_config_is_current
    with_route_again(current: "test-0.sqlite3", stored: "test-0.sqlite3") do |calls, _target|
      assert_empty calls
    end
  end

  def test_route_again_replaces_an_inline_pool_that_names_the_worker_database
    with_route_again(current: "test-0.sqlite3", stored: "test-0.sqlite3", inline: true) do |calls, target|
      assert_equal [target], calls
      assert_equal "test-0.sqlite3", target.database
    end
  end

  def test_route_again_reconnects_the_config_from_the_first_route
    with_route_again(current: "extra.sqlite3", stored: "test-0.sqlite3", current_name: "extra") do |calls, target|
      assert_equal [target], calls
      assert_equal "test-0.sqlite3", target.database
    end
  end

  def with_route_again(current:, stored:, inline: false, routed_name: "primary", current_name: nil)
    db = Mutineer::RailsWorkerDb
    calls = []
    hash_config = Class.new do
      attr_accessor :database, :name

      def replica? = false

      def _database=(value)
        @database = value
      end
    end
    target = hash_config.new
    target.database = "base.sqlite3"
    target.name = routed_name
    configs = [target]
    current_config = if inline
                       Object.new.tap { |item| item.define_singleton_method(:database) { current } }
                     elsif current_name
                       extra = hash_config.new
                       extra.database = current
                       extra.name = current_name
                       configs << extra
                       extra
                     else
                       target.tap { |item| item.database = current }
                     end
    base = Class.new do
      define_singleton_method(:establish_connection) { |config| calls << config }
      define_singleton_method(:remove_connection) { nil }
      define_singleton_method(:connection_db_config) { current_config }
      define_singleton_method(:connection) do
        Object.new.tap { |conn| conn.define_singleton_method(:execute) { |_sql| 1 } }
      end
    end
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, Module.new)
    ActiveRecord.const_set(:Base, base)
    ActiveRecord.const_set(:DatabaseConfigurations, Module.new)
    ActiveRecord::DatabaseConfigurations.const_set(:HashConfig, hash_config)
    db.instance_variable_set(:@routed_config, { adapter: "sqlite3", database: stored })
    db.instance_variable_set(:@routed_config_name, routed_name)
    db.stub(:available?, true) do
      db.stub(:test_configs, configs) do
        db.stub(:primary_database_name, current_name || routed_name) { db.route_again }
      end
    end
    yield calls, target
  ensure
    db.instance_variable_set(:@routed_config, nil)
    db.instance_variable_set(:@routed_config_name, nil)
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  def test_worker_database_path_inserts_worker_before_extension
    assert_equal "storage/test-0.sqlite3",
                 Mutineer::RailsWorkerDb.worker_database_path("storage/test.sqlite3", 0)
    assert_equal "storage/test-3.sqlite3",
                 Mutineer::RailsWorkerDb.worker_database_path("storage/test.sqlite3", 3)
  end

  def test_worker_database_path_handles_a_bare_name
    assert_equal "mydb-1", Mutineer::RailsWorkerDb.worker_database_path("mydb", 1)
  end

  # The daemon loads this file on the app's Ruby. That Ruby may be older
  # than 3.4 and have no Prism. Requiring parser.rb raises LoadError, and
  # the daemon then runs parallel workers on one database (#346).
  def test_loads_when_prism_cannot_be_required
    lib = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      module Kernel
        alias_method :require_without_block, :require
        def require(path)
          raise LoadError, "prism blocked" if path == "prism"
          require_without_block(path)
        end
      end
      require "mutineer/rails_worker_db"
      puts Mutineer::RailsWorkerDb.name
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{lib}", "-e", script)
    assert_equal 0, status.exitstatus, err
    assert_equal "Mutineer::RailsWorkerDb", out.strip
  end

  # R10: the adapter must never touch AR unless the app loaded it. In the Rails-free
  # suite AR is absent, so `available?` must be a strict `false` (not nil) — the guard
  # every other method relies on.
  def test_available_reflects_active_record_presence
    expected = defined?(ActiveRecord::Base) ? true : false
    assert_equal expected, Mutineer::RailsWorkerDb.available?
  end

  # U10 seam: per_worker_config is adapter-general and pure (no AR), so the Postgres
  # worker-DB naming is proven ready here — the remaining U10 work is PG provisioning
  # (CREATE DATABASE), not the config shape.
  def test_per_worker_config_derives_sqlite_worker_database
    cfg = Mutineer::RailsWorkerDb.per_worker_config({ adapter: "sqlite3", database: "storage/test.sqlite3" }, 1)
    assert_equal "storage/test-1.sqlite3", cfg[:database]
    assert_equal "sqlite3", cfg[:adapter]
  end

  def test_per_worker_config_derives_postgres_worker_database
    cfg = Mutineer::RailsWorkerDb.per_worker_config({ "adapter" => "postgresql", "database" => "myapp_test" }, 2)
    assert_equal "myapp_test-mutineer-2", cfg[:database]
    assert_equal "postgresql", cfg[:adapter]
    assert_equal "myapp_test-mutineer-3",
                 Mutineer::RailsWorkerDb.postgres_worker_database("myapp_test", 3)
  end

  def test_long_multibyte_postgres_names_stop_on_a_character
    base = "é" * 30
    name = Mutineer::RailsWorkerDb.postgres_worker_database(base, 1)
    assert_operator name.bytesize, :<=, Mutineer::RailsWorkerDb::POSTGRES_NAME_LIMIT
    assert_equal Encoding::UTF_8, name.encoding
    assert_predicate name, :valid_encoding?
    assert_match(/\A(?:é)+-[0-9a-f]{8}-mutineer-1\z/, name)
    assert Mutineer::RailsWorkerDb.worker_database_name?(base, name)

    emoji = "😀" * 20
    wide = Mutineer::RailsWorkerDb.postgres_worker_database(emoji, 4)
    assert_operator wide.bytesize, :<=, Mutineer::RailsWorkerDb::POSTGRES_NAME_LIMIT
    assert_predicate wide, :valid_encoding?
    assert_match(/\A(?:😀)+-[0-9a-f]{8}-mutineer-4\z/, wide)
  end

  def test_long_postgres_names_stay_within_63_bytes_and_differ_by_slot
    base = "a" * 60
    one = Mutineer::RailsWorkerDb.postgres_worker_database(base, 1)
    two = Mutineer::RailsWorkerDb.postgres_worker_database(base, 2)
    assert_operator one.bytesize, :<=, 63
    assert_operator two.bytesize, :<=, 63
    refute_equal one, two

    shared = "b" * 50
    left = Mutineer::RailsWorkerDb.postgres_worker_database("#{shared}#{'c' * 10}", 1)
    right = Mutineer::RailsWorkerDb.postgres_worker_database("#{shared}#{'d' * 10}", 1)
    refute_equal left, right
    assert_operator left.bytesize, :<=, 63
    assert_operator right.bytesize, :<=, 63
  end

  def test_owned_database_matches_the_exact_worker_name_only
    assert Mutineer::RailsWorkerDb.owned_database?("myapp_test", "myapp_test-mutineer-1", slots: 4)
    # "_" is not a wildcard here. A SQL LIKE against myXappXtest would lie.
    refute Mutineer::RailsWorkerDb.owned_database?("myXappXtest", "my_app_test-mutineer-1", slots: 4)
  end

  def test_mysql2_and_trilogy_use_mysql_worker_names
    %w[mysql2 trilogy].each do |adapter|
      cfg = Mutineer::RailsWorkerDb.per_worker_config({ adapter: adapter, database: "app_test" }, 4)
      assert_equal "app_test-mutineer-4", cfg[:database]
      assert_equal adapter, cfg[:adapter]
      assert_equal "app_test-mutineer-4", Mutineer::RailsWorkerDb.mysql_worker_database("app_test", 4)
    end
  end

  def test_long_mysql_names_stay_within_64_bytes_and_differ_by_slot
    base = "a" * 70
    one = Mutineer::RailsWorkerDb.mysql_worker_database(base, 1)
    two = Mutineer::RailsWorkerDb.mysql_worker_database(base, 2)
    assert_operator one.bytesize, :<=, 64
    assert_operator two.bytesize, :<=, 64
    refute_equal one, two

    shared = "b" * 60
    left = Mutineer::RailsWorkerDb.mysql_worker_database("#{shared}#{'c' * 20}", 1)
    right = Mutineer::RailsWorkerDb.mysql_worker_database("#{shared}#{'d' * 20}", 1)
    refute_equal left, right
    assert Mutineer::RailsWorkerDb.owned_database?(base, one, slots: 2, limit: Mutineer::RailsWorkerDb::MYSQL_NAME_LIMIT)
    refute Mutineer::RailsWorkerDb.owned_database?(base, one, slots: 2)
  end

  def test_mysql_lock_names_stay_within_64_characters
    names = Mutineer::RailsWorkerDb.mysql_lock_names("x" * 200)
    assert_equal Mutineer::RailsWorkerDb::MYSQL_LOCK_SLOTS, names.size
    names.each { |name| assert_operator name.length, :<=, 64 }
    refute_equal names.first, names.last
  end

  def test_recreate_refuses_a_name_outside_the_worker_pattern
    conn = Object.new
    conn.define_singleton_method(:exec) { |*| flunk "must not touch a database outside the worker pattern" }
    conn.define_singleton_method(:escape_literal) { |*| flunk "must not touch a database outside the worker pattern" }
    ["analytics", "myapp_test", "postgres", "template0", "other_app-mutineer-0"].each do |name|
      error = assert_raises(RuntimeError) do
        Mutineer::RailsWorkerDb.recreate_from_template(conn, name, "myapp_test")
      end
      assert_match(/\Arefusing to drop #{Regexp.escape(name)}\z/, error.message)
    end
  end

  def test_mysql_recreate_refuses_a_name_outside_the_worker_pattern
    conn = Object.new
    conn.define_singleton_method(:query) { |*| flunk "must not touch a database outside the worker pattern" }
    ["analytics", "myapp_test", "mysql", "other_app-mutineer-0"].each do |name|
      error = assert_raises(RuntimeError) do
        Mutineer::RailsWorkerDb.recreate_mysql_database(conn, name, "myapp_test")
      end
      assert_match(/\Arefusing to drop #{Regexp.escape(name)}\z/, error.message)
    end
  end

  def test_recreate_drops_only_the_canonical_worker_name
    calls = []
    conn = Object.new
    conn.define_singleton_method(:escape_literal) { |value| "'#{value}'" }
    conn.define_singleton_method(:exec) { |sql| calls << sql }
    name = Mutineer::RailsWorkerDb.postgres_worker_database("myapp_test", 0)

    Mutineer::RailsWorkerDb.recreate_from_template(conn, name, "myapp_test")

    assert_equal 3, calls.size
    assert_includes calls[1], "DROP DATABASE IF EXISTS \"myapp_test-mutineer-0\""
    refute_includes calls.join("\n"), "DROP DATABASE IF EXISTS \"myapp_test\""
    refute_includes calls.join("\n"), "DROP DATABASE IF EXISTS \"postgres\""
  end

  def test_maintenance_options_keep_service_and_target_postgres
    opts = Mutineer::RailsWorkerDb.maintenance_connection_options(
      "adapter" => "postgresql",
      "service" => "ci_pg",
      "database" => "myapp_test",
      "username" => "app",
      "password" => "secret",
      "schema_search_path" => "public",
      "variables" => { "statement_timeout" => "5s" }
    )
    assert_equal "postgres", opts[:dbname]
    assert_equal "ci_pg", opts[:service]
    assert_equal "app", opts[:user]
    assert_equal "secret", opts[:password]
    refute opts.key?(:database)
    refute opts.key?(:schema_search_path)
    refute opts.key?(:variables)
    refute opts.key?(:adapter)
  end

  def test_maintenance_options_read_a_database_url
    opts = Mutineer::RailsWorkerDb.maintenance_connection_options(
      url: "postgres://app:p%40ss+word@db.internal:5433/myapp_test?sslmode=require",
      host: "override.internal",
      service: "ci_pg"
    )
    assert_equal "postgres", opts[:dbname]
    assert_equal "override.internal", opts[:host]
    assert_equal 5433, opts[:port]
    assert_equal "app", opts[:user]
    assert_equal "p@ss+word", opts[:password]
    assert_equal "require", opts[:sslmode]
    assert_equal "ci_pg", opts[:service]
    refute_includes opts.values, "myapp_test"
  end

  def test_a_malformed_database_url_does_not_print_its_password
    error = assert_raises(RuntimeError) do
      Mutineer::RailsWorkerDb.options_from_database_url("postgres://u:s3cret@ho st/db")
    end
    # Callers re-raise a "could not provision" error unchanged, so the prefix stays.
    assert_match(/\Acould not provision: the database URL is not valid/, error.message)
    # full_message also prints the cause chain, where the parser's error repeats the URL.
    refute_includes error.full_message, "s3cret"
  end

  def test_per_worker_config_reads_the_database_from_a_url
    cfg = Mutineer::RailsWorkerDb.per_worker_config(
      { adapter: "postgresql", url: "postgres://db.internal/myapp_test" }, 1
    )
    assert_equal "myapp_test-mutineer-1", cfg[:database]
    assert_equal "postgresql", cfg[:adapter]
  end

  def test_a_service_without_a_database_name_is_an_explicit_error
    config = { adapter: "postgresql", service: "ci_pg" }
    error = assert_raises(RuntimeError) do
      Mutineer::RailsWorkerDb.source_database_name!(config)
    end
    assert_match(/test database name is missing/, error.message)

    Mutineer::RailsWorkerDb.stub(:current_config_hash, config) do
      raised = assert_raises(RuntimeError) { Mutineer::RailsWorkerDb.provision_postgres(1) }
      assert_match(/test database name is missing/, raised.message)
      refute_match(/pg client/, raised.message)
    end
  end

  def test_provision_uses_the_url_host_without_a_live_server
    seen = {}
    config = { adapter: "postgresql", url: "postgres://app:secret@db.internal:5433/myapp_test" }
    opener = lambda do |hash, base|
      seen[:base] = base
      seen[:opts] = Mutineer::RailsWorkerDb.maintenance_connection_options(hash)
      raise "stop before the server"
    end
    Mutineer::RailsWorkerDb.stub(:current_config_hash, config) do
      Mutineer::RailsWorkerDb.stub(:open_maintenance_connection, opener) do
        error = assert_raises(RuntimeError) { Mutineer::RailsWorkerDb.provision_postgres(1) }
        assert_equal "stop before the server", error.message
      end
    end
    assert_equal "myapp_test", seen[:base]
    assert_equal "db.internal", seen[:opts][:host]
    assert_equal 5433, seen[:opts][:port]
    assert_equal "postgres", seen[:opts][:dbname]
    assert_equal "app", seen[:opts][:user]
  end

  def test_open_maintenance_connection_forwards_service_to_the_client
    connection = Class.new do
      class << self
        attr_accessor :opened

        def open(opts)
          self.opened = opts
          :conn
        end
      end
    end
    pg = Module.new
    pg.const_set(:Connection, connection)
    Object.const_set(:PG, pg)
    result = Mutineer::RailsWorkerDb.open_maintenance_connection(
      { service: "ci_pg", database: "myapp_test", username: "app" },
      "myapp_test"
    )
    assert_equal :conn, result
    assert_equal "postgres", connection.opened[:dbname]
    assert_equal "ci_pg", connection.opened[:service]
    assert_equal "app", connection.opened[:user]
  ensure
    Object.send(:remove_const, :PG) if Object.const_defined?(:PG)
  end

  def test_old_mysql_adapter_is_not_provisioned_here
    error = assert_raises(NotImplementedError) do
      Mutineer::RailsWorkerDb.per_worker_config({ adapter: "mysql", database: "app_test" }, 0)
    end
    refute_includes error.message, "Postgres per-worker provisioning is not yet supported"
  end

  def test_per_worker_config_rejects_memory_database
    assert_raises(NotImplementedError) do
      Mutineer::RailsWorkerDb.per_worker_config({ adapter: "sqlite3", database: ":memory:" }, 0)
    end
  end

  # 20-D2: provision refuses a SQLite primary that is not a file before the
  # lock and before coverage. A refusal in the first mutant fork would be too
  # late for the in-process fallback of a default daemon.
  # 1.x took no lock for these and failed later, in the first mutant fork.
  def test_provision_refuses_an_in_memory_sqlite_database
    db = Mutineer::RailsWorkerDb
    [":memory:", "", "file::memory:?cache=shared", "file:memdb1?mode=memory&cache=shared"].each do |name|
      error = with_sqlite_provision(sqlite_db_config(name)) do
        assert_raises(NotImplementedError) { db.provision(2) }
      end
      assert_equal "worker-DB isolation needs a file or named database (got #{name.inspect}).", error.message
      assert_nil db.instance_variable_get(:@sqlite_lock_file), name
    end
  end

  def test_provision_accepts_a_sqlite_file_database
    Dir.mktmpdir do |dir|
      config = sqlite_db_config(File.join(dir, "test.sqlite3"))
      assert_nil(with_sqlite_provision(config) { Mutineer::RailsWorkerDb.provision(2) })
    end
  end

  # A role that may not create databases gets the one grant that brings the
  # parallel workers back, naming the role and the database (#245).
  def test_a_create_permission_failure_names_the_grant
    db = Mutineer::RailsWorkerDb
    pg = db.stub(:current_config_hash, { adapter: "postgresql", username: "app_ci" }) do
      db.provision_failure("app_test", "app_test-mutineer-0", "ERROR:  permission denied to create database")
    end
    assert_includes pg, 'ALTER ROLE "app_ci" CREATEDB;'
    assert_includes pg, "own copy of app_test"
    my = db.stub(:current_config_hash, { adapter: "mysql2", username: "app_ci" }) do
      db.provision_failure("app_test", "app_test-mutineer-0", "Access denied for user 'app_ci'@'%' to database 'app_test-mutineer-0'")
    end
    assert_includes my, "GRANT ALL PRIVILEGES ON `app_test-mutineer-%`.* TO `app_ci`@`%`;"
    refute_includes db.provision_failure("a", "a-mutineer-0", "disk full"), "GRANT"
    quoted = db.stub(:current_config_hash, { adapter: "mysql2", username: "ops\\'ci" }) do
      db.provision_failure("db`x", "db`x-mutineer-0", "Access denied for user")
    end
    assert_includes quoted, "GRANT ALL PRIVILEGES ON `db``x-mutineer-%`.* TO `ops\\'ci`@`%`;"
  end

  # A held lock is re-raised by its class, whatever its text says, so the
  # PostgreSQL and MySQL rescues never wrap it into a refusal.
  def test_provision_wrapped_matches_a_run_lock_by_class
    assert Mutineer::RailsWorkerDb.provision_wrapped?(Mutineer::RailsWorkerDb::RunLocked.new("reworded"))
    refute Mutineer::RailsWorkerDb.provision_wrapped?(RuntimeError.new("reworded"))
  end

  # 20-D2 KTD4: the PostgreSQL copy code wraps every StandardError in a plain
  # RuntimeError. A defect inside it (NoMethodError) must still be kind
  # "error", so it stops the run and never starts the in-process fallback.
  # A server refusal keeps kind "refused".
  def test_a_defect_inside_the_copy_code_is_not_a_refusal
    require "mutineer/daemon_server"
    defect = Object.new
    def defect.escape_literal(text) = "'#{text}'"
    def defect.exec(_sql) = nil.no_such_method
    refusal = Object.new
    def refusal.escape_literal(text) = "'#{text}'"
    def refusal.exec(_sql) = raise(StandardError, "permission denied to create database")

    kinds = [defect, refusal].map do |conn|
      error = assert_raises(RuntimeError) do
        Mutineer::RailsWorkerDb.recreate_from_template(conn, "app_test-mutineer-0", "app_test")
      end
      assert_match(/\Acould not provision app_test-mutineer-0 from app_test/, error.message)
      Mutineer::DaemonServer.send(:failure_kind, error)
    end
    assert_equal %w[error refused], kinds
  end

  # #222: a seeded worker reloads schema.rb only when its version differs.
  def test_schema_file_version_reads_the_declared_version
    assert_equal 20_240_102_030_405,
                 Mutineer::RailsWorkerDb.schema_file_version("ActiveRecord::Schema[7.1].define(version: 2024_01_02_030405) do")
    assert_equal 1, Mutineer::RailsWorkerDb.schema_file_version("ActiveRecord::Schema.define(version: 1) do")
    assert_nil Mutineer::RailsWorkerDb.schema_file_version("ActiveRecord::Schema.define do")
  end

  # #317: a SQLite worker loads the schema file the app's config names, not a
  # fixed db/schema.rb. Runs in a temp app root with a stubbed ActiveRecord.
  # SQLite and MySQL workers share this lookup, so both honour the same settings.
  def test_schema_format_for_prefers_the_config_and_reads_strings
    with_schema_config(dump: nil, global: "ruby") do
      assert_equal :ruby, Mutineer::RailsWorkerDb.schema_format_for(Object.new),
                   "a config without schema_format (Rails < 8.1) uses the app-wide setting, as a symbol"
    end
    with_schema_config(dump: nil) do
      config = Object.new
      config.define_singleton_method(:schema_format) { "sql" }
      assert_equal :sql, Mutineer::RailsWorkerDb.schema_format_for(config),
                   "the database's own schema_format wins over the app-wide :ruby"
    end
  end

  def test_ruby_schema_path_follows_the_configured_file
    in_app_root do |root|
      File.write("db/schema.rb", "# MySQL schema SQLite cannot load\n")
      File.write("db/schema_sqlite.rb", "\n")
      with_schema_config(dump: File.join(root, "db/schema_sqlite.rb")) do |asked|
        assert_equal File.join(root, "db/schema_sqlite.rb"), Mutineer::RailsWorkerDb.ruby_schema_path
        assert_equal [:ruby], asked, "Rails resolves the Ruby-format file"
      end
      with_schema_config(dump: "db/schema_sqlite.rb") do
        assert_equal File.join(root, "db/schema_sqlite.rb"), Mutineer::RailsWorkerDb.ruby_schema_path,
                     "a relative SCHEMA value is expanded, so `load` never searches $LOAD_PATH"
      end
    end
  end

  def test_ruby_schema_path_is_nil_when_no_ruby_schema_file_applies
    in_app_root do |root|
      File.write("db/schema.rb", "\n")
      with_schema_config(dump: nil) do
        assert_nil Mutineer::RailsWorkerDb.ruby_schema_path, "schema_dump: false loads no schema"
      end
      with_schema_config(dump: File.join(root, "db/missing.rb")) do
        assert_nil Mutineer::RailsWorkerDb.ruby_schema_path, "a named file that does not exist loads nothing"
      end
      with_schema_config(global: :sql, dump: File.join(root, "db/schema.rb")) do |asked|
        assert_nil Mutineer::RailsWorkerDb.ruby_schema_path, "structure.sql apps keep the copy, even beside a schema.rb"
        assert_empty asked
      end
      with_schema_config(global: :ruby, per_config: :sql, dump: File.join(root, "db/schema.rb")) do
        assert_nil Mutineer::RailsWorkerDb.ruby_schema_path, "a per-database schema_format (Rails 8.1) wins"
      end
      with_schema_config(global: :sql, per_config: :ruby, dump: File.join(root, "db/schema.rb")) do
        assert_equal File.join(root, "db/schema.rb"), Mutineer::RailsWorkerDb.ruby_schema_path
      end
    end
  end

  def test_ruby_schema_path_accepts_a_global_string_format
    in_app_root do |root|
      File.write("db/schema_sqlite.rb", "\n")
      with_schema_config(global: "ruby", dump: "db/schema_sqlite.rb") do |asked|
        assert_equal File.join(root, "db/schema_sqlite.rb"), Mutineer::RailsWorkerDb.ruby_schema_path
        assert_equal [:ruby], asked, "Rails receives the normalized Ruby format"
      end
    end
  end

  def test_ruby_schema_path_accepts_a_per_database_string_format
    in_app_root do |root|
      File.write("db/schema_sqlite.rb", "\n")
      with_schema_config(global: :sql, per_config: "ruby", dump: "db/schema_sqlite.rb") do |asked|
        assert_equal File.join(root, "db/schema_sqlite.rb"), Mutineer::RailsWorkerDb.ruby_schema_path
        assert_equal [:ruby], asked, "the per-database string format wins and is normalized"
      end
    end
  end

  def test_ruby_schema_path_excludes_string_sql_formats
    in_app_root do
      File.write("db/schema.rb", "\n")
      [{ global: "sql" }, { global: :ruby, per_config: "sql" }].each do |formats|
        with_schema_config(**formats, dump: "db/schema.rb") do |asked|
          assert_nil Mutineer::RailsWorkerDb.ruby_schema_path
          assert_empty asked, "SQL formats do not ask Rails for a Ruby schema"
        end
      end
    end
  end

  # Yields the real path of a temp app root with a db/ folder, as the cwd.
  def in_app_root(&block)
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("db")
        block.call(Dir.pwd)
      end
    end
  end

  # Stub the ActiveRecord surface {RailsWorkerDb.ruby_schema_path} reads.
  # `dump` is what Rails' schema_dump_path returns.
  # Yields the formats it was asked for.
  def with_schema_config(dump:, global: :ruby, per_config: nil)
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    asked = []
    db_config = Object.new
    db_config.define_singleton_method(:schema_format) { per_config } if per_config
    base = Module.new
    base.define_singleton_method(:connection_db_config) { db_config }
    tasks = Module.new
    tasks.define_singleton_method(:schema_dump_path) do |config, format|
      raise "wrong db config" unless config.equal?(db_config)

      asked << format
      dump
    end
    active_record = Module.new
    active_record.define_singleton_method(:schema_format) { global }
    active_record.const_set(:Base, base)
    active_record.const_set(:Tasks, Module.new)
    active_record::Tasks.const_set(:DatabaseTasks, tasks)
    Object.const_set(:ActiveRecord, active_record)
    yield asked
  ensure
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  def teardown
    db = Mutineer::RailsWorkerDb
    file = db.instance_variable_get(:@sqlite_lock_file)
    file.close if file && !file.closed?
    db.instance_variable_set(:@sqlite_lock_file, nil)
    db.instance_variable_get(:@sqlite_database_locks)&.each_value { |lock| lock.close unless lock.closed? }
    db.instance_variable_set(:@sqlite_database_locks, nil)
    db.forget_mysql_base_config
    db.instance_variable_set(:@mysql_held_locks, nil)
    db.instance_variable_set(:@lock_connection, nil)
    db.instance_variable_set(:@routing, nil)
  end

  # A server that requires TLS refuses a maintenance session without it.
  def test_mysql_client_options_keep_tls_and_timeout_keys
    opts = Mutineer::RailsWorkerDb.mysql_client_options(
      adapter: "mysql2", host: "db", database: "app_test", pool: 5, variables: { sql_mode: "" },
      ssl_mode: "verify_identity", sslca: "/ca.pem", sslcert: "/c.pem", sslkey: "/k.pem", connect_timeout: 5
    )
    assert_equal "verify_identity", opts[:ssl_mode]
    assert_equal ["/ca.pem", "/c.pem", "/k.pem"], opts.values_at(:sslca, :sslcert, :sslkey)
    assert_equal 5, opts[:connect_timeout]
    refute opts.key?(:database)
    refute opts.key?(:pool)
    refute opts.key?(:variables)

    trilogy = Mutineer::RailsWorkerDb.mysql_client_options(ssl: true, ssl_ca: "/ca.pem", tls_min_version: 3)
    assert_equal [true, "/ca.pem", 3], trilogy.values_at(:ssl, :ssl_ca, :tls_min_version)
  end

  def test_mysql_client_options_use_a_custom_socket_instead_of_host
    opts = Mutineer::RailsWorkerDb.mysql_client_options(
      adapter: "trilogy", host: "127.0.0.1", port: 3306, socket: "/run/app/mysql.sock",
      username: "app", password: "secret", database: "app_test"
    )
    assert_equal "/run/app/mysql.sock", opts[:socket]
    assert_nil opts[:host]
    assert_nil opts[:port]
    refute opts.key?(:database)
    assert_equal "app", opts[:username]
    assert_equal "secret", opts[:password]

    host_only = Mutineer::RailsWorkerDb.mysql_client_options(host: "db.internal", port: "3306")
    assert_equal "db.internal", host_only[:host]
    assert_equal 3306, host_only[:port]
    refute host_only.key?(:socket)
  end

  def test_trilogy_client_gets_the_socket_and_no_database
    fake = Class.new do
      attr_reader :options

      def initialize(options)
        @options = options
      end
    end
    had = Object.const_defined?(:Trilogy)
    previous = Object.const_get(:Trilogy) if had
    Object.send(:remove_const, :Trilogy) if had
    Object.const_set(:Trilogy, fake)

    conn = Mutineer::RailsWorkerDb.open_mysql_connection(
      { adapter: "trilogy", socket: "/tmp/mysql.sock", username: "app", database: "app_test" },
      "app_test"
    )
    assert_equal "/tmp/mysql.sock", conn.options[:socket]
    refute conn.options.key?(:database)
    refute conn.options.key?(:host)
  ensure
    Object.send(:remove_const, :Trilogy) if Object.const_defined?(:Trilogy)
    Object.const_set(:Trilogy, previous) if had
  end

  def test_remembered_mysql_base_is_not_nested_for_a_later_fork
    slot = Mutineer::RailsWorkerDb.per_worker_config({ adapter: "trilogy", database: "app_test" }, 0)
    assert_equal "app_test-mutineer-0-mutineer-0",
                 Mutineer::RailsWorkerDb.per_worker_config(slot, 0)[:database]

    Mutineer::RailsWorkerDb.remember_mysql_base_config(
      adapter: "trilogy", database: "app_test", socket: "/tmp/mysql.sock"
    )
    cfg = Mutineer::RailsWorkerDb.worker_db_config(0)
    assert_equal "app_test-mutineer-0", cfg[:database]
    assert_equal "/tmp/mysql.sock", cfg[:socket]
    assert_equal "trilogy", cfg[:adapter]
  end

  def test_provision_mysql_remembers_the_base_before_the_client_opens
    base = { adapter: "trilogy", database: "app_test", socket: "/tmp/mysql.sock" }
    db = Mutineer::RailsWorkerDb
    db.stub(:routing_config_hash, base) do
      db.stub(:open_mysql_connection, ->(*) { raise "stop after remember" }) do
        error = assert_raises(RuntimeError) { db.provision_mysql(1) }
        assert_equal "stop after remember", error.message
      end
    end
    cfg = db.worker_db_config(0)
    assert_equal "app_test-mutineer-0", cfg[:database]
    assert_equal "/tmp/mysql.sock", cfg[:socket]
  end

  def test_mysql_version_support_accepts_mysql_8
    %w[8.0.36 8.0.36-0ubuntu0.22.04.1 8.4.0].each do |version|
      assert_equal :supported, Mutineer::RailsWorkerDb.mysql_version_support(version), version
    end
  end

  def test_mysql_version_support_refuses_mysql_before_8
    %w[5.7.44 5.7.44-log 5.6.51].each do |version|
      assert_equal :not_supported, Mutineer::RailsWorkerDb.mysql_version_support(version), version
    end
  end

  # MariaDB reports 10.x or 11.x, and some builds prefix 5.5.5-, so the name check runs first.
  def test_mysql_version_support_marks_mariadb_and_mysql_9_not_tested
    %w[10.11.6-MariaDB 11.4.2-MariaDB-log 5.5.5-10.6.12-MariaDB 9.1.0].each do |version|
      assert_equal :not_tested, Mutineer::RailsWorkerDb.mysql_version_support(version), version
    end
  end

  def test_mysql_version_support_marks_an_unreadable_version
    [nil, "", "unknown"].each do |version|
      assert_equal :unreadable, Mutineer::RailsWorkerDb.mysql_version_support(version), version.inspect
    end
  end

  def test_provision_mysql_refuses_mysql_5_7_before_it_takes_a_lock
    conn = VersionMysql.new("5.7.44")
    error = provision_mysql_against(conn)
    assert_equal "could not provision app_test: MySQL 5.7.44 is not supported. " \
                 "The daemon needs MySQL 8.0 or later. Pass --no-daemon (or daemon: false) to stay serial.",
                 error.message
    assert conn.closed?
    assert(conn.queries.none? { |sql| sql.match?(/GET_LOCK|DROP DATABASE|CREATE DATABASE/) })
  end

  def test_provision_mysql_warns_once_on_mariadb
    error = nil
    _out, err = capture_io { error = provision_mysql_against(VersionMysql.new("10.11.6-MariaDB")) }
    assert_equal "another Mutineer run is using app_test", error.message
    assert_equal 1, err.scan("server version 10.11.6-MariaDB is not tested with the daemon").size
  end

  def test_provision_mysql_warns_when_the_version_query_fails
    error = nil
    _out, err = capture_io { error = provision_mysql_against(VersionMysql.new(RuntimeError.new("boom"))) }
    assert_equal "another Mutineer run is using app_test", error.message
    assert_equal 1, err.scan("could not read the MySQL server version (got an error: RuntimeError: boom)").size
  end

  def test_provision_mysql_hides_a_password_in_the_version_query_error
    failure = RuntimeError.new("bad url mysql2://app:s3cret@db/app_test")
    _out, err = capture_io { provision_mysql_against(VersionMysql.new(failure)) }
    assert_includes err, "mysql2://app:[REDACTED]@db/app_test"
    refute_includes err, "s3cret"
  end

  def test_provision_mysql_hides_the_configured_password_in_the_version_query_error
    failure = RuntimeError.new("Access denied (password: s3cret)")
    _out, err = capture_io { provision_mysql_against(VersionMysql.new(failure), password: "s3cret") }
    assert_includes err, "(password: [REDACTED])"
    refute_includes err, "s3cret"
  end

  def test_provision_mysql_hides_a_short_configured_password_only_as_a_word
    failure = RuntimeError.new("Access denied for app (using a)")
    _out, err = capture_io { provision_mysql_against(VersionMysql.new(failure), password: "a") }
    assert_includes err, "Access denied for app (using [REDACTED])"
  end

  def test_provision_mysql_hides_a_password_in_the_server_version
    _out, err = capture_io { provision_mysql_against(VersionMysql.new("10.11.6-MariaDB mysql2://app:s3cret@db")) }
    assert_includes err, "mysql2://app:[REDACTED]@db"
    refute_includes err, "s3cret"
  end

  def test_provision_mysql_accepts_mysql_8_without_a_warning
    error = nil
    _out, err = capture_io { error = provision_mysql_against(VersionMysql.new("8.0.36")) }
    assert_equal "another Mutineer run is using app_test", error.message
    assert_empty err
  end

  # Run provision_mysql(1) against `conn` and return the RuntimeError it raises.
  def provision_mysql_against(conn, password: nil)
    db = Mutineer::RailsWorkerDb
    db.stub(:routing_config_hash, { adapter: "trilogy", database: "app_test", password: password }.compact) do
      db.stub(:open_mysql_connection, conn) do
        assert_raises(RuntimeError) { db.provision_mysql(1) }
      end
    end
  end

  def test_load_mysql_schema_restores_the_base_connection
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    calls = []
    base = Class.new do
      define_singleton_method(:establish_connection) { |config| calls << config[:database] }
      define_singleton_method(:schema_format) { :ruby }
    end
    tasks = Module.new do
      define_singleton_method(:schema_dump_path) { |_config, _format| "/missing/schema.rb" }
    end
    hash_config = Class.new do
      def initialize(*)
      end
    end
    active_record = Module.new
    active_record.const_set(:Base, base)
    active_record.const_set(:Tasks, Module.new)
    active_record::Tasks.const_set(:DatabaseTasks, tasks)
    active_record.const_set(:DatabaseConfigurations, Module.new)
    active_record::DatabaseConfigurations.const_set(:HashConfig, hash_config)
    Object.const_set(:ActiveRecord, active_record)

    Mutineer::RailsWorkerDb.load_mysql_schema(
      { adapter: "trilogy", database: "app_test" }, "app_test-mutineer-0", "app_test"
    )
    assert_equal %w[app_test-mutineer-0 app_test], calls
  ensure
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  # The tool counts these names; the primary is the config each worker copies.
  # Hidden configs count, replicas do not.
  def test_database_names_lists_the_test_configs_and_the_primary
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    config = Struct.new(:name, :replica) do
      def replica? = replica
    end
    # `legacy` stands for a `database_tasks: false` config: Rails hides it
    # unless include_hidden is set, and workers would still share it.
    all = [config.new("primary"), config.new("primary_replica", true), config.new("cable"), config.new("legacy")]
    configs = Object.new
    configs.define_singleton_method(:configs_for) do |env_name:, include_hidden: false|
      include_hidden ? all : all.first(1) + all[2, 1]
    end
    base = Class.new
    base.define_singleton_method(:configurations) { configs }
    base.define_singleton_method(:connection_db_config) { config.new("primary") }
    Object.const_set(:ActiveRecord, Module.new.tap { |m| m.const_set(:Base, base) })

    db = Mutineer::RailsWorkerDb
    db.stub(:current_adapter, "postgresql") do
      db.stub(:routing_config_hash, {}) do
        db.stub(:declared_primary_config, Object.new) do
          assert_equal({ "names" => %w[primary cable legacy], "primary" => "primary", "copied" => %w[primary],
                         "hash_route" => false }, db.database_names)
        end
      end
    end
  ensure
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  # On SQLite each worker copies every file database. An in-memory one is not
  # copied, so it still counts toward the one-worker limit.
  def test_database_names_on_sqlite_copies_every_file_database
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    config = Struct.new(:name, :adapter, :database, :replica) do
      def replica? = replica
    end
    all = [config.new("primary", "sqlite3", "storage/test.sqlite3"),
           config.new("primary_replica", "sqlite3", "storage/test.sqlite3", true),
           config.new("cable", "sqlite3", "storage/cable.sqlite3"),
           config.new("scratch", "sqlite3", ":memory:")]
    configs = Object.new
    configs.define_singleton_method(:configs_for) { |env_name:, include_hidden: false| all }
    base = Class.new
    base.define_singleton_method(:configurations) { configs }
    base.define_singleton_method(:connection_db_config) { all.first }
    version = Gem::Version.new("7.1.0")
    ar = Module.new.tap { |m| m.const_set(:Base, base) }
    ar.define_singleton_method(:version) { version }
    Object.const_set(:ActiveRecord, ar)

    db = Mutineer::RailsWorkerDb
    db.stub(:current_adapter, "sqlite3") do
      db.stub(:routing_config_hash, {}) do
        db.stub(:declared_primary_config, Object.new) do
          assert_equal({ "names" => %w[primary cable scratch], "primary" => "primary", "copied" => %w[primary cable],
                         "hash_route" => false }, db.database_names)
          # Rails 7.0 keeps the conservative one-worker policy.
          version = Gem::Version.new("7.0.8")
          assert_equal %w[primary], db.database_names["copied"]
        end
      end
    end
  ensure
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  # A SQLite DatabaseConfig stand-in: `_database=` rewrites it, as Rails' does.
  SqliteConfig = Struct.new(:name, :database, :adapter) do
    def _database=(value)
      self.database = value
    end
  end

  # Every SQLite file config moves to the worker's file. A replica on the
  # primary's file shares its copy. A shared config, and an in-memory or
  # non-SQLite one, keep their database.
  def test_route_sqlite_configs_rewrites_each_file_config_but_shared_ones
    db = Mutineer::RailsWorkerDb
    configs = [SqliteConfig.new("primary", "/app/test.sqlite3", "sqlite3"),
               SqliteConfig.new("primary_replica", "/app/test.sqlite3", "sqlite3"),
               SqliteConfig.new("cable", "/app/cable.sqlite3", "sqlite3"),
               SqliteConfig.new("queue", "/app/queue.sqlite3", "sqlite3"),
               SqliteConfig.new("scratch", ":memory:", "sqlite3"),
               SqliteConfig.new("legacy", "legacy_test", "postgresql")]
    routed = kept = nil
    db.stub(:test_configs, configs) { routed, kept = db.route_sqlite_configs(3, seed: false, shared: %w[queue]) }

    assert_equal %w[/app/test-3.sqlite3 /app/test-3.sqlite3 /app/cable-3.sqlite3 /app/queue.sqlite3 :memory: legacy_test],
                 configs.map(&:database)
    assert_equal %w[/app/test-3.sqlite3 /app/cable-3.sqlite3], routed
    assert_equal %w[/app/queue.sqlite3], kept
  end

  # A shared config on the primary's file never stops the primary's copy.
  def test_route_sqlite_configs_always_copies_the_primary_file
    db = Mutineer::RailsWorkerDb
    configs = [SqliteConfig.new("queue", "/app/queue.sqlite3", "sqlite3"),
               SqliteConfig.new("primary", "/app/test.sqlite3", "sqlite3"),
               SqliteConfig.new("cable", "/app/test.sqlite3", "sqlite3")]
    kept = nil
    db.stub(:test_configs, configs) do
      _routed, kept = db.route_sqlite_configs(0, seed: false, shared: %w[queue cable], primary: "/app/test.sqlite3")
    end
    assert_equal %w[/app/queue.sqlite3], kept
    assert_equal %w[/app/queue.sqlite3 /app/test-0.sqlite3 /app/test-0.sqlite3], configs.map(&:database)
  end

  # Rails 7.0 cannot load each extra schema through DatabaseTasks. It copies
  # the primary group and leaves independent files on their serial base paths.
  def test_route_sqlite_configs_can_copy_only_the_primary_file_group
    db = Mutineer::RailsWorkerDb
    configs = [SqliteConfig.new("primary", "/app/test.sqlite3", "sqlite3"),
               SqliteConfig.new("alias", "/app/test.sqlite3", "sqlite3"),
               SqliteConfig.new("extra", "/app/extra.sqlite3", "sqlite3")]
    seeds = []
    routed = kept = nil
    db.stub(:test_configs, configs) do
      db.stub(:seed_worker_file, ->(*paths) { seeds << paths }) do
        routed, kept = db.route_sqlite_configs(0, seed: true, shared: [], primary: "/app/test.sqlite3", copy_all: false)
      end
    end
    assert_equal [["/app/test.sqlite3", "/app/test-0.sqlite3"]], seeds
    assert_equal %w[/app/test-0.sqlite3], routed
    assert_equal %w[/app/extra.sqlite3], kept
    assert_equal %w[/app/test-0.sqlite3 /app/test-0.sqlite3 /app/extra.sqlite3], configs.map(&:database)
  end

  # Symlinks and hard links to one file share a copy or one shared base path.
  def test_route_sqlite_configs_groups_physical_file_aliases
    Dir.mktmpdir do |dir|
      primary = File.join(dir, "test.sqlite3")
      replica = File.join(dir, "replica.sqlite3")
      queue = File.join(dir, "queue.sqlite3")
      queue_alias = File.join(dir, "queue-alias.sqlite3")
      File.write(primary, "primary")
      File.symlink(primary, replica)
      File.write(queue, "queue")
      File.link(queue, queue_alias)
      configs = [SqliteConfig.new("primary", primary, "sqlite3"),
                 SqliteConfig.new("replica", replica, "sqlite3"),
                 SqliteConfig.new("queue", queue, "sqlite3"),
                 SqliteConfig.new("queue_alias", queue_alias, "sqlite3")]
      db = Mutineer::RailsWorkerDb
      routed, kept = db.stub(:test_configs, configs) do
        db.route_sqlite_configs(2, seed: false, shared: %w[queue], primary: primary)
      end
      worker = File.join(dir, "test-2.sqlite3")
      assert_equal [worker], routed
      assert_equal [queue], kept
      assert_equal [worker, worker, queue, queue], configs.map(&:database)
    end
  end

  # A worker file that is another config's base file would overwrite (or
  # delete) that database, so routing refuses it.
  def test_route_sqlite_configs_refuses_a_worker_file_that_is_another_base
    db = Mutineer::RailsWorkerDb
    configs = [SqliteConfig.new("primary", "/app/test.sqlite3", "sqlite3"),
               SqliteConfig.new("other", "/app/test-0.sqlite3", "sqlite3")]
    error = db.stub(:test_configs, configs) do
      assert_raises(RuntimeError) { db.route_sqlite_configs(0, seed: false, shared: []) }
    end
    assert_includes error.message, "worker file /app/test-0.sqlite3 is also the base file of a test database"
  end

  # The same collision must be rejected before either database is created.
  def test_route_sqlite_configs_refuses_aliased_paths_before_the_files_exist
    Dir.mktmpdir do |dir|
      real = File.join(dir, "real")
      linked = File.join(dir, "linked")
      Dir.mkdir(real)
      File.symlink(real, linked)
      configs = [SqliteConfig.new("primary", File.join(real, "test.sqlite3"), "sqlite3"),
                 SqliteConfig.new("other", File.join(linked, "test-0.sqlite3"), "sqlite3")]
      db = Mutineer::RailsWorkerDb
      error = db.stub(:test_configs, configs) do
        assert_raises(RuntimeError) { db.route_sqlite_configs(0, seed: false, shared: []) }
      end
      assert_includes error.message, "is also the base file of a test database"
    end
  end

  # Distinct bases must never share a worker destination. Check all paths
  # before seeding, deleting stale files, or rewriting a config.
  def test_route_sqlite_configs_refuses_aliased_worker_destinations_before_seeding
    %i[hard_link symlink missing].each do |kind|
      Dir.mktmpdir do |dir|
        first = File.join(dir, "first.sqlite3")
        second = File.join(dir, "second.sqlite3")
        first_worker = File.join(dir, "first-0.sqlite3")
        second_worker = File.join(dir, "second-0.sqlite3")
        File.write(first, "first source")
        File.write(second, "second source")
        if kind == :missing
          missing = File.join(dir, "missing.sqlite3")
          File.symlink(missing, first_worker)
          File.symlink(missing, second_worker)
        else
          File.write(first_worker, "keep worker")
          kind == :hard_link ? File.link(first_worker, second_worker) : File.symlink(first_worker, second_worker)
        end
        configs = [SqliteConfig.new("primary", first, "sqlite3"), SqliteConfig.new("extra", second, "sqlite3")]
        seeds = []
        db = Mutineer::RailsWorkerDb
        db.stub(:test_configs, configs) do
          db.stub(:seed_worker_file, ->(*paths) { seeds << paths }) do
            error = assert_raises(RuntimeError, kind.to_s) { db.route_sqlite_configs(0, seed: true, shared: []) }
            assert_includes error.message, "worker files"
          end
        end
        assert_empty seeds
        assert_equal [first, second], configs.map(&:database)
        assert_equal ["first source", "second source"], [File.read(first), File.read(second)]
      end
    end
  end

  # A primary Mutineer cannot copy (in memory, a `file:` URI) fails the fork
  # with `error` rather than running every worker on one shared database.
  def test_after_fork_refuses_a_sqlite_primary_it_cannot_copy
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    db = Mutineer::RailsWorkerDb
    [":memory:", "file:test.sqlite3?mode=rwc", ""].each do |database|
      primary = SqliteConfig.new("primary", database, "sqlite3")
      base = Class.new
      base.define_singleton_method(:connection_db_config) { primary }
      Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
      Object.const_set(:ActiveRecord, Module.new.tap { |m| m.const_set(:Base, base) })
      db.stub(:current_adapter, "sqlite3") do
        error = assert_raises(NotImplementedError) { db.after_fork(0) }
        assert_includes error.message, "needs a SQLite database file (got #{database.inspect})"
      end
    end
  ensure
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  # The stored worker path is the copy route_sqlite_configs wrote, not a path
  # computed from the primary config when another alias of the same file is first.
  def test_after_fork_stores_the_sqlite_copy_route_sqlite_configs_chose
    db = Mutineer::RailsWorkerDb
    saved = nil
    Dir.mktmpdir do |dir|
      alias_path = File.join(dir, "alias.sqlite3")
      primary_path = File.join(dir, "test.sqlite3")
      File.write(alias_path, "alias")
      File.symlink("alias.sqlite3", primary_path)
      alias_config = SqliteConfig.new("alias", alias_path, "sqlite3")
      primary = SqliteConfig.new("primary", primary_path, "sqlite3")
      saved = Object.const_defined?(:ActiveRecord) ? Object.send(:remove_const, :ActiveRecord) : nil
      base = Class.new
      base.define_singleton_method(:connection_db_config) { primary }
      Object.const_set(:ActiveRecord, Module.new.tap { |mod| mod.const_set(:Base, base) })
      wrong = db.worker_database_path(primary_path, 0)
      chosen = db.worker_database_path(alias_path, 0)
      db.stub(:available?, true) do
        db.stub(:current_adapter, "sqlite3") do
          db.stub(:forget_lock_connection_after_fork!, nil) do
            db.stub(:worker_db_config, { adapter: "sqlite3", database: wrong }) do
              db.stub(:test_configs, [alias_config, primary]) do
                db.stub(:verify_routing!, nil) do
                  db.stub(:verify_connection!, nil) do
                    db.stub(:database_key, "sqlite") do
                      db.stub(:copies_every_sqlite_file?, true) do
                        db.after_fork(0)
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
      assert_equal chosen, db.instance_variable_get(:@routed_config)[:database]
      assert_equal "primary", db.instance_variable_get(:@routed_config_name)
      assert_equal chosen, primary.database
      refute_equal wrong, chosen
    end
  ensure
    db.instance_variable_set(:@routed_config, nil)
    db.instance_variable_set(:@routed_config_name, nil)
    db.instance_variable_set(:@routing, nil)
    db.instance_variable_set(:@own_database, nil)
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  # On a PostgreSQL or MySQL primary no worker copies a SQLite file, so the
  # SQLite pool checks of #332 do not run there (KTD6). after_fork only
  # connects and checks the connection; #337's checks cover such a pool.
  def test_server_adapters_connect_without_the_sqlite_pool_checks
    db = Mutineer::RailsWorkerDb
    %w[postgresql mysql2 trilogy].each do |adapter|
      calls = []
      db.stub(:available?, true) do
        db.stub(:current_adapter, adapter) do
          db.stub(:connect, ->(slot) { calls << [:connect, slot] }) do
            db.stub(:verify_connection!, -> { calls << :verify_connection }) do
              db.stub(:verify_routing!, ->(*) { flunk "#{adapter} checked SQLite pools" }) do
                db.stub(:primary_db_config, :worker_config) do
                  db.stub(:database_key, ->(config) { [adapter, config.to_s] }) do
                    db.instance_variable_set(:@routing, [["/old/worker.sqlite3"], []])
                    db.after_fork(1)
                    db.recheck_routing!
                    db.stub(:verify_configured_pools!, -> { flunk "#{adapter} checked SQLite pools at provision" }) do
                      db.stub(:provision_postgres, ->(_count) { calls << :provision }) do
                        db.stub(:provision_mysql, ->(_count) { calls << :provision }) { db.provision(2) }
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
      assert_equal [[:connect, 1], :verify_connection, :provision], calls, adapter
      assert_nil db.instance_variable_get(:@routing), adapter
    end
  ensure
    db.instance_variable_set(:@own_database, nil)
  end

  # The routing check: a pool on a SQLite file that is neither a worker file
  # nor a shared base (an inline establish_connection hash) raises. Routed
  # pools get a round-trip; shared pools do not, so the shared check stays clean.
  def test_verify_routing_raises_for_an_unrouted_pool_and_skips_shared_ones
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    pool = Struct.new(:db_config, :trips, :opened, :owner) do
      # The class that owns the pool: the messages name it, not the config (#332).
      def pool_config = Struct.new(:connection_name).new(owner || "ActiveRecord::Base")

      def with_connection
        self.trips += 1
        file = opened
        yield Object.new.tap { |c| c.define_singleton_method(:select_value) { |_sql| file } }
      end
    end
    routed = pool.new(SqliteConfig.new("primary", "/app/test-0.sqlite3", "sqlite3"), 0, "/app/test-0.sqlite3")
    shared = pool.new(SqliteConfig.new("queue", "/app/queue.sqlite3", "sqlite3"), 0)
    inline = pool.new(SqliteConfig.new("primary", "/tmp/inline.sqlite3", "sqlite3"), 0, nil, "InlineRecord")
    pools = [routed, shared]
    version = Gem::Version.new("7.0.8")
    handler = Object.new
    handler.define_singleton_method(:connection_pool_list) do |role|
      if version < Gem::Version.new("7.1")
        role.nil? ? pools : []
      elsif version < Gem::Version.new("7.2")
        role == :all ? pools : [routed]
      else
        role.nil? || role == :all ? pools : []
      end
    end
    base = Class.new
    base.define_singleton_method(:connection_handler) { handler }
    active_record = Module.new.tap { |m| m.const_set(:Base, base) }
    active_record.define_singleton_method(:version) { version }
    Object.const_set(:ActiveRecord, active_record)
    db = Mutineer::RailsWorkerDb

    db.stub(:current_adapter, "sqlite3") do
      db.stub(:test_configs, [routed.db_config, shared.db_config]) do
        File.stub(:identical?, ->(a, b) { a == b }) do
          db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3])
          assert_equal [1, 0], [routed.trips, shared.trips]

          # A connection opened before the rewrite is still on the base file.
          routed.opened = "/app/test.sqlite3"
          error = assert_raises(RuntimeError) { db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3]) }
          assert_includes error.message, "primary is connected to /app/test.sqlite3, not its worker file /app/test-0.sqlite3"

          routed.opened = "/app/test-0.sqlite3"
          pools << inline
          error = assert_raises(RuntimeError) { db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3]) }
          assert_includes error.message, 'InlineRecord uses an inline SQLite database "/tmp/inline.sqlite3"'

          %w[7.1.5.1 7.2.3].each do |release|
            version = Gem::Version.new(release)
            error = assert_raises(RuntimeError) { db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3]) }
            assert_includes error.message, 'InlineRecord uses an inline SQLite database "/tmp/inline.sqlite3"'
          end

          [routed.db_config.database, shared.db_config.database].each do |database|
            inline.db_config = SqliteConfig.new("inline", database, "sqlite3")
            error = assert_raises(RuntimeError) { db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3]) }
            assert_includes error.message, "InlineRecord uses an inline SQLite database #{database.inspect}"
          end

          pools.replace([routed, shared, pool.new(SqliteConfig.new("inline", "file:/tmp/inline.sqlite3", "sqlite3"), 0, nil, "UriRecord")])
          error = assert_raises(RuntimeError) { db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3]) }
          assert_includes error.message, "UriRecord uses a SQLite file: URI"

          # A database in memory is private to each process: never refused.
          memory = [":memory:", "file::memory:", "file:x?mode=memory", ""].map do |name|
            pool.new(SqliteConfig.new("primary", name, "sqlite3"), 0, nil, "MemRecord")
          end
          pools.replace([routed, shared, *memory])
          db.verify_routing!(%w[/app/test-0.sqlite3], %w[/app/queue.sqlite3])
        end
      end

      # A declared `file:` config (the primary, say) is changed in the
      # YAML, not replaced with establish_connection(:name).
      declared_uri = SqliteConfig.new("primary", "file:/app/test.sqlite3", "sqlite3")
      pools.replace([pool.new(declared_uri, 0)])
      db.stub(:test_configs, [declared_uri]) do
        error = assert_raises(RuntimeError) { db.verify_routing!([], []) }
        assert_includes error.message, "ActiveRecord::Base uses a SQLite file: URI"
        assert_includes error.message, "Change its database: value in config/database.yml to a plain file path."
      end
    end
  ensure
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  # #695: the tool warns when the workers connect from a hash, so the report
  # says which route {connect} takes.
  def test_database_names_reports_the_hash_route
    with_fake_pools do |fake, db|
      assert_equal false, db.database_names["hash_route"], "a declared primary"
      inline = fake.pool("primary", "storage/other.sqlite3", "ActiveRecord::Base", connected: true, declared: false).db_config
      ActiveRecord::Base.define_singleton_method(:connection_db_config) { inline }
      assert_equal true, db.database_names["hash_route"], "an inline hash"
    end
  end

  # The tripwire reads the live pools: a connected pool on a shared database
  # is a use, under its own name, as a replica in the same `connects_to`, or
  # as another config on the same database file. An idle pool is not.
  def test_touched_shared_databases_names_connected_shared_pools_only
    with_fake_pools do |fake, db|
      assert_equal %w[cable], db.touched_shared_databases(%w[cable queue])
      assert_empty db.touched_shared_databases(%w[queue])
      assert_empty db.touched_shared_databases([])

      fake.pools << fake.pool("queue_copy", "storage/queue.sqlite3", "QueueCopyRecord", connected: true)
      assert_equal %w[queue], db.touched_shared_databases(%w[queue]), "the same database file is a use"

      fake.pools.last.db_config.database = File.expand_path("storage/queue.sqlite3")
      assert_equal %w[queue], db.touched_shared_databases(%w[queue]), "absolute and relative paths name the same shared file"

      fake.configs << fake.config.new("cache", "storage/test.sqlite3")
      db.instance_variable_set(:@routing, [[File.expand_path("storage/test.sqlite3")], []])
      assert_empty db.touched_shared_databases(%w[cache]), "a copied primary alias is not shared"
    end
  end

  # A replica with its own database file still counts: `connects_to` puts it
  # under the same class as the shared writer, even when the writer is idle.
  # A primary replica (owned by ActiveRecord::Base) is not a shared use.
  def test_a_replica_of_a_shared_database_counts_by_its_class
    with_fake_pools do |fake, db|
      fake.pools << fake.pool("queue_replica", "storage/queue_replica.sqlite3", "QueueRecord", connected: true)
      fake.pools << fake.pool("primary_replica", "storage/test_replica.sqlite3", "ActiveRecord::Base",
                              connected: true)
      assert_equal %w[queue], db.touched_shared_databases(%w[queue])

      # #332: a replica on its own file is copied per worker (and connected by
      # the routing check), so its copy is the worker's own, not a shared use.
      fake.pools.find { |p| p.db_config.name == "queue" }.connected = false
      replica = fake.pools.find { |p| p.db_config.name == "queue_replica" }
      replica.db_config.database = "storage/queue_replica-1.sqlite3"
      db.instance_variable_set(:@routing, [[File.expand_path("storage/queue_replica-1.sqlite3")], []])
      assert_empty db.touched_shared_databases(%w[queue])
    end
  end

  # A pool that ran SQL since watch_sql counts after a test disconnects it.
  def test_a_pool_that_ran_sql_counts_after_it_disconnects
    with_fake_pools do |fake, db|
      queue = fake.pools.find { |p| p.db_config.name == "queue" }
      events = Module.new do
        define_singleton_method(:subscribe) do |name, &block|
          raise "unexpected #{name}" unless name == "sql.active_record"

          block.call(name, 0, 0, "id", { connection: Struct.new(:pool).new(queue) })
          block.call(name, 0, 0, "id", { connection: nil })
        end
      end
      saved = Object.send(:remove_const, :ActiveSupport) if Object.const_defined?(:ActiveSupport)
      Object.const_set(:ActiveSupport, Module.new.tap { |m| m.const_set(:Notifications, events) })
      db.watch_sql
      refute queue.connected?
      assert_equal %w[queue], db.touched_shared_databases(%w[queue])
    ensure
      db.instance_variable_set(:@sql_pools, nil)
      Object.send(:remove_const, :ActiveSupport) if Object.const_defined?(:ActiveSupport)
      Object.const_set(:ActiveSupport, saved) if saved
    end
  end

  # Only names in the database report count. An unknown name (the tool warned
  # about it) shares nothing, so it must not trip the Rails 7.0 guard.
  def test_rails_70_errors_only_for_a_known_shared_database
    with_fake_pools(version: "7.0.8") do |_fake, db|
      assert_empty db.touched_shared_databases(%w[cabel])
      # Rails 7.0 lists no pool for :all, so a pass there would be a false clean.
      error = assert_raises(RuntimeError) { db.touched_shared_databases(%w[cable]) }
      assert_equal "shared_databases needs Rails 7.1 or later", error.message
    end
  end

  # The own database wins over the pool's config at check time: a test that
  # points ActiveRecord::Base back at the base file is a use of another
  # database, even though that pool is the primary pool.
  def test_a_primary_pool_moved_off_the_worker_file_is_an_outside_use
    with_fake_pools do |fake, db|
      fake.pools.find { |p| p.db_config.name == "cable" }.connected = false
      worker = fake.pool("primary", "storage/test-1.sqlite3", "ActiveRecord::Base", connected: true, declared: false)
      db.instance_variable_set(:@own_database, db.database_key(worker.db_config))
      assert_equal ["ActiveRecord::Base (storage/test.sqlite3)"], db.touched_outside_databases

      assert db.primary_moved?, "the primary class is off its copy"
      db.instance_variable_set(:@own_database, db.database_key(fake.configs.first))
      refute db.primary_moved?, "a primary class still on its own database has not moved"
      db.stub(:primary_db_config, -> { raise "no connection" }) do
        refute db.primary_moved?, "a failed lookup only drops the hint, never replaces the cause"
      end
      db.instance_variable_set(:@own_database, db.database_key(worker.db_config))

      fake.pools[0] = worker
      assert_empty db.touched_outside_databases, "the pool on the worker file is the worker's own"
    end
  end

  # A used replica pool of the primary class is an outside use, but it does
  # not move ActiveRecord::Base, so the error names no moved-primary cause.
  def test_a_used_primary_replica_is_outside_but_does_not_move_the_primary
    with_fake_pools do |fake, db|
      fake.pools.find { |p| p.db_config.name == "cable" }.connected = false
      fake.pools << fake.pool("primary_replica", "storage/test_replica.sqlite3", "ActiveRecord::Base", connected: true)
      db.instance_variable_set(:@own_database, db.database_key(fake.configs.first))
      assert_equal ["ActiveRecord::Base (storage/test_replica.sqlite3)"], db.touched_outside_databases
      refute db.primary_moved?
    end
  end

  # #621: the fork changes the declared config in place and connects from
  # that object, so a later connects_to in the primary class keeps the pool.
  def test_connect_changes_the_declared_config_in_place
    with_fake_pools do |fake, db|
      primary = fake.configs.first
      calls = connect_worker(db, "storage/test-1.sqlite3")

      assert_equal 2, calls.size
      assert_equal :remove, calls.first
      assert_same primary, calls.last, "the pool is built from the declared object, not from a new hash"
      assert_equal "storage/test-1.sqlite3", primary.database
      assert_equal %w[storage/cable.sqlite3 storage/queue.sqlite3], fake.configs.drop(1).map(&:database)
    end
  end

  # Only the config that ActiveRecord::Base uses follows. A second config
  # and a replica of the same database keep the base name.
  def test_connect_changes_no_other_config_of_the_primary_database
    with_fake_pools do |fake, db|
      twin = fake.pool("primary_twin", "storage/test.sqlite3", "TwinRecord", connected: false).db_config
      replica = fake.pool("primary_replica", "storage/test.sqlite3", "ActiveRecord::Base", connected: false).db_config
      connect_worker(db, "storage/test-1.sqlite3")

      assert_equal "storage/test-1.sqlite3", fake.configs.first.database
      assert_equal "storage/test.sqlite3", twin.database
      assert_equal "storage/test.sqlite3", replica.database
    end
  end

  # The pool can hold a copy of the declared config, with another name, as
  # in the first MySQL daemon after the schema load. The declared config is
  # found by its database.
  def test_connect_finds_the_declared_config_by_its_database
    with_fake_pools do |fake, db|
      fake.configs.first.name = "main"
      copy = fake.pool("primary", "storage/test.sqlite3", "ActiveRecord::Base", connected: true, declared: false).db_config
      calls = connect_worker(db, "storage/test-1.sqlite3", pool_config: copy)

      assert_same fake.configs.first, calls.last
      assert_equal "storage/test-1.sqlite3", fake.configs.first.database
    end
  end

  # A primary from an inline hash has no declared config: connect from the hash, as before.
  def test_connect_uses_the_hash_when_no_config_declares_the_primary
    with_fake_pools do |fake, db|
      inline = fake.pool("primary", "storage/other.sqlite3", "ActiveRecord::Base", connected: true, declared: false).db_config
      calls = connect_worker(db, "storage/other-1.sqlite3", pool_config: inline)

      assert_equal [{ adapter: "sqlite3", database: "storage/other-1.sqlite3" }], calls
      assert_equal %w[storage/test.sqlite3 storage/cable.sqlite3 storage/queue.sqlite3], fake.configs.map(&:database)
    end
  end

  # A declared config with another setting than the active connection (here
  # a schema_search_path) would drop that setting: connect from the hash.
  def test_connect_uses_the_hash_when_the_declared_config_has_other_settings
    with_fake_pools do |fake, db|
      primary = fake.configs.first
      primary.define_singleton_method(:configuration_hash) do
        { adapter: "sqlite3", database: database, schema_search_path: "other" }
      end
      calls = connect_worker(db, "storage/test-1.sqlite3")

      assert_equal [{ adapter: "sqlite3", database: "storage/test-1.sqlite3" }], calls
      assert_equal "storage/test.sqlite3", primary.database
    end
  end

  # An app's own config class cannot be renamed (the Rails base class raises), so it keeps the hash route.
  def test_connect_uses_the_hash_for_a_config_class_that_is_not_a_hash_config
    with_fake_pools do |fake, db|
      custom = Struct.new(:name, :database, :adapter) do
        def replica? = false
        def configuration_hash = {}
      end.new("primary", "storage/test.sqlite3", "sqlite3")
      fake.configs[0] = custom
      calls = connect_worker(db, "storage/test-1.sqlite3")

      assert_equal [{ adapter: "sqlite3", database: "storage/test-1.sqlite3" }], calls
      assert_equal "storage/test.sqlite3", custom.database
    end
  end

  # Runs connect(1) on the fake ActiveRecord::Base and returns its calls:
  # :remove for remove_connection, then the argument of establish_connection.
  # Between the two there is no pool, so connection_db_config raises, as in Rails.
  def connect_worker(db, database, pool_config: nil)
    calls = []
    base = ActiveRecord::Base
    current = pool_config || base.connection_db_config
    base.define_singleton_method(:connection_db_config) { calls == [:remove] ? raise("no connection pool") : current }
    base.define_singleton_method(:remove_connection) { calls << :remove }
    base.define_singleton_method(:establish_connection) { |config| calls << config }
    db.stub(:worker_db_config, { adapter: "sqlite3", database: database }) { db.connect(1) }
    calls
  end

  # Only the pools of ActiveRecord::Base on a declared database are routed.
  def test_unrouted_pools_is_empty_for_declared_databases
    with_fake_pools { |_fake, db| assert_empty db.unrouted_pools }
  end

  # An inline establish_connection hash names a database no config declares.
  # On a PostgreSQL or MySQL primary no worker copies a SQLite file, so an
  # inline SQLite pool is unrouted. On a SQLite primary the run refuses it at
  # provision (#332), so the inventory leaves it out and prints no warning
  # before that stop. An inline server pool stays unrouted on both.
  def test_unrouted_pools_lists_a_pool_on_an_undeclared_database
    with_fake_pools do |fake, db|
      fake.pools << fake.pool("inline", "storage/inline.sqlite3", "InlineRecord", connected: false, declared: false)
      db.stub(:current_adapter, "postgresql") do
        assert_equal ["InlineRecord (storage/inline.sqlite3)"], db.unrouted_pools
      end
      assert_empty db.unrouted_pools, "a SQLite primary refuses it at provision instead"

      fake.pools << fake.pool("uri", "file:storage/uri.sqlite3", "UriRecord", connected: false, declared: false)
      assert_empty db.unrouted_pools, "a file: name is refused too"
      refute db.refused_sqlite_pool?(fake.pool("mem", ":memory:", "MemRecord", connected: false, declared: false).db_config),
             "a database in memory is private, not refused"

      fake.pools << fake.pool("pg", "inline_pg", "PgRecord", connected: false, declared: false, adapter: "postgresql")
      assert_equal ["PgRecord (inline_pg)"], db.unrouted_pools, "no worker copies a server database"
    end
  end

  # A second class on the primary's database stays on the base file in a
  # worker. A replica of ActiveRecord::Base is left to the tripwire.
  # On a SQLite primary with Rails 7.1 or later, the declared config is
  # rewritten in place, so the second class follows the worker copy (#332).
  def test_unrouted_pools_lists_a_second_class_on_the_primary_only
    with_fake_pools do |fake, db|
      fake.pools << fake.pool("primary", "storage/test.sqlite3", "TwinRecord", connected: true)
      fake.pools << fake.pool("primary_replica", "storage/test.sqlite3", "ActiveRecord::Base", connected: true)
      db.stub(:current_adapter, "postgresql") do
        assert_equal ["TwinRecord (storage/test.sqlite3)"], db.unrouted_pools
      end
      assert_empty db.unrouted_pools, "on a SQLite primary the second class follows the worker copy"
    end
  end

  # A replica config counts as declared: a replica pool of a class whose
  # writer is in shared_databases must not force one worker. A fork that uses
  # another replica scores error through touched_outside_databases.
  def test_a_replica_pool_is_not_unrouted_but_is_an_outside_use
    with_fake_pools do |fake, db|
      fake.pools.find { |p| p.db_config.name == "cable" }.connected = false
      fake.pools << fake.pool("queue_replica", "storage/queue_replica.sqlite3", "QueueRecord", connected: true)
      assert_empty db.unrouted_pools
      assert_equal ["QueueRecord (storage/queue_replica.sqlite3)"], db.touched_outside_databases
    end
  end

  # A SQLite database in memory is private to each process, so no two
  # workers can share it: neither check counts it.
  def test_a_private_sqlite_database_is_not_counted
    with_fake_pools do |fake, db|
      fake.pools.find { |p| p.db_config.name == "cable" }.connected = false
      [":memory:", "file::memory:", "file:x?mode=memory", ""].each_with_index do |name, i|
        fake.pools << fake.pool("mem#{i}", name, "MemRecord#{i}", connected: true, declared: false)
      end
      assert_empty db.unrouted_pools
      assert_empty db.touched_outside_databases
    end
  end

  # Rails 7.0 lists every pool for a nil role and names the class in
  # connection_specification_name. Without the nil role the inventory lists no
  # pool, so an unrouted pool goes unseen and the run stays parallel. Without
  # connection_specification_name the lookup raises, so every 7.0 app gets one worker.
  def test_unrouted_pools_on_rails_70
    with_fake_pools(version: "7.0.8") do |fake, db|
      assert_empty db.unrouted_pools
      fake.pools << fake.pool("inline", "storage/inline.sqlite3", "InlineRecord", connected: false, declared: false)
      db.stub(:current_adapter, "postgresql") do
        assert_equal ["InlineRecord (storage/inline.sqlite3)"], db.unrouted_pools
      end
      # Rails 7.0 copies only the primary file group (#626), so a second
      # class on the primary config of a SQLite app is still listed.
      fake.pools << fake.pool("primary", "storage/test.sqlite3", "TwinRecord", connected: false)
      assert_equal ["TwinRecord (storage/test.sqlite3)"], db.unrouted_pools

      # Rails 7.0 does not ask SQLite to read a `file:` name as a URI, so a
      # memory URI may open a shared file: it stays refused there.
      memory_uri = fake.pool("mem", "file::memory:", "MemRecord", connected: false, declared: false).db_config
      assert db.refused_sqlite_pool?(memory_uri)
      fake.pools.replace([fake.pools.first, fake.pool("mem", "file::memory:", "MemRecord", connected: false, declared: false)])
      error = assert_raises(RuntimeError) { db.verify_routing!([], [File.expand_path("storage/test.sqlite3")]) }
      assert_includes error.message, 'or database: ":memory:" for a database in memory'
      refute db.refused_sqlite_pool?(fake.pool("mem2", ":memory:", "MemRecord", connected: false, declared: false).db_config)
    end
  end

  # A declared SQLite file that after_fork routed to this worker's copy is
  # the worker's own (#332): its pools are on the worker file, not the base.
  def test_touched_outside_databases_skips_the_routed_sqlite_copies
    with_fake_pools do |fake, db|
      cable = fake.pools.find { |p| p.db_config.name == "cable" }
      assert_equal ["CableRecord (storage/cable.sqlite3)"], db.touched_outside_databases

      cable.db_config.database = "storage/cable-1.sqlite3"
      db.instance_variable_set(:@routing, [[File.expand_path("storage/cable-1.sqlite3")], []])
      assert_empty db.touched_outside_databases

      cable.db_config.database = "storage/cable.sqlite3"
      assert_equal ["CableRecord (storage/cable.sqlite3)"], db.touched_outside_databases, "the base file is not the copy"
    end
  end

  # A pool counts when it is connected after the tests, or ran SQL during
  # them. A pool that never connected does not.
  def test_touched_outside_databases_lists_used_pools_on_other_databases
    with_fake_pools do |fake, db|
      cable = fake.pools.find { |p| p.db_config.name == "cable" }
      cable.connected = false
      assert_empty db.touched_outside_databases, "only the primary pool is connected"

      cable.connected = true
      assert_equal ["CableRecord (storage/cable.sqlite3)"], db.touched_outside_databases

      cable.connected = false
      db.instance_variable_set(:@sql_pools, { cable => true })
      assert_equal ["CableRecord (storage/cable.sqlite3)"], db.touched_outside_databases, "it ran SQL, then disconnected"
    end
  end

  # One SQLite file has one key, whatever the path form. One name on two
  # adapters is two databases.
  def test_database_key_compares_by_adapter_and_database
    with_fake_pools do |fake, db|
      relative = fake.pool("a", "storage/test.sqlite3", "A", connected: false).db_config
      absolute = fake.pool("b", File.expand_path("storage/test.sqlite3"), "B", connected: false).db_config
      assert_equal db.database_key(relative), db.database_key(absolute)

      pg = fake.pool("c", "app_test", "C", connected: false, adapter: "postgresql").db_config
      my = fake.pool("d", "app_test", "D", connected: false, adapter: "mysql2").db_config
      refute_equal db.database_key(pg), db.database_key(my)

      other_host = fake.pool("e", "app_test", "E", connected: false, adapter: "postgresql", host: "db2").db_config
      refute_equal db.database_key(pg), db.database_key(other_host), "one name on another server is another database"
    end
  end

  # Fake Active Record pools for the tripwire tests: primary and cable
  # connected, queue idle. Yields the fake and RailsWorkerDb. A pool with
  # `declared: false` has no config in config/database.yml.
  def with_fake_pools(version: "7.2.3")
    db = Mutineer::RailsWorkerDb
    saved_routing = db.instance_variable_get(:@routing)
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    config = Struct.new(:name, :database, :adapter, :host) do
      def replica? = name.end_with?("_replica")
      def configuration_hash = { adapter: adapter, database: database, host: host }.compact

      def _database=(value)
        self.database = value
      end
    end
    rails70 = Gem::Version.new(version) < Gem::Version.new("7.1")
    owner = rails70 ? Struct.new(:connection_specification_name) : Struct.new(:connection_name)
    pool_struct = Struct.new(:db_config, :pool_config, :connected) do
      def connected? = connected
    end
    fake = Struct.new(:pools, :configs, :config).new([], [], config)
    fake.define_singleton_method(:pool) do |name, database, klass, connected:, declared: true, adapter: "sqlite3", host: nil|
      db_config = config.new(name, database, adapter, host)
      configs << db_config if declared && configs.none? { |c| c.name == name }
      pool_struct.new(db_config, owner.new(klass), connected)
    end
    fake.pools.push(fake.pool("primary", "storage/test.sqlite3", "ActiveRecord::Base", connected: true),
                    fake.pool("cable", "storage/cable.sqlite3", "CableRecord", connected: true),
                    fake.pool("queue", "storage/queue.sqlite3", "QueueRecord", connected: false))
    handler = Object.new
    # Rails 7.0 reads :all as a role name and lists every pool for nil.
    handler.define_singleton_method(:connection_pool_list) { |role| role == (rails70 ? nil : :all) ? fake.pools : [] }
    configs = Object.new
    configs.define_singleton_method(:configs_for) { |env_name:, include_hidden:| fake.configs }
    base = Class.new
    base.define_singleton_method(:connection_handler) { handler }
    base.define_singleton_method(:configurations) { configs }
    base.define_singleton_method(:connection_db_config) { fake.configs.first }
    active_record = Module.new.tap { |m| m.const_set(:Base, base) }
    active_record.const_set(:DatabaseConfigurations, Module.new.tap { |m| m.const_set(:HashConfig, config) })
    active_record.define_singleton_method(:version) { Gem::Version.new(version) }
    Object.const_set(:ActiveRecord, active_record)
    yield fake, db
  ensure
    db.instance_variable_set(:@routing, saved_routing)
    Mutineer::RailsWorkerDb.instance_variable_set(:@own_database, nil)
    Mutineer::RailsWorkerDb.instance_variable_set(:@sql_pools, nil)
    Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    Object.const_set(:ActiveRecord, saved) if saved
  end

  def test_too_many_mysql_workers_fail_before_a_connection
    error = assert_raises(RuntimeError) do
      Mutineer::RailsWorkerDb.provision_mysql(Mutineer::RailsWorkerDb::MYSQL_LOCK_SLOTS + 1)
    end
    assert_match(/at most #{Mutineer::RailsWorkerDb::MYSQL_LOCK_SLOTS} workers/, error.message)
    assert_operator Mutineer::RailsWorkerDb::MYSQL_LOCK_SLOTS, :>, 64
  end

  def test_mysql_lock_downgrade_never_drops_every_lock
    box = LockBox.new
    first = LockMysql.new(box, :first)
    second = LockMysql.new(box, :second)
    base = "app_test"
    guard = Mutineer::RailsWorkerDb.mysql_guard_lock_name(base)

    assert Mutineer::RailsWorkerDb.try_mysql_lock(first, base, shared: false)
    assert Mutineer::RailsWorkerDb.downgrade_mysql_lock_to_shared(first, base)
    refute box.went_empty?, "the guard lock was released before another lock was held"
    assert_equal [guard], box.held_by(:first)
    assert Mutineer::RailsWorkerDb.try_mysql_lock(second, base, shared: true)
    assert_equal [guard], box.held_by(:first)
    refute Mutineer::RailsWorkerDb.try_mysql_lock(LockMysql.new(box, :third), base, shared: false)

    box.release(:first, guard)
    refute Mutineer::RailsWorkerDb.try_mysql_lock(LockMysql.new(box, :fourth), base, shared: false)
    box.held_by(:second).each { |name| box.release(:second, name) }
    assert Mutineer::RailsWorkerDb.try_mysql_lock(LockMysql.new(box, :fifth), base, shared: false)
  end

  # #556: the Postgres run lock is never free while provision moves from
  # exclusive to shared, so no second run can start a copy in between.
  def test_postgres_provision_never_frees_the_run_lock
    box = PgLockBox.new
    conn = LockPg.new(box, :first)
    db = Mutineer::RailsWorkerDb
    base = "app_test"
    capture_io { provision_postgres_on(conn, base, slots: 2) }
    refute box.went_free?, "the run lock was free between the exclusive and the shared lock"
    assert_equal [{ exclusive: 1, shared: 0 }], conn.held_at_copy.uniq, "a copy statement ran without the exclusive lock"
    assert_equal({ exclusive: 0, shared: 1 }, box.held_by(:first))
    assert_same conn, db.instance_variable_get(:@lock_connection), "the lock session is not kept"
    assert db.try_lock(LockPg.new(box, :worker), base, shared: true), "a worker daemon could not join"
    refute db.try_lock(LockPg.new(box, :second_run), base, shared: false), "a second run got the lock"
  ensure
    db.instance_variable_set(:@lock_connection, nil)
  end

  # A shared request that is refused, or that raises, closes the session.
  # That frees the exclusive lock, so the next run is not blocked. Postgres 16
  # refuses the request while another session waits for the exclusive lock.
  def test_postgres_provision_frees_the_lock_when_the_share_fails
    db = Mutineer::RailsWorkerDb
    { refuse: "another Mutineer run is using app_test",
      raise: "could not provision app_test from app_test: the query was cancelled",
      lose: "could not provision app_test from app_test: the connection was lost" }.each do |on_shared, message|
      box = PgLockBox.new
      conn = LockPg.new(box, :first, on_shared: on_shared)
      db.instance_variable_set(:@lock_connection, nil)
      error = assert_raises(RuntimeError) { provision_postgres_on(conn, "app_test", slots: 1) }
      assert_equal message, error.message
      assert conn.closed?, "#{on_shared}: the session stays open"
      assert box.free?, "#{on_shared}: the failed run still holds the lock"
      assert_nil db.instance_variable_get(:@lock_connection)
    end
  end

  # The copy fails, then RELEASE_LOCK raises in the cleanup as on a lost session.
  # The first error must win and the session must still close (#571).
  def test_provision_mysql_closes_a_lost_session_and_reports_the_first_error
    db = Mutineer::RailsWorkerDb
    conn = LostSessionMysql.new
    error = nil
    db.stub(:routing_config_hash, { adapter: "trilogy", database: "app_test" }) do
      db.stub(:open_mysql_connection, conn) do
        db.stub(:disconnect_app!, nil) do
          error = assert_raises(RuntimeError) { db.provision_mysql(1) }
        end
      end
    end
    assert_equal "could not provision app_test-mutineer-0 from app_test: the copy failed", error.message
    assert conn.closed?
    assert(conn.queries.any? { |sql| sql.include?("RELEASE_LOCK") }, "the cleanup never tried to release the locks")
    assert_empty db.instance_variable_get(:@mysql_held_locks)
  end

  # The first exclusive lock request raises, as on a lost session. The session
  # must close and the error must carry the provision message (#587).
  def test_postgres_provision_closes_the_session_when_the_first_lock_raises
    db = Mutineer::RailsWorkerDb
    conn = LockPg.new(PgLockBox.new, :first)
    conn.define_singleton_method(:exec_params) { |_sql, _params| raise "the connection was lost" }
    error = assert_raises(RuntimeError) { provision_postgres_on(conn, "app_test", slots: 1) }
    assert_equal "could not provision app_test from app_test: the connection was lost", error.message
    assert conn.closed?, "the session stays open"
    assert_nil db.instance_variable_get(:@lock_connection)
  end

  def test_provision_mysql_closes_the_session_when_the_first_lock_raises
    db = Mutineer::RailsWorkerDb
    conn = LostSessionMysql.new
    conn.define_singleton_method(:query) do |sql|
      raise "Lost connection to MySQL server during query" if sql.include?("GET_LOCK")

      sql.include?("VERSION()") ? HashRows.new([{ "version" => "8.0.36" }]) : HashRows.new([])
    end
    conn.define_singleton_method(:close) { @closed = true; raise "close failed" }
    error = nil
    db.stub(:routing_config_hash, { adapter: "trilogy", database: "app_test" }) do
      db.stub(:open_mysql_connection, conn) do
        error = assert_raises(RuntimeError) { db.provision_mysql(1) }
      end
    end
    assert_equal "could not provision app_test from app_test: Lost connection to MySQL server during query", error.message
    assert conn.closed?, "the session stays open"
    assert_nil db.instance_variable_get(:@lock_connection)
  end

  # A close that raises after a lost session must not hide the lock error (#587).
  def test_a_close_error_does_not_replace_the_first_lock_error
    conn = LockPg.new(PgLockBox.new, :first)
    conn.define_singleton_method(:exec_params) { |_sql, _params| raise "the connection was lost" }
    conn.define_singleton_method(:close) { @closed = true; raise "close failed" }
    error = assert_raises(RuntimeError) { provision_postgres_on(conn, "app_test", slots: 1) }
    assert_equal "could not provision app_test from app_test: the connection was lost", error.message
  end

  # A worker that cannot take the shared lock at boot closes its session and
  # keeps the client error (#587).
  def test_prepare_worker_closes_the_session_when_the_shared_lock_raises
    db = Mutineer::RailsWorkerDb
    conn = LockPg.new(PgLockBox.new, :first)
    conn.define_singleton_method(:exec_params) { |_sql, _params| raise "the connection was lost" }
    conn.define_singleton_method(:close) { @closed = true; raise "close failed" }
    db.instance_variable_set(:@lock_connection, nil)
    error = nil
    db.stub(:available?, true) do
      db.stub(:current_adapter, "postgresql") do
        db.stub(:current_config_hash, { adapter: "postgresql", database: "app_test" }) do
          db.stub(:open_maintenance_connection, conn) { error = assert_raises(RuntimeError) { db.prepare_worker! } }
        end
      end
    end
    assert_equal "the connection was lost", error.message
    assert conn.closed?, "the session stays open"
    assert_nil db.instance_variable_get(:@lock_connection)
  end

  def test_prepare_mysql_worker_closes_the_session_when_the_shared_lock_raises
    db = Mutineer::RailsWorkerDb
    conn = LostSessionMysql.new
    conn.define_singleton_method(:query) { |sql| raise "Lost connection to MySQL server during query" if sql.include?("GET_LOCK") }
    conn.define_singleton_method(:close) { @closed = true; raise "close failed" }
    db.instance_variable_set(:@lock_connection, nil)
    error = nil
    db.stub(:current_config_hash, { adapter: "trilogy", database: "app_test" }) do
      db.stub(:open_mysql_connection, conn) { error = assert_raises(RuntimeError) { db.prepare_mysql_worker! } }
    end
    assert_equal "Lost connection to MySQL server during query", error.message
    assert conn.closed?, "the session stays open"
    assert_nil db.instance_variable_get(:@lock_connection)
  end

  def test_a_fork_child_forgets_mysql_lock_names_without_releasing_them
    conn = Object.new
    Mutineer::RailsWorkerDb.instance_variable_set(:@lock_connection, conn)
    Mutineer::RailsWorkerDb.instance_variable_set(:@mysql_held_locks, ["m:abc:g"])
    Mutineer::RailsWorkerDb.forget_lock_connection_after_fork!
    assert_nil Mutineer::RailsWorkerDb.instance_variable_get(:@lock_connection)
    assert_empty Mutineer::RailsWorkerDb.instance_variable_get(:@mysql_held_locks)
  end

  # Mutant forks reach the lock only through after_fork, so the hook itself
  # must forget the parent's lock connection before it connects the worker.
  def test_after_fork_forgets_the_lock_connection_before_connecting
    db = Mutineer::RailsWorkerDb
    db.instance_variable_set(:@lock_connection, Object.new)
    db.instance_variable_set(:@mysql_held_locks, ["m:abc:g"])
    seen = :not_called
    db.stub(:available?, true) do
      db.stub(:current_adapter, "mysql2") do
        db.stub(:connect, ->(_slot) { seen = db.instance_variable_get(:@lock_connection) }) do
          db.stub(:verify_connection!, nil) do
            db.stub(:primary_db_config, :worker_config) do
              db.stub(:database_key, ->(config) { ["mysql2", config.to_s] }) { db.after_fork(0) }
            end
          end
        end
      end
    end
    assert_nil seen
    assert_empty db.instance_variable_get(:@mysql_held_locks)
    assert_equal %w[mysql2 worker_config], db.instance_variable_get(:@own_database), "after_fork records the routed database"
  ensure
    db.instance_variable_set(:@own_database, nil)
  end

  def test_mysql_recreate_copies_the_test_database_collation
    queries = []
    conn = Object.new
    conn.define_singleton_method(:escape) { |value| value }
    conn.define_singleton_method(:query) do |sql|
      queries << sql
      HashRows.new([{ "charset" => "utf8mb4", "collation" => "utf8mb4_0900_ai_ci" }]) if sql.include?("SCHEMATA")
    end
    Mutineer::RailsWorkerDb.recreate_mysql_database(conn, "myapp_test-mutineer-0", "myapp_test")
    assert_equal "CREATE DATABASE `myapp_test-mutineer-0` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci", queries.last
  end

  # A freed client sends QUIT (mysql2) or Terminate (pg) on the shared socket,
  # which ends the parent's lock session. Each client is detached first.
  def test_a_fork_child_detaches_each_client_before_forgetting_it
    mysql2 = Struct.new(:automatic_close).new(true)
    trilogy = Class.new { attr_reader :discarded; def discard! = (@discarded = true) }.new
    socket = Class.new { attr_reader :target; def reopen(io) = (@target = io) }.new
    pg = Struct.new(:socket_io).new(socket)

    [mysql2, trilogy, pg].each do |conn|
      Mutineer::RailsWorkerDb.instance_variable_set(:@lock_connection, conn)
      Mutineer::RailsWorkerDb.forget_lock_connection_after_fork!
    end

    assert_equal false, mysql2.automatic_close
    assert trilogy.discarded
    assert_equal IO::NULL, socket.target
  end

  def test_trilogy_row_copy_keeps_foreign_keys_and_auto_increment
    conn = ScriptedMysql.new(
      tables: [{ "table_name" => "children" }],
      columns: [
        { "column_name" => "id", "extra" => "auto_increment" },
        { "column_name" => "parent_id", "extra" => "" },
        { "column_name" => "other_id", "extra" => "" },
        { "column_name" => "total", "extra" => "STORED GENERATED" }
      ],
      existing_keys: [{ "constraint_name" => "fk_children_external" }],
      foreign_keys: [
        {
          "constraint_name" => "fk_children_parent",
          "column_name" => "other_id",
          "ordinal_position" => "2",
          "referenced_table_schema" => "app_test",
          "referenced_table_name" => "parents",
          "referenced_column_name" => "other_id",
          "update_rule" => "RESTRICT",
          "delete_rule" => "CASCADE",
          "match_option" => "NONE"
        },
        {
          "constraint_name" => "fk_children_parent",
          "column_name" => "parent_id",
          "ordinal_position" => "1",
          "referenced_table_schema" => "app_test",
          "referenced_table_name" => "parents",
          "referenced_column_name" => "id",
          "update_rule" => "RESTRICT",
          "delete_rule" => "CASCADE",
          "match_option" => "NONE"
        },
        {
          "constraint_name" => "fk_children_external",
          "column_name" => "other_id",
          "ordinal_position" => "1",
          "referenced_table_schema" => "shared_db",
          "referenced_table_name" => "codes",
          "referenced_column_name" => "id",
          "update_rule" => "NO ACTION",
          "delete_rule" => "SET NULL",
          "match_option" => "FULL"
        }
      ],
      auto_increment: "40"
    )
    Mutineer::RailsWorkerDb.copy_mysql_rows(conn, "app_test", "app_test-mutineer-0")
    sql = conn.queries.join("\n")
    refute_match(/DROP DATABASE/i, sql)
    # No triggers: no session changes and no trigger statements.
    refute_match(/SET NAMES|SHOW CREATE TRIGGER|^USE /, sql)
    assert_includes sql, "CREATE TABLE `app_test-mutineer-0`.`children` LIKE `app_test`.`children`"
    assert_includes sql, "INSERT INTO `app_test-mutineer-0`.`children` (`id`, `parent_id`, `other_id`)"
    refute_includes sql, "`total`"
    assert_includes sql,
                    "ADD CONSTRAINT `fk_children_parent` FOREIGN KEY (`parent_id`, `other_id`) " \
                    "REFERENCES `app_test-mutineer-0`.`parents` (`id`, `other_id`) " \
                    "ON DELETE CASCADE ON UPDATE RESTRICT"
    refute_includes sql, "fk_children_external"
    assert_includes sql, "ALTER TABLE `app_test-mutineer-0`.`children` AUTO_INCREMENT = 40"
    assert_nil Mutineer::RailsWorkerDb.mysql_auto_increment_sql("app_test-mutineer-0", "children", nil)
  end

  def test_row_copy_drops_triggers_first_and_creates_them_again_last
    conn = trigger_conn
    Mutineer::RailsWorkerDb.copy_mysql_rows(conn, "app_test", "app_test-mutineer-0")
    sql = conn.queries
    at = ->(text) { sql.index { |query| query.start_with?(text) } || flunk("no #{text} in #{sql.inspect}") }
    listing = sql.find { |query| query.include?("information_schema.TRIGGERS") }
    assert_includes listing, "TRIGGER_SCHEMA = 'app_test-mutineer-0'"
    assert_includes listing, "ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER"
    assert_operator at.("SET NAMES utf8mb4"), :<, at.("SHOW CREATE TRIGGER")
    assert_operator at.("SET SESSION sql_mode = ''"), :<, at.("SHOW CREATE TRIGGER")
    assert_equal ["DROP TRIGGER `app_test-mutineer-0`.`items_audit`", "DROP TRIGGER `app_test-mutineer-0`.`items_label`"],
                 sql.grep(/\ADROP TRIGGER/)
    assert_operator sql.rindex { |query| query.start_with?("SHOW CREATE TRIGGER") }, :<, at.("DROP TRIGGER")
    assert_operator sql.rindex { |query| query.start_with?("DROP TRIGGER") }, :<, at.("SET SESSION sql_mode = 'STRICT")
    assert_operator at.("SET SESSION sql_mode = 'STRICT"), :<, at.("INSERT INTO")
    assert_operator at.("ALTER TABLE"), :<, at.("USE `app_test-mutineer-0`")
    replay = sql.drop(at.("USE `app_test-mutineer-0`") + 1).first(5)
    assert_equal [
      "SET SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION', collation_connection = 'utf8mb4_unicode_ci'",
      "CREATE TRIGGER `items_audit`",
      "SET SESSION sql_mode = 'ANSI_QUOTES', collation_connection = 'utf8mb4_unicode_ci'",
      "CREATE TRIGGER `items_label`",
      "SET SESSION sql_mode = 'STRICT_TRANS_TABLES', collation_connection = 'utf8mb4_0900_ai_ci'"
    ], replay
  end

  def test_a_refused_trigger_create_names_the_trigger
    conn = trigger_conn
    def conn.query(sql)
      raise "Access denied; you need the SET_USER_ID privilege" if sql.start_with?("CREATE TRIGGER")

      super
    end
    error = assert_raises(RuntimeError) do
      Mutineer::RailsWorkerDb.copy_mysql_rows(conn, "app_test", "app_test-mutineer-0")
    end
    assert_equal "cannot recreate trigger items_audit on app_test-mutineer-0: " \
                 "Access denied; you need the SET_USER_ID privilege", error.message
  end

  def test_an_unreadable_trigger_stops_the_copy_before_any_drop
    conn = trigger_conn
    def conn.rows_for(sql)
      return [] if sql.start_with?("SHOW CREATE TRIGGER") && sql.include?("`items_label`")

      super
    end
    error = assert_raises(RuntimeError) do
      Mutineer::RailsWorkerDb.copy_mysql_rows(conn, "app_test", "app_test-mutineer-0")
    end
    assert_equal "cannot read trigger items_label on app_test-mutineer-0", error.message
    assert_empty conn.queries.grep(/\ADROP TRIGGER|\AINSERT INTO/)
  end

  # One copied table with two schema triggers, each saved in its own sql_mode.
  def trigger_conn
    ScriptedMysql.new(
      tables: [{ "table_name" => "items" }], columns: [{ "column_name" => "id", "extra" => "" }],
      foreign_keys: [], auto_increment: "3", existing_tables: [{ "table_name" => "items" }],
      triggers: { "items_audit" => "NO_ENGINE_SUBSTITUTION", "items_label" => "ANSI_QUOTES" }
    )
  end

  def test_an_unknown_foreign_key_action_is_rejected
    rows = [{
      "constraint_name" => "fk_bad",
      "column_name" => "parent_id",
      "ordinal_position" => "1",
      "referenced_table_schema" => "app_test",
      "referenced_table_name" => "parents",
      "referenced_column_name" => "id",
      "update_rule" => "RESTRICT",
      "delete_rule" => "DROP TABLE",
      "match_option" => "NONE"
    }]
    assert_raises(ArgumentError) do
      Mutineer::RailsWorkerDb.mysql_add_foreign_key_sql("slot", "children", rows, base: "app_test")
    end
  end

  def test_sqlite_lock_path_expands_a_relative_file
    config = sqlite_db_config("storage/test.sqlite3")
    expected = "#{File.expand_path('storage/test.sqlite3')}-mutineer.lock"
    assert_equal expected, Mutineer::RailsWorkerDb.sqlite_lock_path(config)
  end

  def test_sqlite_lock_path_keeps_an_absolute_file
    config = sqlite_db_config("/tmp/app/storage/test.sqlite3")
    assert_equal "/tmp/app/storage/test.sqlite3-mutineer.lock", Mutineer::RailsWorkerDb.sqlite_lock_path(config)
  end

  def test_sqlite_lock_path_is_nil_without_a_database_file
    ["", ":memory:"].each do |name|
      assert_nil Mutineer::RailsWorkerDb.sqlite_lock_path(sqlite_db_config(name)), name
    end
  end

  # The table is SQLite's file: rule (authority, escapes, query, fragment).
  # `opened` is the file that name opens, or nil when it opens no shared file.
  # test_sqlite_file_uri_lock_matches_the_file_sqlite_opens compares a sample
  # with the file the sqlite3 CLI opens.
  def test_sqlite_file_uri_lock_follows_the_opened_file
    root = Dir.pwd
    {
      "file:storage/test.sqlite3" => "storage/test.sqlite3",
      "file:storage/test.sqlite3?mode=ro" => "storage/test.sqlite3",
      "file:storage/test.sqlite3?mode=rw&cache=shared" => "storage/test.sqlite3",
      "file:storage/test.sqlite3?vfs=unix" => "storage/test.sqlite3",
      "file:storage/test.sqlite3#fragment" => "storage/test.sqlite3",
      "file:storage/test.sqlite3?mode=rw#fragment" => "storage/test.sqlite3",
      "file:storage/my%20db.sqlite3" => "storage/my db.sqlite3",
      "file:storage/bad%zz.sqlite3" => "storage/bad%zz.sqlite3",
      "file:storage/bad%.sqlite3" => "storage/bad%.sqlite3",
      "file:foo/../bar.sqlite3" => "bar.sqlite3",
      "file:./rel.sqlite3" => "rel.sqlite3",
      "file:foo%2Fbar.sqlite3" => "foo/bar.sqlite3",
      "file:a%00b.sqlite3" => "a",
      "file:pre%00mid.sqlite3?mode=rw" => "pre",
      "file:foo.sqlite3?MODE=memory" => "foo.sqlite3",
      "file:foo.sqlite3?mode=memory&mode=rw" => "foo.sqlite3",
      "file:foo.sqlite3?mode=rw&mode=ro" => "foo.sqlite3",
      "file:foo.sqlite3?mode=ro&mode=rw" => nil,
      "file:foo.sqlite3?mode=ro&mode=rwc" => nil,
      "file:foo.sqlite3?mode=rw&mode=rwc" => nil,
      "file:foo.sqlite3?=memory&mode=rw" => "foo.sqlite3",
      "file:foo.sqlite3?immutable=1" => "foo.sqlite3",
      "file:/var/app/storage/test.sqlite3" => "/var/app/storage/test.sqlite3",
      "file:///var/app/storage/test.sqlite3" => "/var/app/storage/test.sqlite3",
      "file:////var/app/storage/test.sqlite3" => "/var/app/storage/test.sqlite3",
      "file://localhost/var/app/storage/test.sqlite3" => "/var/app/storage/test.sqlite3",
      "file://localhost//var/app/storage/test.sqlite3" => "/var/app/storage/test.sqlite3",
      "file:%2Fvar%2Fapp%2Fdb.sqlite3" => "/var/app/db.sqlite3",
      "file::memory:" => nil,
      "file::memory:?cache=shared" => nil,
      "file:%3Amemory%3A" => nil,
      "file:memdb1?mode=memory" => nil,
      "file:memdb1?mode=memory&cache=shared" => nil,
      "file:/var/app/db.sqlite3?mode=memory" => nil,
      "file:foo.sqlite3?cache=shared&mode=memory" => nil,
      "file:foo.sqlite3?mode=rw&mode=memory" => nil,
      "file:foo.sqlite3?mode=mem%6Fry" => nil,
      "file:foo.sqlite3?m%6Fde=memory" => nil,
      "file:a%00b.sqlite3?mode=memory" => nil,
      "file:" => nil,
      "file:?mode=rw" => nil,
      "file:///" => nil,
      "file://localhost" => nil,
      "file://localhost/" => nil,
      "file:///./" => nil,
      "file:%00hidden.sqlite3" => nil,
      "file://otherhost/var/app/db.sqlite3" => nil,
      "file://LocalHost/var/app/db.sqlite3" => nil,
      "file:foo.sqlite3?mode=MEMORY" => nil,
      "file:foo.sqlite3?mode" => nil,
      "file:foo.sqlite3?mode=" => nil,
      "file:foo.sqlite3?cache=SHARED" => nil
    }.each do |name, opened|
      actual = Mutineer::RailsWorkerDb.sqlite_lock_path(sqlite_db_config(name))
      if opened.nil?
        assert_nil actual, name
      else
        base = opened.start_with?("/") ? opened : File.expand_path(opened, root)
        assert_equal "#{base}-mutineer.lock", actual, name
      end
    end
  end

  # The fixed table above states the rule. This asks SQLite which file it
  # opened, so a parser drift fails here. It skips when the CLI is absent.
  # The table still runs.
  def test_sqlite_file_uri_lock_matches_the_file_sqlite_opens
    sqlite3 = sqlite3_cli
    skip "sqlite3 CLI is not installed" unless sqlite3

    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, "storage"))
      abs = File.join(dir, "app.sqlite3")
      bare = abs.delete_prefix("/")
      Dir.chdir(dir) do
        [
          "file:storage/test.sqlite3?mode=rwc",
          "file:storage/my%20db.sqlite3?mode=rwc",
          "file:storage/test.sqlite3?vfs=unix&mode=rwc",
          "file:a%00b.sqlite3?mode=rwc",
          "file:foo/../bar.sqlite3?mode=rwc",
          "file:./rel.sqlite3?mode=rwc",
          "file:pre%00mid.sqlite3?mode=rwc",
          "file:caf%C3%A9.sqlite3?mode=rwc",
          "file:#{abs}?mode=rwc",
          "file:///#{bare}?mode=rwc",
          "file:////#{bare}?mode=rwc",
          "file://localhost/#{bare}?mode=rwc",
          "file://localhost//#{bare}?mode=rwc",
          "file::memory:",
          "file:memdb1?mode=memory&cache=shared",
          "file:",
          "file:///",
          "file://otherhost/#{bare}?mode=rwc",
          "file:named.sqlite3?mode=rwc&mode=memory",
          "file:named.sqlite3?MODE=memory&mode=rwc",
          "file:widen.sqlite3?mode=ro&mode=rw",
          "file:widen.sqlite3?mode=rw&mode=rwc"
        ].each do |uri|
          opened = sqlite_cli_opened_file(sqlite3, uri)
          got = Mutineer::RailsWorkerDb.sqlite_uri_file(uri)
          if opened.nil?
            assert_nil got, uri
          else
            assert_equal sqlite_real_path(opened), sqlite_real_path(got), uri
          end
        end
      end
    end
  end

  # The memory flag is a Boolean, not nil, when the URI has no mode.
  def test_sqlite_uri_parts_memory_flag_is_a_boolean
    db = Mutineer::RailsWorkerDb

    assert_equal ["a.sqlite3", false], db.sqlite_uri_parts("file:a.sqlite3")
    assert_equal ["a.sqlite3", false], db.sqlite_uri_parts("file:a.sqlite3?mode=rwc")
    assert_equal ["a.sqlite3", true], db.sqlite_uri_parts("file:a.sqlite3?mode=memory")
  end

  def test_sqlite_file_uri_and_plain_path_share_a_lock_in_the_app_root
    Dir.mktmpdir do |tmp|
      # Rails.root is a real path, and so is the working directory after chdir.
      # The tmpdir is /var/... on macOS, which is a symlink to /private/var/...
      dir = File.realpath(tmp)
      Dir.chdir(dir) do
        saved = Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
        rails = Module.new
        rails.define_singleton_method(:root) { dir }
        Object.const_set(:Rails, rails)
        begin
          plain = Mutineer::RailsWorkerDb.sqlite_lock_path(sqlite_db_config("storage/test.sqlite3"))
          uri = Mutineer::RailsWorkerDb.sqlite_lock_path(sqlite_db_config("file:storage/test.sqlite3?mode=rwc"))
          expected = "#{File.join(dir, 'storage', 'test.sqlite3')}-mutineer.lock"
          assert_equal expected, plain
          assert_equal plain, uri
        ensure
          Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
          Object.const_set(:Rails, saved) if saved
        end
      end
    end
  end

  def test_sqlite_file_uri_does_not_use_rails_root
    saved = Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
    rails = Module.new
    rails.define_singleton_method(:root) { "/apps/shop" }
    Object.const_set(:Rails, rails)
    db = Mutineer::RailsWorkerDb
    assert_equal "#{File.expand_path('storage/test.sqlite3')}-mutineer.lock",
                 db.sqlite_lock_path(sqlite_db_config("file:storage/test.sqlite3"))
    assert_equal "/apps/shop/storage/test.sqlite3-mutineer.lock",
                 db.sqlite_lock_path(sqlite_db_config("storage/test.sqlite3"))
    assert_equal "/var/app/storage/test.sqlite3-mutineer.lock",
                 db.sqlite_lock_path(sqlite_db_config("file:/var/app/storage/test.sqlite3"))
  ensure
    Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
    Object.const_set(:Rails, saved) if saved
  end

  def test_sqlite_file_expands_against_rails_root
    saved = Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
    rails = Module.new
    rails.define_singleton_method(:root) { "/apps/shop" }
    Object.const_set(:Rails, rails)
    assert_equal "/apps/shop/storage/test.sqlite3",
                 Mutineer::RailsWorkerDb.sqlite_file(sqlite_db_config("storage/test.sqlite3"))
  ensure
    Object.send(:remove_const, :Rails) if Object.const_defined?(:Rails)
    Object.const_set(:Rails, saved) if saved
  end

  def test_sqlite_exclusive_lock_stops_when_another_process_holds_shared
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      lock = "#{base}-mutineer.lock"
      pid = spawn_sqlite_holder(lock, File::LOCK_SH)
      error = assert_raises(RuntimeError) do
        Mutineer::RailsWorkerDb.hold_sqlite_lock(lock, base, shared: false)
      end
      assert_equal "another Mutineer run is using #{base}", error.message
      assert Mutineer::RailsWorkerDb.provision_wrapped?(error)
    ensure
      stop_sqlite_holder(pid)
    end
  end

  def test_sqlite_exclusive_then_shared_lets_another_shared_lock_in
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      lock = "#{base}-mutineer.lock"
      db = Mutineer::RailsWorkerDb
      db.hold_sqlite_lock(lock, base, shared: false)
      db.hold_sqlite_lock(lock, base, shared: true)
      out, status = sqlite_lock_probe(lock)
      assert_equal 0, status.exitstatus, out
      assert_includes out, "shared=0 exclusive=false"
    end
  end

  def test_sqlite_second_path_names_both_paths
    Dir.mktmpdir do |dir|
      first = File.join(dir, "a.sqlite3-mutineer.lock")
      second = File.join(dir, "b.sqlite3-mutineer.lock")
      db = Mutineer::RailsWorkerDb
      db.hold_sqlite_lock(first, File.join(dir, "a.sqlite3"), shared: false)
      error = assert_raises(ArgumentError) do
        db.hold_sqlite_lock(second, File.join(dir, "b.sqlite3"), shared: false)
      end
      assert_includes error.message, first
      assert_includes error.message, second
    end
  end

  def test_sqlite_fork_close_keeps_the_parent_lock
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      lock = "#{base}-mutineer.lock"
      db = Mutineer::RailsWorkerDb
      db.hold_sqlite_lock(lock, base, shared: true)
      child = fork do
        db.forget_lock_connection_after_fork!
        exit!(db.instance_variable_get(:@sqlite_lock_file).nil? ? 0 : 1)
      end
      _, status = Process.wait2(child)
      assert_equal 0, status.exitstatus
      out, probe = sqlite_lock_probe(lock)
      assert_equal 0, probe.exitstatus, out
      assert_includes out, "exclusive=false"
    end
  end

  def test_sqlite_forget_twice_in_one_fork_keeps_the_parent_lock
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      lock = "#{base}-mutineer.lock"
      db = Mutineer::RailsWorkerDb
      db.hold_sqlite_lock(lock, base, shared: true)
      child = fork do
        db.forget_lock_connection_after_fork!
        db.forget_lock_connection_after_fork!
        exit! 0
      rescue StandardError
        exit! 1
      end
      _, status = Process.wait2(child)
      assert_equal 0, status.exitstatus
      out, probe = sqlite_lock_probe(lock)
      assert_equal 0, probe.exitstatus, out
      assert_includes out, "exclusive=false"
    end
  end

  def test_sqlite_lock_in_an_unwritable_directory_names_the_path
    skip "root ignores directory write permission" if Process.euid.zero?

    Dir.mktmpdir do |dir|
      locked = File.join(dir, "ro")
      Dir.mkdir(locked)
      File.chmod(0o555, locked)
      path = File.join(locked, "test.sqlite3-mutineer.lock")
      error = assert_raises(Errno::EACCES) do
        Mutineer::RailsWorkerDb.hold_sqlite_lock(path, File.join(locked, "test.sqlite3"), shared: false)
      end
      assert_includes error.message, path
    ensure
      File.chmod(0o755, locked) if locked && File.directory?(locked)
    end
  end

  def test_sqlite_existing_read_only_lock_file_opens
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      lock = "#{base}-mutineer.lock"
      File.write(lock, "")
      File.chmod(0o444, lock)
      Mutineer::RailsWorkerDb.hold_sqlite_lock(lock, base, shared: false)
      held = Mutineer::RailsWorkerDb.instance_variable_get(:@sqlite_lock_file)
      assert_equal lock, held.path
      refute held.closed?
    end
  end

  def test_sqlite_provision_takes_the_lock
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      config = sqlite_db_config(base)
      db = Mutineer::RailsWorkerDb
      with_sqlite_provision(config) { db.provision(2) }
      out, status = sqlite_lock_probe("#{base}-mutineer.lock")
      assert_equal 0, status.exitstatus, out
      assert_includes out, "shared=0 exclusive=false"
    end
  end

  # #332: each worker copies every declared SQLite file, so the run lock
  # covers each one, with a lock file beside it. Both are held shared after
  # provision, so worker daemons can join and another run cannot.
  def test_sqlite_provision_locks_every_declared_file
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      extra = File.join(dir, "extra.sqlite3")
      primary = SqliteConfig.new("primary", base, "sqlite3")
      configs = [primary, SqliteConfig.new("extra", extra, "sqlite3"), SqliteConfig.new("extra_alias", extra, "sqlite3")]
      with_sqlite_provision(primary, configs: configs) { Mutineer::RailsWorkerDb.provision(2) }

      [base, extra].each do |file|
        out, status = sqlite_lock_probe("#{file}-mutineer.lock")
        assert_equal 0, status.exitstatus, out
        assert_includes out, "shared=0 exclusive=false", file
      end
      assert_equal [extra], Mutineer::RailsWorkerDb.instance_variable_get(:@sqlite_database_locks).keys
    end
  end

  # AE7 in the unit suite: another run that holds the second file's lock
  # stops this run, and the message names that file.
  def test_sqlite_provision_stops_when_another_run_holds_a_second_file
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      extra = File.join(dir, "extra.sqlite3")
      pid = spawn_sqlite_holder("#{extra}-mutineer.lock", File::LOCK_SH)
      primary = SqliteConfig.new("primary", base, "sqlite3")
      configs = [primary, SqliteConfig.new("extra", extra, "sqlite3")]
      error = assert_raises(RuntimeError) do
        with_sqlite_provision(primary, configs: configs) { Mutineer::RailsWorkerDb.provision(2) }
      end
      assert_equal "another Mutineer run is using #{extra}", error.message
      assert Mutineer::RailsWorkerDb.provision_wrapped?(error)
    ensure
      stop_sqlite_holder(pid)
    end
  end

  # A worker daemon takes every lock shared; a mutant fork closes its copies
  # and never unlocks, so the parent's locks stay held.
  def test_sqlite_worker_and_fork_keep_every_file_lock
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      extra = File.join(dir, "extra.sqlite3")
      primary = SqliteConfig.new("primary", base, "sqlite3")
      configs = [primary, SqliteConfig.new("extra", extra, "sqlite3")]
      db = Mutineer::RailsWorkerDb
      with_sqlite_provision(primary, configs: configs) { db.prepare_worker! }
      child = fork do
        db.forget_lock_connection_after_fork!
        exit!(db.instance_variable_get(:@sqlite_database_locks).nil? ? 0 : 1)
      end
      _, status = Process.wait2(child)
      assert_equal 0, status.exitstatus
      out, probe = sqlite_lock_probe("#{extra}-mutineer.lock")
      assert_equal 0, probe.exitstatus, out
      assert_includes out, "shared=0 exclusive=false"
    end
  end

  # Rails 7.0 copies only the primary file group (#626), so it locks only
  # the primary.
  def test_sqlite_rails_70_takes_no_lock_for_other_files
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      extra = File.join(dir, "extra.sqlite3")
      primary = SqliteConfig.new("primary", base, "sqlite3")
      configs = [primary, SqliteConfig.new("extra", extra, "sqlite3")]
      with_sqlite_provision(primary, configs: configs, copies_every: false) { Mutineer::RailsWorkerDb.provision(2) }
      assert File.exist?("#{base}-mutineer.lock")
      refute File.exist?("#{extra}-mutineer.lock")
    end
  end

  # A SQLite file config that has no `_database=` (a custom config class)
  # cannot follow a worker copy: the run stops before any copy or mutant,
  # and the message names the config and its class.
  def test_a_config_class_without_database_writer_stops_the_routing
    custom = Struct.new(:name, :database, :adapter).new("archive", "/app/archive.sqlite3", "sqlite3")
    primary = SqliteConfig.new("primary", "/app/test.sqlite3", "sqlite3")
    db = Mutineer::RailsWorkerDb
    db.stub(:test_configs, [primary, custom]) do
      db.stub(:seed_worker_file, ->(*) { flunk "no copy before the check" }) do
        [-> { db.verify_configured_pools! }, -> { db.route_sqlite_configs(0, seed: true, shared: [], primary: "/app/test.sqlite3") }].each do |call|
          error = assert_raises(RuntimeError) { call.call }
          assert_includes error.message, "archive uses the database config class"
        end
      end
    end
    assert_equal "/app/test.sqlite3", primary.database, "no config was rewritten"
  end

  # A missing base file has no rows to copy: the worker starts empty, so
  # the stale worker file and its WAL and SHM files go. An existing base is
  # copied instead, and the base is never touched.
  def test_seed_worker_file_deletes_a_stale_copy_when_the_base_is_missing
    Dir.mktmpdir do |dir|
      base = File.join(dir, "extra.sqlite3")
      worker = File.join(dir, "extra-0.sqlite3")
      ["", "-wal", "-shm"].each { |suffix| File.write("#{worker}#{suffix}", "stale") }
      File.write(File.join(dir, "keep.sqlite3"), "other")
      db = Mutineer::RailsWorkerDb
      db.stub(:seed_from, ->(*) { flunk "nothing to copy" }) { db.seed_worker_file(base, worker) }
      ["", "-wal", "-shm"].each { |suffix| refute File.exist?("#{worker}#{suffix}"), suffix }
      assert File.exist?(File.join(dir, "keep.sqlite3"))
      refute File.exist?(base)

      File.write(base, "rows")
      copied = nil
      db.stub(:seed_from, ->(from, to) { copied = [from, to] }) { db.seed_worker_file(base, worker) }
      assert_equal [base, worker], copied
    end
  end

  # A SQLite file in a folder that does not exist yet: Rails would create
  # the folder on first connect, so the lock creates it too.
  def test_sqlite_lock_of_a_file_in_a_missing_folder_creates_the_folder
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      extra = File.join(dir, "later", "extra.sqlite3")
      primary = SqliteConfig.new("primary", base, "sqlite3")
      configs = [primary, SqliteConfig.new("extra", extra, "sqlite3")]
      with_sqlite_provision(primary, configs: configs) { Mutineer::RailsWorkerDb.provision(2) }
      assert File.exist?("#{extra}-mutineer.lock")
    end
  end

  def test_sqlite_provision_of_a_file_uri_locks_that_file
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      config = sqlite_db_config("file:#{base}?mode=rwc")
      db = Mutineer::RailsWorkerDb
      with_sqlite_provision(config) { db.provision(2) }
      out, status = sqlite_lock_probe("#{base}-mutineer.lock")
      assert_equal 0, status.exitstatus, out
      assert_includes out, "shared=0 exclusive=false"
    end
  end

  def test_sqlite_file_uri_stops_when_the_plain_file_is_locked
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      pid = spawn_sqlite_holder("#{base}-mutineer.lock", File::LOCK_SH)
      config = sqlite_db_config("file:#{base}?mode=ro")
      db = Mutineer::RailsWorkerDb
      error = assert_raises(RuntimeError) do
        with_sqlite_provision(config) { db.provision(1) }
      end
      assert_equal "another Mutineer run is using #{base}", error.message
      assert db.provision_wrapped?(error)
    ensure
      stop_sqlite_holder(pid)
    end
  end

  # A stand-in for an ActiveRecord SQLite config with this database name.
  def sqlite_db_config(database)
    Struct.new(:adapter, :database).new("sqlite3", database)
  end

  # Run a SQLite provision with `primary` as the primary config and
  # `configs` as the test environment. The pool check of #332 has its own
  # tests, so it is skipped here.
  def with_sqlite_provision(primary, configs: [primary], copies_every: true, &block)
    db = Mutineer::RailsWorkerDb
    db.stub(:available?, true) do
      db.stub(:current_adapter, "sqlite3") do
        db.stub(:primary_db_config, primary) do
          db.stub(:test_configs, configs) do
            db.stub(:verify_configured_pools!, nil) do
              db.stub(:copies_every_sqlite_file?, copies_every, &block)
            end
          end
        end
      end
    end
  end

  # Start a plain Ruby process that holds `mode` on `lock_path` until stopped.
  def spawn_sqlite_holder(lock_path, mode)
    read, write = IO.pipe
    pid = Process.spawn(RbConfig.ruby, "-e", <<~RUBY, out: write)
      file = File.open(#{lock_path.inspect}, File::RDONLY | File::CREAT, 0o644)
      ok = file.flock(File::LOCK_NB | #{mode})
      abort("busy") unless ok
      $stdout.puts "HELD"
      $stdout.flush
      sleep 60
    RUBY
    write.close
    line = read.gets
    read.close
    flunk("holder did not lock #{lock_path}: #{line.inspect}") unless line&.start_with?("HELD")
    pid
  end

  # Stop a holder from spawn_sqlite_holder and reap it.
  def stop_sqlite_holder(pid)
    return unless pid

    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  # Absolute path of sqlite3 on PATH, or nil. The URI oracle skips when this
  # is nil. The path is absolute so a later chdir cannot lose a relative PATH entry.
  def sqlite3_cli
    ENV["PATH"].split(File::PATH_SEPARATOR).each do |dir|
      bin = File.expand_path(File.join(dir, "sqlite3"))
      return bin if File.executable?(bin) && !File.directory?(bin)
    end
    nil
  end

  # `path` with symlinks in its directory resolved. SQLite reports the real
  # path of a file it opened (/private/var/... for a /var/... tmpdir on macOS),
  # and the working directory is the real path too, while an absolute path
  # given as-is keeps its symlinks. The file, and its directory, may not exist
  # yet, so resolve the nearest directory that does and keep the rest.
  def sqlite_real_path(path)
    existing = File.dirname(path)
    existing = File.dirname(existing) until File.directory?(existing)
    File.join(File.realpath(existing), path.delete_prefix(existing))
  end

  # The file SQLite opened for `uri`, or nil when it opened no shared file.
  # `quote(file)` wraps the path in single quotes. An empty quote is no file.
  def sqlite_cli_opened_file(sqlite3, uri)
    out, status = Open3.capture2e(sqlite3, uri, "SELECT quote(file) FROM pragma_database_list WHERE name='main';")
    return nil unless status.success?

    quoted = out.strip
    return nil if quoted.empty? || quoted == "''"
    return nil unless quoted.start_with?("'") && quoted.end_with?("'")

    quoted[1..-2].gsub("''", "'")
  end

  # From another process, try a shared then an exclusive lock; return what each gave.
  def sqlite_lock_probe(lock_path)
    Open3.capture2(RbConfig.ruby, "-e", <<~RUBY)
      file = File.open(#{lock_path.inspect}, File::RDONLY)
      shared = file.flock(File::LOCK_SH | File::LOCK_NB)
      exclusive = file.flock(File::LOCK_EX | File::LOCK_NB)
      $stdout.puts "shared=\#{shared.inspect} exclusive=\#{exclusive.inspect}"
    RUBY
  end

  # Rows from a client that only implements trilogy's each_hash.
  class HashRows
    def initialize(rows)
      @rows = rows
    end

    def each_hash
      @rows.each { |row| yield row }
    end
  end

  # Records SQL and answers the information_schema reads the row copy makes.
  class ScriptedMysql
    attr_reader :queries

    def initialize(tables:, columns:, foreign_keys:, auto_increment:, existing_tables: [], existing_keys: [], triggers: {})
      @queries = []
      @tables = tables
      @columns = columns
      @foreign_keys = foreign_keys
      @auto_increment = auto_increment
      @existing_tables = existing_tables
      @existing_keys = existing_keys
      @triggers = triggers
    end

    def query(sql)
      @queries << sql
      HashRows.new(rows_for(sql))
    end

    def escape(value)
      value.to_s.gsub("\\") { "\\\\" }.gsub("'", "''")
    end

    def rows_for(sql)
      if sql.include?("information_schema.TRIGGERS")
        @triggers.keys.map { |name| { "trigger_name" => name } }
      elsif (name = sql[/\ASHOW CREATE TRIGGER `[^`]+`\.`([^`]+)`/, 1])
        [{ "sql original statement" => "CREATE TRIGGER `#{name}`", "sql_mode" => @triggers[name],
           "collation_connection" => "utf8mb4_unicode_ci" }]
      elsif sql.include?("@@SESSION")
        [{ "sql_mode" => "STRICT_TRANS_TABLES", "collation" => "utf8mb4_0900_ai_ci" }]
      elsif sql.include?("REFERENCED_TABLE_NAME")
        @foreign_keys
      elsif sql.include?("CONSTRAINT_TYPE")
        @existing_keys
      elsif sql.include?("AUTO_INCREMENT")
        [{ "auto_increment" => @auto_increment }]
      elsif sql.include?("COLUMN_NAME")
        @columns
      elsif sql.include?("TABLE_NAME =")
        @existing_tables
      elsif sql.include?("TABLE_TYPE")
        @tables
      else
        []
      end
    end
  end

  # Run provision_postgres with `conn` as the maintenance session and no app.
  def provision_postgres_on(conn, base, slots:)
    db = Mutineer::RailsWorkerDb
    db.stub(:current_config_hash, { adapter: "postgresql", database: base }) do
      db.stub(:open_maintenance_connection, conn) do
        db.stub(:disconnect_app!, nil) { db.provision_postgres(slots) }
      end
    end
  end

  # In-memory session advisory locks for one key, so two sessions can race
  # without Postgres. It models sessions that never wait, as Mutineer's are:
  # the locks one session holds do not conflict, and each unlock releases one
  # lock of one mode.
  class PgLockBox
    def initialize
      @held = Hash.new { |hash, session| hash[session] = { exclusive: 0, shared: 0 } }
      @went_free = false
    end

    def try(session, mode)
      others = @held.reject { |who, _counts| who == session }.values
      return false if others.any? { |counts| counts[:exclusive].positive? }
      return false if mode == :exclusive && others.any? { |counts| counts[:shared].positive? }

      @held[session][mode] += 1
      true
    end

    def unlock(session, mode)
      return false unless @held[session][mode].positive?

      @held[session][mode] -= 1
      @went_free = true if free?
      true
    end

    # A closed session loses its locks. This is not counted as a free moment.
    def close(session)
      @held.delete(session)
    end

    def held_by(session)
      @held[session].dup
    end

    def free?
      @held.values.all? { |counts| counts.values.sum.zero? }
    end

    def went_free?
      @went_free
    end
  end

  # One session against a {PgLockBox}. Answers the advisory lock calls of
  # RailsWorkerDb and records the locks it holds at each copy statement.
  # `on_shared` makes the shared request fail: `:refuse`, `:raise`, or `:lose`
  # (the session is gone, so every later statement raises too).
  class LockPg
    attr_reader :held_at_copy

    Row = Struct.new(:value) do
      def getvalue(_row, _column)
        value
      end
    end

    def initialize(box, id, on_shared: nil)
      @box = box
      @id = id
      @on_shared = on_shared
      @closed = false
      @held_at_copy = []
    end

    def exec_params(sql, _params)
      raise "the connection was lost" if @lost

      got =
        case sql
        when /pg_try_advisory_lock_shared\(/ then try_shared
        when /pg_try_advisory_lock\(/ then @box.try(@id, :exclusive)
        when /pg_advisory_unlock\(/ then @box.unlock(@id, :exclusive)
        else raise "unexpected statement: #{sql}"
        end
      Row.new(got ? "t" : "f")
    end

    def exec(_sql)
      @held_at_copy << @box.held_by(@id)
      nil
    end

    def escape_literal(value)
      "'#{value}'"
    end

    def close
      @closed = true
      @box.close(@id)
    end

    def closed?
      @closed
    end

    private

    def try_shared
      raise "the query was cancelled" if @on_shared == :raise
      lose_session if @on_shared == :lose

      @on_shared != :refuse && @box.try(@id, :shared)
    end

    # A lost session holds no lock, as when the server ends it.
    def lose_session
      @lost = true
      @box.close(@id)
      raise "the connection was lost"
    end
  end

  # In-memory GET_LOCK / RELEASE_LOCK so two sessions can race without MySQL.
  class LockBox
    def initialize
      @owner = {}
      @went_empty = false
    end

    def get(owner, name)
      return false if @owner.key?(name) && @owner[name] != owner

      @owner[name] = owner
      true
    end

    def release(owner, name)
      @owner.delete(name) if @owner[name] == owner
      @went_empty = true if @owner.none? { |_held, who| who == owner }
    end

    def held_by(owner)
      @owner.select { |_name, who| who == owner }.keys
    end

    def went_empty?
      @went_empty
    end
  end

  # One session against a {LockBox}. Result rows use trilogy's each_hash.
  class LockMysql
    def initialize(box, id)
      @box = box
      @id = id
    end

    def query(sql)
      if sql.include?("GET_LOCK")
        name = sql[/GET_LOCK\('([^']*)'/, 1]
        got = @box.get(@id, name)
        HashRows.new([{ "got" => got ? "1" : "0" }])
      elsif sql.include?("RELEASE_LOCK")
        name = sql[/RELEASE_LOCK\('([^']*)'/, 1]
        @box.release(@id, name)
        HashRows.new([])
      else
        HashRows.new([])
      end
    end

    def escape(value)
      value.to_s.gsub("'", "''")
    end
  end
  # Answers SELECT VERSION() with a fixed text, or raises a given error, and
  # refuses every GET_LOCK. Records each query and whether it was closed.
  class VersionMysql
    attr_reader :queries

    def initialize(version)
      @version = version
      @queries = []
      @closed = false
    end

    def query(sql)
      @queries << sql
      if sql.include?("VERSION()")
        raise @version if @version.is_a?(Exception)

        HashRows.new([{ "version" => @version }])
      elsif sql.include?("GET_LOCK")
        HashRows.new([{ "got" => "0" }])
      else
        HashRows.new([])
      end
    end

    def escape(value)
      value.to_s.gsub("'", "''")
    end

    def close
      @closed = true
    end

    def closed?
      @closed
    end
  end

  # Grants every GET_LOCK, fails the worker database copy, and raises on
  # RELEASE_LOCK the way a lost MySQL session does. Records each query and whether it was closed.
  class LostSessionMysql
    attr_reader :queries

    def initialize
      @closed = false
      @queries = []
    end

    def query(sql)
      @queries << sql
      if sql.include?("VERSION()")
        HashRows.new([{ "version" => "8.0.36" }])
      elsif sql.include?("GET_LOCK")
        HashRows.new([{ "got" => "1" }])
      elsif sql.include?("RELEASE_LOCK")
        raise "Lost connection to MySQL server during query"
      elsif sql.match?(/information_schema|DROP DATABASE|CREATE DATABASE/)
        raise "the copy failed"
      else
        HashRows.new([])
      end
    end

    def escape(value)
      value.to_s.gsub("'", "''")
    end

    def close
      @closed = true
    end

    def closed?
      @closed
    end
  end
end
