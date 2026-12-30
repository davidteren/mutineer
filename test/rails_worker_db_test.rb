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
    assert_includes error.message, 'worker-DB isolation does not support adapter "mysql" yet'
  end

  def test_per_worker_config_rejects_memory_database
    assert_raises(NotImplementedError) do
      Mutineer::RailsWorkerDb.per_worker_config({ adapter: "sqlite3", database: ":memory:" }, 0)
    end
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
    db.forget_mysql_base_config
    db.instance_variable_set(:@mysql_held_locks, nil)
    db.instance_variable_set(:@lock_connection, nil)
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
                 "--daemon needs MySQL 8.0 or later. Pass --no-daemon (or daemon: false) to stay serial.",
                 error.message
    assert conn.closed?
    assert(conn.queries.none? { |sql| sql.match?(/GET_LOCK|DROP DATABASE|CREATE DATABASE/) })
  end

  def test_provision_mysql_warns_once_on_mariadb
    error = nil
    _out, err = capture_io { error = provision_mysql_against(VersionMysql.new("10.11.6-MariaDB")) }
    assert_equal "another Mutineer run is using app_test", error.message
    assert_equal 1, err.scan("server version 10.11.6-MariaDB is not tested with --daemon").size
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
    db.stub(:routing_config_hash, {}) do
      db.stub(:declared_primary_config, Object.new) do
        assert_equal({ "names" => %w[primary cable legacy], "primary" => "primary", "hash_route" => false },
                     db.database_names)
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

  # #673: the fork changes the declared config in place and connects from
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

  # Fake Active Record pools for the tripwire tests: primary and cable
  # connected, queue idle. Yields the fake and RailsWorkerDb.
  def with_fake_pools(version: "7.2.3")
    saved = Object.send(:remove_const, :ActiveRecord) if Object.const_defined?(:ActiveRecord)
    config = Struct.new(:name, :database, :adapter) do
      def replica? = name.end_with?("_replica")
      def configuration_hash = { adapter: adapter, database: database }
      def _database=(value)
        self.database = value
      end
    end
    owner = Struct.new(:connection_name)
    pool_struct = Struct.new(:db_config, :pool_config, :connected) do
      def connected? = connected
    end
    fake = Struct.new(:pools, :configs).new([], [])
    fake.define_singleton_method(:pool) do |name, database, klass, connected:, declared: true|
      db_config = config.new(name, database, "sqlite3")
      configs << db_config if declared && configs.none? { |c| c.name == name }
      pool_struct.new(db_config, owner.new(klass), connected)
    end
    fake.pools.push(fake.pool("primary", "storage/test.sqlite3", "ActiveRecord::Base", connected: true),
                    fake.pool("cable", "storage/cable.sqlite3", "CableRecord", connected: true),
                    fake.pool("queue", "storage/queue.sqlite3", "QueueRecord", connected: false))
    handler = Object.new
    handler.define_singleton_method(:connection_pool_list) { |role| role == :all ? fake.pools : [] }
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
    yield fake, Mutineer::RailsWorkerDb
  ensure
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
          db.stub(:verify_connection!, nil) { db.after_fork(0) }
        end
      end
    end
    assert_nil seen
    assert_empty db.instance_variable_get(:@mysql_held_locks)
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
      db.stub(:available?, true) do
        db.stub(:current_adapter, "sqlite3") do
          db.stub(:primary_db_config, config) { db.provision(2) }
        end
      end
      out, status = sqlite_lock_probe("#{base}-mutineer.lock")
      assert_equal 0, status.exitstatus, out
      assert_includes out, "shared=0 exclusive=false"
    end
  end

  def test_sqlite_provision_of_memory_takes_no_lock
    [":memory:", "file::memory:?cache=shared", "file:memdb1?mode=memory&cache=shared"].each do |name|
      config = sqlite_db_config(name)
      db = Mutineer::RailsWorkerDb
      db.stub(:available?, true) do
        db.stub(:current_adapter, "sqlite3") do
          db.stub(:primary_db_config, config) { db.provision(2) }
        end
      end
      assert_nil db.instance_variable_get(:@sqlite_lock_file), name
    end
  end

  def test_sqlite_provision_of_a_file_uri_locks_that_file
    Dir.mktmpdir do |dir|
      base = File.join(dir, "test.sqlite3")
      config = sqlite_db_config("file:#{base}?mode=rwc")
      db = Mutineer::RailsWorkerDb
      db.stub(:available?, true) do
        db.stub(:current_adapter, "sqlite3") do
          db.stub(:primary_db_config, config) { db.provision(2) }
        end
      end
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
        db.stub(:available?, true) do
          db.stub(:current_adapter, "sqlite3") do
            db.stub(:primary_db_config, config) { db.provision(1) }
          end
        end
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
