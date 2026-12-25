# frozen_string_literal: true

require "digest"
require "fileutils"
require "uri"
require_relative "redaction"

module Mutineer
  # Per-worker database isolation for the daemon path.
  #
  # Loaded APP-SIDE by {DaemonServer} (a sibling gem file, pulled in by absolute
  # path so it bypasses the app bundle, the same trick {DaemonClient} uses to run
  # `daemon_server.rb` under a bundle that has no mutineer). It uses the app's
  # OWN already-booted ActiveRecord and NEVER `require "active_record"`: every
  # method that touches AR first confirms {available?}, so the daemon core stays
  # framework-agnostic and the gem keeps its zero-runtime-dependency promise.
  #
  # Isolation model: each parallel worker gets its OWN database so concurrent
  # forks cannot clobber each other's transactional fixtures. {after_fork} runs
  # inside a freshly-forked child and points that child's connection at the
  # worker's database BEFORE any test loads.
  #
  # SQLite copies the base file on a slot's first use ({after_fork} with
  # `seed: true`). Postgres and MySQL copy once, before any worker daemon starts
  # ({provision}). A later fork only connects. Both servers roll back a killed
  # fork's open transaction, so the SQLite re-seed after `error` or `timeout` is
  # skipped. Rows a test commits outside a transaction stay in the slot.
  #
  # MySQL has no template database. Each slot is created empty, the app schema
  # is loaded with ActiveRecord::Tasks::DatabaseTasks, and rows are copied
  # table by table. `mysql2` and `trilogy` are accepted. Any other adapter
  # raises NotImplementedError rather than routing at a database that does not exist.
  module RailsWorkerDb
    # Postgres cuts an unquoted identifier at this many bytes.
    POSTGRES_NAME_LIMIT = 63
    # MySQL rejects a database name longer than this many bytes. The shortening
    # rule matches Postgres. A byte limit stays inside the 64-character limit.
    MYSQL_NAME_LIMIT = 64
    # How many worker daemons can hold a lock at once. MySQL GET_LOCK is
    # exclusive, so each daemon takes one name from this pool. A separate guard
    # name covers the handoff and is not one of these slots.
    MYSQL_LOCK_SLOTS = 256
    # Actions information_schema may report for a foreign key. Anything else is
    # rejected so a bad row cannot change the ALTER TABLE statement.
    MYSQL_REFERENTIAL_ACTIONS = ["CASCADE", "SET NULL", "SET DEFAULT", "RESTRICT", "NO ACTION"].freeze
    # TLS and timeout keys from the app's MySQL config that reach the
    # maintenance client unchanged. ActiveRecord passes them to the client the
    # same way. The first group is mysql2's, the second trilogy's. Each client
    # ignores the other's keys.
    MYSQL_CLIENT_KEYS = %i[
      connect_timeout read_timeout write_timeout
      ssl_mode sslkey sslcert sslca sslcapath sslcipher sslverify get_server_public_key
      ssl ssl_ca ssl_capath ssl_cert ssl_key ssl_cipher ssl_crl ssl_crlpath
      tls_ciphersuites tls_min_version tls_max_version
    ].freeze
    # Infix that keeps a worker database off Rails' own `<base>-<n>` names.
    WORKER_NAME_MARK = "-mutineer-"
    # Suffix of the SQLite run lock beside the base database file.
    # The file stays. The kernel frees the lock when the last holder exits.
    SQLITE_LOCK_SUFFIX = "-mutineer.lock"
    # Database we connect to while the test database is a template. Advisory
    # locks are per database, so every run must take them here, not on a slot.
    MAINTENANCE_DATABASE = "postgres"
    # Server catalogs a worker copy must never drop, even if a name bug
    # produced one of them.
    RESERVED_DATABASES = %w[postgres template0 template1].freeze
    # Rails keys copied onto the maintenance `PG::Connection`. `database` is
    # not here: that session always uses {MAINTENANCE_DATABASE}. `username` is
    # Rails' spelling of libpq `user`. Anything else (adapter, variables,
    # schema_search_path) is a Rails setting and would make libpq reject the
    # connection.
    LIBPQ_CONNECTION_KEYS = {
      host: :host,
      hostaddr: :hostaddr,
      port: :port,
      user: :user,
      username: :user,
      password: :password,
      service: :service,
      sslmode: :sslmode,
      sslcert: :sslcert,
      sslkey: :sslkey,
      sslrootcert: :sslrootcert,
      sslcrl: :sslcrl,
      sslcompression: :sslcompression,
      ssl_min_protocol_version: :ssl_min_protocol_version,
      ssl_max_protocol_version: :ssl_max_protocol_version,
      connect_timeout: :connect_timeout,
      client_encoding: :client_encoding,
      options: :options,
      application_name: :application_name,
      fallback_application_name: :fallback_application_name,
      keepalives: :keepalives,
      keepalives_idle: :keepalives_idle,
      keepalives_interval: :keepalives_interval,
      keepalives_count: :keepalives_count,
      channel_binding: :channel_binding,
      gssencmode: :gssencmode,
      krbsrvname: :krbsrvname,
      gsslib: :gsslib,
      requiressl: :requiressl,
      target_session_attrs: :target_session_attrs
    }.freeze

    # Another Mutineer run holds the run lock of this database. The daemon
    # reports it as kind `locked`, so the run stops and never takes the
    # one-worker fallback (that worker takes no lock). A subclass of
    # RuntimeError, so the rescues that read a provision failure still match.
    class RunLocked < RuntimeError; end

    # Raise {RunLocked} for `base`. Every lock site calls this, so the class
    # and the text have one source.
    #
    # @param base [String] the database or file the other run holds.
    # @return [void]
    # @raise [RunLocked] always.
    def self.run_locked!(base) = raise(RunLocked, "another Mutineer run is using #{base}")

    # True when the app has ActiveRecord loaded. The only condition under which
    # any other method here may touch AR. Never triggers an autoload/require of
    # AR itself.
    #
    # @return [Boolean]
    def self.available?
      defined?(ActiveRecord::Base) ? true : false
    end

    # Derive a per-worker SQLite path by inserting `-<worker>` before the
    # extension. Pure string transform (no AR). `storage/test.sqlite3`, worker
    # 1 -> `storage/test-1.sqlite3`.
    #
    # @param database [String] the base database path.
    # @param worker [Integer] the worker slot index (0..N-1).
    # @return [String] the per-worker database path.
    def self.worker_database_path(database, worker)
      ext = File.extname(database)
      "#{database.delete_suffix(ext)}-#{worker}#{ext}"
    end

    # Worker database name: `<base>-mutineer-<slot>`. When that is longer than
    # `limit` bytes, the base is shortened on a character boundary and a hash
    # of the full base is added so two slots, and two long bases that share a
    # prefix, stay distinct.
    #
    # @param base [String] the test database name.
    # @param slot [Integer] the worker slot index.
    # @param limit [Integer] maximum name length in bytes.
    # @return [String] a name of at most `limit` bytes, or the hash suffix
    #   alone when that suffix itself exceeds the limit.
    def self.worker_database_name(base, slot, limit)
      suffix = "#{WORKER_NAME_MARK}#{slot}"
      full = "#{base}#{suffix}"
      return full if full.bytesize <= limit

      hash = Digest::SHA256.hexdigest(base)[0, 8]
      tail = "-#{hash}#{suffix}"
      room = limit - tail.bytesize
      "#{utf8_prefix(base, room)}#{tail}"
    end

    # Postgres worker database name. See {worker_database_name}.
    #
    # @param base [String] the test database name.
    # @param slot [Integer] the worker slot index.
    # @return [String] a name of at most {POSTGRES_NAME_LIMIT} bytes.
    def self.postgres_worker_database(base, slot)
      worker_database_name(base, slot, POSTGRES_NAME_LIMIT)
    end

    # MySQL worker database name. See {worker_database_name}.
    #
    # @param base [String] the test database name.
    # @param slot [Integer] the worker slot index.
    # @return [String] a name of at most {MYSQL_NAME_LIMIT} bytes.
    def self.mysql_worker_database(base, slot)
      worker_database_name(base, slot, MYSQL_NAME_LIMIT)
    end

    # Leading characters of `text` that fit in `max_bytes`. Stops before a
    # character that would cross the limit, so a multibyte name stays valid
    # text. PostgreSQL and MySQL count identifier length in bytes.
    #
    # @param text [String]
    # @param max_bytes [Integer]
    # @return [String]
    def self.utf8_prefix(text, max_bytes)
      return "" if max_bytes <= 0

      source = text.to_s
      return source if source.bytesize <= max_bytes

      kept = +""
      source.each_char do |char|
        break if kept.bytesize + char.bytesize > max_bytes

        kept << char
      end
      kept
    end

    # True when `name` is one of this run's exact worker database names.
    # Equality only: a SQL `LIKE` would treat `_` in the base as a wildcard,
    # so `my_app_test-mutineer-1` must not match base `myXappXtest`.
    # `limit` defaults to the Postgres limit so existing callers stay valid.
    #
    # @param base [String] the test database name.
    # @param name [String] a database name we might drop.
    # @param slots [Integer] how many worker slots this run owns.
    # @param limit [Integer] name limit in bytes. {POSTGRES_NAME_LIMIT} or {MYSQL_NAME_LIMIT}.
    # @return [Boolean]
    def self.owned_database?(base, name, slots:, limit: POSTGRES_NAME_LIMIT)
      (0...slots).any? { |slot| worker_database_name(base, slot, limit) == name }
    end

    # True when `name` is a database this tool may drop. It must be the exact
    # name {postgres_worker_database} would build for `base` and the slot
    # written at the end of `name`. The source database, a server catalog, and
    # any other name are refused.
    #
    # @param base [String] the test database name.
    # @param name [String] a database name we might drop.
    # @return [Boolean]
    def self.worker_database_name?(base, name)
      return false if base.nil? || name.nil?

      text = name.to_s
      source = base.to_s
      return false if text.empty? || text == source
      return false if RESERVED_DATABASES.include?(text)

      slot = text[/#{Regexp.escape(WORKER_NAME_MARK)}(\d+)\z/, 1]
      return false unless slot

      postgres_worker_database(source, Integer(slot, 10)) == text
    end

    # Build the AR connection config for one worker from the app's current
    # test config. SQLite, Postgres, and MySQL (mysql2 or trilogy) get a
    # per-worker database name. Anything else raises.
    #
    # @param worker [Integer] the worker slot index.
    # @return [Hash] a symbol-keyed AR configuration hash for the worker database.
    # @raise [NotImplementedError] when the adapter has no worker database yet, or the database is in-memory.
    def self.worker_db_config(worker)
      per_worker_config(routing_config_hash, worker)
    end

    # Config used to name a worker database. MySQL schema load points
    # ActiveRecord at the last slot. Coverage forks must keep the original test
    # database, or the next name is nested and was never created.
    #
    # @return [Hash]
    def self.routing_config_hash
      @mysql_base_config || current_config_hash
    end

    # Remember the test database config before schema load switches the connection.
    #
    # @param config_hash [Hash]
    # @return [void]
    def self.remember_mysql_base_config(config_hash)
      @mysql_base_config = config_hash.transform_keys(&:to_sym)
      nil
    end

    # Drop the remembered MySQL test config. The next route reads ActiveRecord again.
    #
    # @return [void]
    def self.forget_mysql_base_config
      @mysql_base_config = nil
    end

    # Pure config shaping (no AR): swap in the worker database name.
    # SQLite keeps {worker_database_path}. Postgres uses {postgres_worker_database}.
    # MySQL (`mysql2` or `trilogy`) uses {mysql_worker_database}.
    #
    # @param config_hash [Hash] a connection config hash (symbol or string keys).
    # @param worker [Integer] the worker slot index.
    # @return [Hash] the per-worker config (symbol keys), database swapped.
    # @raise [NotImplementedError] for an in-memory database, an empty name, or an adapter other than SQLite, Postgres, or MySQL.
    def self.per_worker_config(config_hash, worker)
      hash     = config_hash.transform_keys(&:to_sym)
      adapter  = hash[:adapter].to_s
      database = hash[:database].to_s
      if database.empty? && postgres_adapter?(adapter)
        database = database_name_from_url(hash[:url])
      end
      if database.empty? || database == ":memory:"
        raise NotImplementedError,
              "worker-DB isolation needs a file or named database (got #{database.inspect})."
      end

      name =
        if sqlite_adapter?(adapter)
          worker_database_path(database, worker)
        elsif postgres_adapter?(adapter)
          postgres_worker_database(database, worker)
        elsif mysql_adapter?(adapter)
          mysql_worker_database(database, worker)
        else
          raise NotImplementedError,
                "worker-DB isolation does not support adapter #{adapter.inspect} yet."
        end
      hash.merge(database: name)
    end

    # Create each worker database before any worker daemon starts.
    # SQLite takes the run lock and copies files on first use. Postgres drops and
    # recreates each exact slot name from the test database. MySQL creates each
    # slot, loads the schema, and copies rows. The caller must be the only
    # daemon connected to that test database.
    #
    # @param slots [Integer] how many worker slots to create (0..slots-1).
    # @return [void]
    # @raise [NotImplementedError] for an adapter other than SQLite, Postgres, or MySQL,
    #   and for a SQLite primary with no file (in memory, blank, or a memory URI).
    #   A fork could not copy it, so the run stops here, before coverage.
    # @raise [RunLocked] when another run holds the lock.
    # @raise [RuntimeError] when the copy cannot be made,
    #   or (on a SQLite primary) a registered SQLite pool is an inline hash or a
    #   `file:` name, or a SQLite file config has a class with no `_database=`,
    #   so no worker can copy it (#332).
    def self.provision(slots)
      return unless available?

      count = Integer(slots)
      return if count < 1
      if sqlite_adapter?(current_adapter)
        verify_configured_pools!
        # A primary with no file to lock has no file to copy. {after_fork}
        # would refuse it in the first mutant fork, after coverage capture.
        # The pool check above owns a `file:` name for a disk file (#626).
        primary = primary_db_config
        unless sqlite_lock_base(primary)
          raise NotImplementedError,
                "worker-DB isolation needs a file or named database (got #{primary.database.to_s.inspect})."
        end

        provision_sqlite
        return
      end

      if postgres_adapter?(current_adapter)
        provision_postgres(count)
        return
      end
      if mysql_adapter?(current_adapter)
        provision_mysql(count)
        return
      end

      raise NotImplementedError,
            "worker-DB isolation does not support adapter #{current_adapter.inspect} yet."
    end

    # Take the SQLite run lock for this process.
    # Ask for it alone, then share it so worker daemons can join.
    # A failed share raises the same message as a failed exclusive request.
    #
    # @return [void]
    # @raise [RuntimeError] when another run holds the lock.
    # @raise [SystemCallError] when the lock file cannot be opened.
    def self.provision_sqlite
      config = primary_db_config
      base = sqlite_lock_base(config)
      return unless base

      lock = "#{base}#{SQLITE_LOCK_SUFFIX}"
      hold_sqlite_lock(lock, base, shared: false)
      hold_sqlite_database_locks(base, shared: false)
      hold_sqlite_database_locks(base, shared: true)
      hold_sqlite_lock(lock, base, shared: true)
    end

    # Take the run lock of every other SQLite file database of the test
    # environment, beside the primary's lock (#332). Each worker copies those
    # files, so two runs that name one file would share its worker copies.
    # Each file has its own `<file>-mutineer.lock`, opened once and kept, so a
    # change from exclusive to shared happens on one open file, as for the
    # primary. The lock also covers a file in `shared_databases`: the first
    # daemon does not get those names. shortcut: two runs that share only
    # such a file cannot run together, #626.
    #
    # @param primary [String] the primary's file. {hold_sqlite_lock} holds its lock.
    # @param shared [Boolean] a shared lock when true, an exclusive one when false.
    # @return [void]
    # @raise [RuntimeError] when another run holds a conflicting lock.
    # @raise [SystemCallError] when a lock file cannot be opened.
    def self.hold_sqlite_database_locks(primary, shared:)
      return unless copies_every_sqlite_file?

      @sqlite_database_locks ||= {}
      files = declared_sqlite_files
      # One lock per physical file, as route_sqlite_configs groups them.
      primary_identity = database_file_identity(primary)
      files = files.uniq { |file| database_file_identity(file) }.reject { |file| database_file_identity(file) == primary_identity }
      files.each do |file|
        # Rails creates a missing folder on first connect; the lock needs it first.
        FileUtils.mkdir_p(File.dirname(file))
        lock = (@sqlite_database_locks[file] ||= File.open("#{file}#{SQLITE_LOCK_SUFFIX}", File::RDONLY | File::CREAT, 0o644))
        next if lock.flock((shared ? File::LOCK_SH : File::LOCK_EX) | File::LOCK_NB)

        run_locked!(file)
      end
    end

    # Take the shared run lock. Worker daemons call this at boot. They do not
    # create databases. Postgres and MySQL also drop this process's connection
    # to the test database. SQLite only takes the lock: the file copy still
    # happens in {after_fork}.
    #
    # @return [void]
    # @raise [RuntimeError] when another run holds the exclusive lock.
    # @raise [SystemCallError] when the SQLite lock file cannot be opened.
    def self.prepare_worker!
      return unless available?
      if sqlite_adapter?(current_adapter)
        prepare_sqlite_worker!
        return
      end

      if mysql_adapter?(current_adapter)
        prepare_mysql_worker!
        return
      end
      return unless postgres_adapter?(current_adapter)

      hash = current_config_hash
      base = source_database_name!(hash)
      conn = open_maintenance_connection(hash, base)
      begin
        locked = try_lock(conn, base, shared: true)
      rescue StandardError
        close_quietly(conn)
        raise
      end
      unless locked
        conn.close
        run_locked!(base)
      end

      @lock_connection = conn
      disconnect_app!
    end

    # Take the shared SQLite run lock. A worker daemon calls this at boot.
    # No file means there is nothing to lock (blank, `:memory:`, or a memory URI).
    #
    # @return [void]
    # @raise [RuntimeError] when another run holds the exclusive lock.
    # @raise [SystemCallError] when the lock file cannot be opened.
    def self.prepare_sqlite_worker!
      config = primary_db_config
      base = sqlite_lock_base(config)
      return unless base

      hold_sqlite_lock("#{base}#{SQLITE_LOCK_SUFFIX}", base, shared: true)
      hold_sqlite_database_locks(base, shared: true)
    end

    # Point `ActiveRecord::Base` at one worker database, in a fork. Postgres
    # and MySQL only connect: the slot was copied at {provision}.
    #
    # The test config of the primary's database ({declared_primary_config}) is
    # changed in place (`_database=`), as Rails does for its own parallel
    # tests, and the pool is built from that object. A `connects_to` in the
    # primary class that runs later in this fork (a class a test loads, or a
    # mutated file) resolves to the same object, so it keeps the worker
    # database (#621, #673). Only the fork's copy of the config changes: the
    # daemon keeps the base name. A replica config is not changed (#628, #694).
    #
    # A primary that no test config declares (an inline hash or URL), one whose
    # declared config has other settings, or a config class that is not a
    # HashConfig, connects from a new hash.
    # shortcut: a later `connects_to` then leaves the worker database, and the
    # mutant scores `error` in a parallel run, #627, #695. The tool warns
    # before the run ({database_names}, "hash_route").
    #
    # @param slot [Integer] the worker slot index.
    # @return [void]
    def self.connect(slot)
      config = worker_db_config(slot)
      @routed_config = config
      # Read the target here: no pool exists between the two calls at the end.
      target = declared_primary_config(config.except(:database, :url))
      # A later reload can move ActiveRecord::Base onto another config.
      # Reconnect uses this name, not the name after the reload.
      @routed_config_name = target&.name
      unless target
        ActiveRecord::Base.establish_connection(config)
        return
      end

      target._database = config.fetch(:database)
      # Remove first: with the same config object, Rails keeps the old pool.
      ActiveRecord::Base.remove_connection
      ActiveRecord::Base.establish_connection(target)
      nil
    end

    # The primary's declared config that {connect} points at a worker
    # database: a Rails `HashConfig` (a URL config is one too), not a replica,
    # for the active database, whose settings apart from the database equal
    # `settings`. A config that lacks a setting the connection has (a
    # `schema_search_path`, a `username`) would drop it. nil for an inline
    # hash, an app's own config class, or other settings (#695).
    #
    # @param settings [Hash{Symbol => Object}] the active connection's settings, without `:database` and `:url`.
    # @return [ActiveRecord::DatabaseConfigurations::HashConfig, nil]
    def self.declared_primary_config(settings)
      base = database_key(primary_db_config)
      name = primary_database_name
      declared = test_configs.select do |c|
        c.is_a?(ActiveRecord::DatabaseConfigurations::HashConfig) && !c.replica? && database_key(c) == base &&
          c.configuration_hash.transform_keys(&:to_sym).except(:database, :url) == settings
      end
      declared.find { |c| c.name == name } || declared.first
    end

    # After a full reload, connect the config of the first route again when a
    # class body moved `ActiveRecord::Base` off the worker database, or when
    # the reload left an inline hash pool. A hash pool cannot be copied per
    # worker ({refused_sqlite_pool?}). The reconnect uses the declared
    # {HashConfig}, the same object {connect} uses, so a later `connects_to`
    # keeps the worker database. A second {after_fork} would build a new name
    # from the current config.
    #
    # @return [void]
    # @raise [StandardError] when the connection cannot be verified.
    def self.route_again
      return unless available? && @routed_config

      wanted = @routed_config[:database].to_s
      config = ActiveRecord::Base.connection_db_config
      return if config.database.to_s == wanted && declared_config?(config)

      reconnect_routed!(wanted)
    end

    # Point `ActiveRecord::Base` at the stored worker database through the
    # config the first route used. An app with no declared config connects
    # from the stored hash, as {connect} does. The name is the one stored
    # then: a reload can move `ActiveRecord::Base` onto another config.
    #
    # @param wanted [String] the worker database from the first route.
    # @return [void]
    # @raise [StandardError] when the connection cannot be verified.
    def self.reconnect_routed!(wanted)
      declared = test_configs.select { |item| item.is_a?(hash_config_class) && !item.replica? }
      target = @routed_config_name && declared.find { |item| item.name == @routed_config_name }
      if target
        target._database = wanted
        ActiveRecord::Base.remove_connection
        ActiveRecord::Base.establish_connection(target)
      else
        ActiveRecord::Base.establish_connection(@routed_config)
      end
      verify_connection!
    end

    # True when `config` is one of the test environment's declared configs.
    # An inline `establish_connection` hash is a different object.
    #
    # @param config [Object] the pool's database config.
    # @return [Boolean]
    def self.declared_config?(config)
      config.is_a?(hash_config_class) && test_configs.include?(config)
    end

    # The Rails class of a database.yml entry. Stubbed in unit tests.
    #
    # @return [Class]
    def self.hash_config_class
      ActiveRecord::DatabaseConfigurations::HashConfig
    end

    # The database config names the test environment declares, the primary
    # (the config `ActiveRecord::Base` uses), and the names each worker copies.
    # On a SQLite primary (Rails 7.1 or later), each worker copies every file database.
    # On Postgres and MySQL, it copies only the primary. The tool counts the names that are neither
    # copied nor in `shared_databases`: any such name means one worker.
    #
    # A config with `database_tasks: false` counts: workers would share it like
    # any other. A replica does not, as before: it reads another config's database.
    # No rescue: a failure must reach the tool, which then keeps one worker.
    #
    # @return [Hash{String => Object}] "names" (Array<String>), "primary"
    #   (String), "copied" (Array<String>), and "hash_route" (Boolean): true
    #   when the primary has no {declared_primary_config}, so a `connects_to`
    #   can move a worker back to the base database, and the tool warns (#695).
    def self.database_names
      configs = test_configs.reject(&:replica?)
      primary = primary_database_name
      copied  = [primary]
      # Keep Rails 7.0's conservative one-worker policy for several databases (#626).
      # A file in `shared_databases` is listed here too; the tool takes those
      # names out, and the workers keep it on its base file.
      copied |= configs.select { |c| sqlite_file_config?(c) }.map(&:name) if copies_every_sqlite_file?
      hash_route = declared_primary_config(routing_config_hash.except(:database, :url)).nil?
      { "names" => configs.map(&:name), "primary" => primary, "copied" => copied, "hash_route" => hash_route }
    end

    # True when each worker copies every SQLite file database, not only the
    # primary: a SQLite primary on Rails 7.1 or later (#332). The SQLite pool
    # checks of {verify_routing!} run on a SQLite primary only.
    #
    # @return [Boolean]
    def self.copies_every_sqlite_file?
      sqlite_adapter?(current_adapter) && ActiveRecord.version >= Gem::Version.new("7.1")
    end

    # Labels of the registered pools that a worker cannot point at its own
    # copy (#337): a pool of another class whose database is the primary's
    # (a second class on the primary config), or is no declared test
    # database (an inline `establish_connection` hash or URL). The label is
    # `<class> (<database>)`, with the config's database value; the tool
    # hides a password in it before it prints the label. A pool of
    # `ActiveRecord::Base` in another role is not listed: a replica of the
    # primary is not used in a transactional test, and
    # {touched_outside_databases} scores a fork that used one. On a SQLite
    # primary, a pool that follows the worker copy is not listed, and neither
    # is a SQLite pool the run refuses at {provision} (#332).
    #
    # No rescue: the daemon reports a failure, and the tool then keeps one worker.
    #
    # @return [Array<String>]
    def self.unrouted_pools
      primary = database_key(primary_db_config)
      # Replica configs count as declared: a replica of a shared database is
      # covered by its class in touched_shared_databases, and any other
      # replica a parallel fork uses scores error in touched_outside_databases.
      declared = test_configs.map { |config| database_key(config) }
      all_pools.filter_map do |pool|
        next if pool_owner(pool) == "ActiveRecord::Base" || private_database?(pool.db_config)
        next if follows_worker_copy?(pool.db_config) || refused_sqlite_pool?(pool.db_config)

        key = database_key(pool.db_config)
        "#{pool_owner(pool)} (#{pool.db_config.database})" if key == primary || !declared.include?(key)
      end.uniq
    end

    # True when {route_sqlite_configs} points this config at the worker's
    # copy: a declared SQLite file config, when each worker copies every
    # SQLite file. It rewrites the config in place, so every pool built from
    # it follows, also a second class on the primary config (#332).
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [Boolean]
    def self.follows_worker_copy?(config)
      copies_every_sqlite_file? && sqlite_file_config?(config) && test_configs.include?(config)
    end

    # True for a SQLite pool that {verify_configured_pools!} refuses on a
    # SQLite primary: an inline hash, or a `file:` name. The run then stops
    # with that message, so the inventory does not also warn about one
    # worker for the same pool (#332).
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [Boolean]
    def self.refused_sqlite_pool?(config)
      return false unless sqlite_adapter?(current_adapter) && sqlite_adapter?(config.adapter.to_s)
      uri = config.database.to_s.start_with?("file:")
      # Rails 7.1 opens SQLite names as URIs. Before that a memory URI can
      # open a plain file every worker shares, so it stays refused there.
      return false if private_database?(config) && (!uri || copies_every_sqlite_file?)

      uri || !test_configs.include?(config)
    end

    # Every registered pool, in every role. Rails 7.0 lists every pool for a
    # nil role and reads `:all` as a role name.
    #
    # @return [Array<ActiveRecord::ConnectionAdapters::ConnectionPool>]
    def self.all_pools
      role = ActiveRecord.version < Gem::Version.new("7.1") ? nil : :all
      ActiveRecord::Base.connection_handler.connection_pool_list(role)
    end

    # What a config connects to: the adapter and the database, with a plain
    # SQLite file as its absolute path, and a server database with its
    # endpoint (host, port, socket), so one name on another server is another
    # database. Compared by value, because `establish_connection` with a hash
    # gives the pool a new config object.
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [Array<String>]
    def self.database_key(config)
      return [config.adapter.to_s, sqlite_file(config)] if sqlite_file_config?(config)

      hash = config.configuration_hash
      [config.adapter.to_s, *%i[host port socket].map { |key| hash[key].to_s }, config.database.to_s]
    end

    # Labels of the pools this fork used that are not on its own worker
    # database (#337). Run in a parallel fork after its tests. The own
    # database is the one {after_fork} routed `ActiveRecord::Base` to, so a
    # test that later points that class at the base database is still seen.
    # A pool counts as used when it is still connected, or when it ran SQL
    # since {watch_sql}. Same label as {unrouted_pools}.
    #
    # No rescue: a failed check must raise (scored `error`), never read as clean.
    # shortcut: a connection made outside Active Record (a raw driver) is not
    # seen, #616.
    #
    # @return [Array<String>]
    def self.touched_outside_databases
      return [] unless available?

      own = @own_database || database_key(primary_db_config)
      copies = Array(@routing&.first)
      used = all_pools.select(&:connected?) | (@sql_pools&.keys || [])
      used.filter_map do |pool|
        config = pool.db_config
        next if private_database?(config)
        # A SQLite file this fork routed to its own copy (#332) is its own too.
        next if sqlite_file_config?(config) && copies.include?(sqlite_file(config))

        "#{pool_owner(pool)} (#{config.database})" unless database_key(config) == own
      end.uniq
    end

    # True when `ActiveRecord::Base` is no longer on the database
    # {after_fork} routed it to: code in this fork connected it to another
    # database (a test that calls `establish_connection`, or a `connects_to`
    # that names another database, #627). A
    # replica pool of the primary class does not move it. It only picks the
    # hint text, so a failed lookup (a test removed the connection) is false
    # and the cause of the error stays the outside-database one.
    #
    # @return [Boolean]
    def self.primary_moved?
      return false unless available? && @own_database

      database_key(primary_db_config) != @own_database
    rescue StandardError
      false
    end

    # True for a SQLite database that each process opens on its own: in
    # memory, a blank name, or a URI that opens no file. No two workers can
    # share it, so the checks of #337 skip it.
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [Boolean]
    def self.private_database?(config)
      sqlite_adapter?(config.adapter.to_s) && sqlite_lock_base(config).nil?
    end

    # The test config names that are not replicas: the databases a worker copies.
    #
    # @return [Array<String>]
    def self.writable_config_names
      test_configs.reject(&:replica?).map(&:name)
    end

    # The config name each worker copies: the one `ActiveRecord::Base` uses.
    #
    # @return [String]
    def self.primary_database_name
      ActiveRecord::Base.connection_db_config.name
    end

    # The database config `ActiveRecord::Base` is using.
    #
    # @return [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    def self.primary_db_config
      ActiveRecord::Base.connection_db_config
    end

    # The test environment's database configs, hidden ones and replicas included.
    #
    # @return [Array<ActiveRecord::DatabaseConfigurations::DatabaseConfig>]
    def self.test_configs
      env = ENV["RAILS_ENV"].to_s
      env = "test" if env.empty?
      ActiveRecord::Base.configurations.configs_for(env_name: env, include_hidden: true)
    end

    # Child-side (after fork): route this process's ActiveRecord at the worker's
    # own database and confirm it is reachable. In a mutant fork a routing
    # failure ends the run (`worker_db_failed`, exit 3) rather than giving a
    # false verdict; in a coverage capture fork it is a failed capture whose
    # message does not name the worker database (#632). It then records that database, so
    # {touched_outside_databases} still knows it when a test later connects
    # `ActiveRecord::Base` somewhere else. The route changes the declared
    # config of the primary in place, so a later `connects_to` in the primary
    # class keeps the worker database (#621).
    #
    # SQLite gives the worker its own copy of every test database file on
    # Rails 7.1 or later (see {route_sqlite_configs}). Rails 7.0 copies only
    # the primary file group and keeps other files on their serial base paths.
    # With `seed: true` it copies each base file first, then loads the primary's
    # `schema.rb` only when the copy differs from that file, and each other
    # database's schema file only when its copy is out of date. Postgres and
    # MySQL ignore `seed`, the schema path, and `shared`: the slot was copied at
    # {provision}, and loading `schema.rb` again would drop those rows.
    #
    # @param worker [Integer] the worker slot index.
    # @param schema_path [String, nil] the app's Ruby schema file ({ruby_schema_path}), or nil to skip.
    # @param seed [Boolean] copy each base SQLite file into its worker file first.
    # @param shared [Array<String>] SQLite config names the workers share
    #   (`shared_databases`). They keep the base file.
    # @return [void]
    # @raise [NotImplementedError] when the primary is not a SQLite file (in memory,
    #   a `file:` URI, or blank): {route_sqlite_configs} could not copy it.
    # @raise [RuntimeError] when a pool still points at a base file (see {verify_routing!}).
    def self.after_fork(worker, schema_path = nil, seed: false, shared: [])
      @routing = nil
      @routed_config = nil
      @routed_config_name = nil
      return unless available?

      forget_lock_connection_after_fork!
      if postgres_adapter?(current_adapter) || mysql_adapter?(current_adapter)
        connect(worker)
        verify_connection!
        @own_database = database_key(primary_db_config)
        return
      end

      primary = ActiveRecord::Base.connection_db_config
      unless sqlite_file_config?(primary)
        raise NotImplementedError,
              "worker-DB isolation needs a SQLite database file (got #{primary.database.inspect})."
      end

      # The copy name comes from the first alias of the primary's file, which
      # can differ from a path computed off the primary config alone.
      snapshot = worker_db_config(worker)
      @routing = route_sqlite_configs(worker, seed: seed, shared: shared, primary: sqlite_file(primary),
                                      copy_all: copies_every_sqlite_file?)
      @routed_config_name = primary.name
      routed = test_configs.find { |item| item.name == primary.name && sqlite_file_config?(item) }
      snapshot[:database] = routed.database.to_s if routed
      @routed_config = snapshot
      verify_routing!(*@routing)
      load_schema(schema_path) if schema_path && !schema_current?(schema_path)
      load_other_schemas(primary, routed: @routing.first) if seed
      verify_routing!(*@routing)
      verify_connection!
      @own_database = database_key(primary_db_config)
    end

    # Run the routing check again after the tests. A pool that a test or an
    # autoloaded model opened after {after_fork} (an inline
    # `establish_connection` hash) then also fails the mutant with `error`.
    # Runs on a SQLite primary only: {after_fork} sets no routing on Postgres
    # or MySQL, where {touched_outside_databases} covers such a pool.
    #
    # @return [void]
    # @raise [RuntimeError] when a pool points at a base file every worker shares.
    def self.recheck_routing!
      verify_routing!(*@routing) if @routing
    end

    # Check boot-registered SQLite pools before provisioning or coverage clean
    # checks, on a SQLite primary ({provision} calls it there only). Declared
    # files may still use their base paths in this parent.
    # An unsupported pool must report its routing cause before a cached clean
    # check can mistake the setup exception for a test failure.
    #
    # @return [void]
    # @raise [RuntimeError] when a SQLite pool cannot be isolated.
    def self.verify_configured_pools!
      check_rewritable!(test_configs.select { |config| sqlite_file_config?(config) })
      verify_routing!([], declared_sqlite_files)
    end

    # Stop when a SQLite file config cannot be pointed at a worker copy:
    # {route_sqlite_configs} rewrites each one with `_database=`, which
    # Rails' HashConfig (and UrlConfig) has, but another config class may not.
    # A loud stop before any mutant, never a config left on the shared file.
    #
    # @param configs [Array<ActiveRecord::DatabaseConfigurations::DatabaseConfig>]
    # @return [void]
    # @raise [RuntimeError] naming the config and its class.
    def self.check_rewritable!(configs)
      config = configs.find { |c| !c.respond_to?(:_database=) }
      return unless config

      raise "#{config.name} uses the database config class #{config.class}, which Mutineer cannot point at a " \
            "worker copy. Use a plain hash or URL entry in config/database.yml."
    end

    # Absolute paths of the plain SQLite file configs of the test environment:
    # the files {route_sqlite_configs} routes, {verify_configured_pools!}
    # checks and {hold_sqlite_database_locks} locks.
    #
    # @return [Array<String>]
    def self.declared_sqlite_files
      test_configs.select { |config| sqlite_file_config?(config) }.map { |config| sqlite_file(config) }
    end

    # Point every SQLite file config of the test environment at this worker's
    # copy. Each DatabaseConfig is rewritten in place (`_database=`), so every
    # pool resolved from `configurations` follows: `ActiveRecord::Base` and each
    # `connects_to` class. Rails discards inherited pools after a fork, and a
    # new pool opens connections from its config's current hash. Runs only in
    # a fork child, so the daemon keeps the base names for the next fork.
    #
    # A replica that names the same file as its primary gets the same worker
    # file. A config named in `shared`, and any config on the same file, keeps
    # the base file, except the primary's file: every worker always copies it.
    # Shared aliases use one base path so the shared-connection check sees them.
    #
    # @param worker [Integer] the worker slot index.
    # @param seed [Boolean] copy each base file into its worker file first.
    # @param shared [Array<String>] config names that keep the base file.
    # @param primary [String, nil] the primary's absolute file, never kept.
    # @param copy_all [Boolean] copy independent files; false keeps the Rails 7.0 serial fallback (#626).
    # @return [Array(Array<String>, Array<String>)] the worker files, and the
    #   base files kept for `shared` or the Rails 7.0 serial fallback.
    # @raise [RuntimeError] when a worker file aliases a base file or another worker file.
    def self.route_sqlite_configs(worker, seed:, shared:, primary: nil, copy_all: true)
      configs = test_configs.select { |c| sqlite_file_config?(c) }
      check_rewritable!(configs)
      groups = configs.group_by { |config| database_file_identity(sqlite_file(config)) }
      primary_key = database_file_identity(primary) if primary
      routed = {}
      kept = {}
      groups.each do |identity, aliases|
        shared_config = if identity != primary_key
                          copy_all ? aliases.find { |config| shared.include?(config.name) } : aliases.first
                        end
        if shared_config
          kept[identity] = sqlite_file(shared_config)
        else
          routed[identity] = worker_database_path(sqlite_file(aliases.first), worker)
        end
      end

      # Validate every destination before any backup or deletion can touch it.
      destinations = {}
      routed.each_value do |file|
        identity = database_file_identity(file)
        if groups.key?(identity)
          raise "worker file #{file} is also the base file of a test database; rename one of them"
        end
        if destinations.key?(identity)
          raise "worker files #{destinations.fetch(identity)} and #{file} use the same file; rename one of them"
        end
        destinations[identity] = file
      end
      routed.each do |identity, file|
        seed_worker_file(sqlite_file(groups.fetch(identity).first), file) if seed
      end
      groups.each do |identity, aliases|
        file = routed[identity] || kept.fetch(identity)
        aliases.each { |config| config._database = file }
      end
      [routed.values, kept.values]
    end

    # Identity of an existing file, including hard links. A missing file uses
    # its canonical path so aliases are detected before schema loading creates it.
    #
    # @param file [String] absolute database path.
    # @return [Array<Symbol, Integer, String>]
    def self.database_file_identity(file)
      stat = File.stat(file)
      [:file, stat.dev, stat.ino]
    rescue Errno::ENOENT
      [:path, canonical_database_path(file)]
    end

    # Resolve existing symlinks, preserving missing path components after the
    # nearest existing parent directory.
    #
    # @param file [String] absolute database path.
    # @return [String]
    def self.canonical_database_path(file)
      File.realdirpath(file)
    rescue Errno::ENOENT
      File.join(canonical_database_path(File.dirname(file)), File.basename(file))
    end

    # Copy `base` into `file`. When the base file does not exist yet (Rails
    # creates a SQLite file on first connect), delete the worker file instead,
    # so the worker starts from an empty database, not an old run's rows.
    #
    # @param base [String] the base database file.
    # @param file [String] the worker database file.
    # @return [void]
    def self.seed_worker_file(base, file)
      if File.exist?(base)
        seed_from(base, file)
      else
        ["", "-wal", "-shm"].each { |suffix| File.delete("#{file}#{suffix}") if File.exist?("#{file}#{suffix}") }
      end
    end

    # Load one schema for each SQLite file other than the primary file
    # when its worker copy is out of date. Rails' DatabaseTasks picks each
    # config's own file (`db/<name>_schema.rb` by default) and skips a config
    # with no file. Physical aliases must agree on their existing schema dumps;
    # conflicting dumps raise before any secondary schema loads. Shared base
    # files are never loaded. No purge: the schema
    # loads over the copy, so tables a --require file wrote at boot survive
    # (#222). Rails 7.1 names its helper for connections, not pools. Older
    # versions with neither helper use the copy as it is.
    #
    # @param primary [ActiveRecord::DatabaseConfigurations::DatabaseConfig] the
    #   config `ActiveRecord::Base` uses. {load_schema} covers it.
    # @param routed [Array<String>] the worker files, excluding shared bases.
    # @raise [RuntimeError] when physical aliases use conflicting schema dumps.
    # @return [void]
    def self.load_other_schemas(primary, routed:)
      tasks = ActiveRecord::Tasks::DatabaseTasks
      helper = %i[with_temporary_pool_for_each with_temporary_connection_for_each].find { |name| tasks.respond_to?(name) }
      return unless helper

      groups = test_configs.select do |config|
        !config.replica? && config.database_tasks? && sqlite_file_config?(config) && routed.include?(sqlite_file(config))
      end.group_by { |config| database_file_identity(sqlite_file(config)) }
      groups.delete(database_file_identity(sqlite_file(primary)))
      # Validate all groups before loading any schema, so a later conflict
      # cannot leave earlier secondary copies changed.
      schemas = groups.values.filter_map do |configs|
        dumps = configs.filter_map do |config|
          path = tasks.schema_dump_path(config)
          [config, path] if path && File.file?(path)
        end
        if dumps.map { |_config, path| Digest::SHA1.file(path).hexdigest }.uniq.size > 1
          raise "SQLite aliases #{configs.map(&:name).join(', ')} use conflicting schema dumps; " \
                "configure one schema for their shared file"
        end
        dumps.first&.first
      end
      schemas.each do |config|
        tasks.public_send(helper, env: config.env_name, name: config.name) do
          tasks.load_schema(config) unless tasks.schema_up_to_date?(config)
        end
      end
    end

    # Check every pool on a SQLite file, then confirm each routed pool's
    # connection really opened the worker file. A pool built from an inline
    # `establish_connection` hash is not in `configurations`, so
    # {route_sqlite_configs} cannot rewrite it: it would
    # still use the base file that every worker shares. That raises here, and
    # the mutant scores `error`. Shared pools get no round-trip, so the
    # `shared_databases` check does not see a connection the tool opened.
    #
    # @param routed [Array<String>] the worker files.
    # @param kept [Array<String>] the base files kept for shared or serial use.
    # @return [void]
    # @raise [RuntimeError] when a SQLite pool is undeclared or points at a file that is neither.
    def self.verify_routing!(routed, kept)
      all_pools.each do |pool|
        config = pool.db_config
        if refused_sqlite_pool?(config)
          if config.database.to_s.start_with?("file:")
            fix = if private_database?(config)
                    "Rails before 7.1 may open it as a plain file. Use a plain file path, " \
                      "or database: \":memory:\" for a database in memory."
                  elsif test_configs.include?(config)
                    "Change its database: value in config/database.yml to a plain file path."
                  else
                    "Declare a plain database file path in config/database.yml and use its name in establish_connection(:name)."
                  end
            raise "#{pool_owner(pool)} uses a SQLite file: URI, which cannot be copied per worker. #{fix}"
          end
          raise "#{pool_owner(pool)} uses an inline SQLite database #{config.database.inspect}, which cannot be copied per worker. " \
                "Declare a plain database file path in config/database.yml, then replace the inline hash with establish_connection(:name)."
        end
        next unless sqlite_file_config?(config)

        file = sqlite_file(config)
        next if kept.include?(file)
        unless routed.include?(file)
          raise "#{config.name} still uses #{file}, which every worker shares. " \
                "Mutineer copies only databases in config/database.yml, not an inline establish_connection hash."
        end

        # Ask SQLite which file the connection opened: a connection opened
        # before the config was rewritten would still be on the base file.
        opened = pool.with_connection { |conn| conn.select_value("SELECT file FROM pragma_database_list WHERE name = 'main'") }
        raise "#{config.name} is connected to #{opened}, not its worker file #{file}" unless File.identical?(opened.to_s, file)
      end
    end

    # Copy a base SQLite file into a worker file with the SQLite online backup
    # API: one consistent snapshot of the committed data (WAL included) that
    # replaces whatever the worker file held (an earlier run, or a copy a
    # timeout interrupted).
    #
    # @param base_file [String] the base database file.
    # @param dest_file [String] the worker database file.
    # @return [void]
    def self.seed_from(base_file, dest_file)
      codes  = SQLite3::Constants::ErrorCode
      source = SQLite3::Database.new(base_file, readonly: true)
      source.busy_timeout = 5000
      dest   = SQLite3::Database.new(dest_file)
      backup = SQLite3::Backup.new(dest, "main", source, "main")
      # Another worker's process can hold a lock on the base file for a moment;
      # BUSY/LOCKED steps are retried for up to 5 seconds, then the copy fails
      # with a message that names the database (the run ends, exit 3).
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      until (status = backup.step(-1)) == codes::DONE
        retry_ok = [codes::BUSY, codes::LOCKED].include?(status) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        raise "copying #{base_file} into the worker database failed (SQLite code #{status})" unless retry_ok

        sleep 0.01
      end
    ensure
      backup&.finish
      source&.close
      dest&.close
    end

    # True when the current database already holds the schema that `schema.rb`
    # declares: its newest `schema_migrations` row matches the declared version,
    # and the `schema_sha1` Rails stores in `ar_internal_metadata` matches the
    # file, which catches an edited schema with the same version. No stored
    # checksum counts as out of date, as in Rails' own `schema_up_to_date?`.
    #
    # @param schema_path [String] absolute path to the app's Ruby schema file.
    # @return [Boolean]
    def self.schema_current?(schema_path)
      # UTF-8, not Parser.read. This file loads in the app's Ruby, which may
      # not ship Prism. A require of parser.rb would disable worker-database
      # routing (#346). Rails writes schema.rb as UTF-8.
      text    = File.read(schema_path, encoding: "UTF-8")
      version = schema_file_version(text)
      conn = ActiveRecord::Base.connection
      base       = ActiveRecord::Base
      migrations = "#{base.table_name_prefix}#{base.schema_migrations_table_name}#{base.table_name_suffix}"
      metadata   = "#{base.table_name_prefix}#{base.internal_metadata_table_name}#{base.table_name_suffix}"
      return false unless version && conn.table_exists?(migrations)
      return false unless conn.select_values("SELECT version FROM #{conn.quote_table_name(migrations)}").map(&:to_i).max == version
      return false unless conn.table_exists?(metadata)

      conn.select_value("SELECT value FROM #{conn.quote_table_name(metadata)} WHERE key = 'schema_sha1'") ==
        Digest::SHA1.hexdigest(text)
    end

    # The version a `schema.rb` declares in `define(version: ...)`, or nil. Pure
    # string parse (no AR) so it is unit-testable in the zero-dep suite.
    #
    # @param text [String] the `schema.rb` source.
    # @return [Integer, nil]
    def self.schema_file_version(text)
      text[/define\(version:\s*([\d_]+)/, 1]&.delete("_")&.to_i
    end

    # Record each pool that runs SQL in this fork from now on. Run in the fork
    # before its tests, so {touched_shared_databases} also sees a pool that a
    # test disconnects or removes before it ends.
    #
    # @return [void]
    def self.watch_sql
      @sql_pools = {} # used as a set: one entry per pool, not per query
      ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        connection = payload[:connection]
        @sql_pools[connection.pool] = true if connection.respond_to?(:pool)
      end
    end

    # Turns off Rails' pending-migration check in this mutant fork (#385).
    # `rails/test_help` runs it when the tests load, and it queries every
    # database, shared ones too, so {touched_shared_databases} would flag every
    # mutant. The clean check still runs it, before any mutant.
    #
    # @return [void]
    def self.skip_schema_check!
      ActiveRecord.maintain_test_schema = false if ActiveRecord.respond_to?(:maintain_test_schema=)
    end

    # Names from `shared` whose database this fork used. Run in a fork after
    # its tests: a name here means a test used a database that parallel
    # workers share, so the verdict cannot be trusted. A pool counts when it
    # is still connected, or when it ran SQL since {watch_sql}. It names a
    # shared database when its config has a shared name, when its class also
    # holds a shared writer pool (a replica in the same `connects_to`), or when
    # its config names the same database as a shared config. Transactional
    # tests connect every registered writing pool, so a pool registered for a
    # shared database shows up here after any test.
    #
    # Only names in {writable_config_names} count: the tool warned about any other
    # name, and no worker shares a database that does not exist.
    #
    # No rescue: a failed check must raise (scored `error`), never read as clean.
    # shortcut: a connection made outside Active Record (a raw driver) is not
    # seen; upgrade when such an app needs `shared_databases`.
    #
    # @param shared [Array<String>] database config names in `shared_databases`.
    # @return [Array<String>]
    def self.touched_shared_databases(shared)
      return [] if shared.empty? || !available?

      shared &= writable_config_names
      copied = Array(@routing&.first).map { |file| database_file_identity(file) }
      configs = test_configs.select { |config| shared.include?(config.name) && config.database }
      configs.reject! { |config| sqlite_file_config?(config) && copied.include?(database_file_identity(sqlite_file(config))) }
      shared_names = configs.map(&:name)
      return [] if shared_names.empty?

      # Rails 7.0 reads `:all` below as a role name and lists no pool, so the
      # check would always pass. Fail every mutant instead of trusting it.
      raise "shared_databases needs Rails 7.1 or later" if ActiveRecord.version < Gem::Version.new("7.1")

      shared_key = lambda do |config|
        sqlite_file_config?(config) ? database_file_identity(sqlite_file(config)) : config.database
      end
      by_database = configs.to_h { |config| [shared_key.call(config), config.name] }
      pools = ActiveRecord::Base.connection_handler.connection_pool_list(:all)
      owners = pools.filter_map { |p| [pool_owner(p), p.db_config.name] if shared_names.include?(p.db_config.name) }.to_h
      used = pools.select(&:connected?) | (@sql_pools&.keys || [])
      used.filter_map do |pool|
        config = pool.db_config
        # A file this fork copied (a replica on its own file) is its own (#332).
        next if sqlite_file_config?(config) && copied.include?(database_file_identity(sqlite_file(config)))

        shared_names.include?(config.name) ? config.name : owners[pool_owner(pool)] || by_database[shared_key.call(config)]
      end.uniq
    end

    # The class a pool belongs to, by name. `connects_to` registers a class's
    # writer and replica pools under it. Rails 8 keeps it in a descriptor,
    # Rails 7.1 and 7.2 in `connection_name`, Rails 7.0 in
    # `connection_specification_name`.
    #
    # @param pool [ActiveRecord::ConnectionAdapters::ConnectionPool]
    # @return [String]
    def self.pool_owner(pool)
      config = pool.pool_config
      return config.connection_descriptor.name if config.respond_to?(:connection_descriptor)
      return config.connection_name if config.respond_to?(:connection_name)

      config.connection_specification_name # Rails 7.0
    end

    # The Ruby schema file a SQLite worker loads over an out-of-date copy, as
    # the booted app's config names it. Rails resolves the name: `db/schema.rb`
    # by default, the `schema_dump:` file of the database config (a bare name
    # such as `schema_sqlite.rb` lives in `db/`), or the `SCHEMA` variable.
    # nil when the file does not exist, when the config sets `schema_dump: false`,
    # or when the app uses `structure.sql` (a worker cannot `load` SQL). With nil
    # the worker keeps its copy of the test database as it is.
    #
    # @return [String, nil] absolute path of an existing file, or nil.
    def self.ruby_schema_path
      db_config = ActiveRecord::Base.connection_db_config
      format = schema_format_for(db_config)
      return unless format == :ruby

      path = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(db_config, format)
      # Expanded so `load` never searches $LOAD_PATH for a relative SCHEMA value.
      path &&= File.expand_path(path)
      path if path && File.exist?(path)
    end

    # Load a Rails `schema.rb` into the current connection with output silenced
    # (fork child stdout is already File::NULL; this is belt-and-braces).
    #
    # @param schema_path [String] absolute path to the app's Ruby schema file.
    # @return [void]
    def self.load_schema(schema_path)
      ActiveRecord::Migration.verbose = false if defined?(ActiveRecord::Migration)
      original = $stdout
      $stdout = File.open(File::NULL, "w")
      load schema_path
    ensure
      $stdout.close unless $stdout.equal?(original)
      $stdout = original
    end

    # Force a round-trip to the freshly-routed connection so a broken route fails
    # HERE (in a mutant fork, the run ends) instead of later masquerading as a
    # test failure (then a false `killed`).
    #
    # @return [void]
    def self.verify_connection!
      ActiveRecord::Base.connection.execute("SELECT 1")
    end

    # Symbol-keyed connection hash for the database the app booted. Does not
    # open a new connection.
    #
    # @return [Hash]
    def self.current_config_hash
      ActiveRecord::Base.connection_db_config.configuration_hash.transform_keys(&:to_sym)
    end

    # Adapter name from {current_config_hash}.
    #
    # @return [String]
    def self.current_adapter
      current_config_hash[:adapter].to_s
    end

    # @param adapter [String]
    # @return [Boolean]
    def self.sqlite_adapter?(adapter)
      adapter.start_with?("sqlite")
    end

    # True for a SQLite config whose database name is a plain file path:
    # not `:memory:`, not a `file:` URI, not blank.
    # A `file:` URI is resolved by {sqlite_lock_base}, not by this predicate.
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [Boolean]
    def self.sqlite_file_config?(config)
      database = config.database.to_s
      sqlite_adapter?(config.adapter.to_s) && !database.empty? && database != ":memory:" && !database.start_with?("file:")
    end

    # Absolute path of a plain SQLite config's file, resolved as the Rails
    # adapter does: against `Rails.root` when it is set.
    # Rails rewrites a plain name before SQLite opens it. A `file:` URI is
    # not rewritten; {sqlite_uri_file} resolves that name the way SQLite does.
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [String]
    def self.sqlite_file(config)
      root = defined?(Rails.root) && Rails.root
      root ? File.expand_path(config.database, root.to_s) : File.expand_path(config.database)
    end

    # Absolute path of the SQLite file this config locks, or nil when the
    # database is not a shared file. Blank names, `:memory:`, a memory URI,
    # and a URI SQLite rejects before opening a file have no lock.
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [String, nil]
    def self.sqlite_lock_base(config)
      database = config.database.to_s
      if database.start_with?("file:")
        return unless sqlite_adapter?(config.adapter.to_s)

        sqlite_uri_file(database)
      else
        return unless sqlite_file_config?(config)

        sqlite_file(config)
      end
    end

    # Absolute path of the SQLite run lock, or nil when {sqlite_lock_base}
    # finds no shared file.
    #
    # @param config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [String, nil]
    def self.sqlite_lock_path(config)
      base = sqlite_lock_base(config)
      return unless base

      "#{base}#{SQLITE_LOCK_SUFFIX}"
    end

    # Absolute path of the file a `file:` URI opens, or nil when that URI
    # does not open a shared file.
    #
    # SQLite opens a relative URI path from the working directory. Rails does
    # not rewrite a `file:` name, so this does not use `Rails.root`. The
    # daemon has already changed to the project root, which is `Rails.root`
    # for a run started in the app. A plain name for that same file then
    # locks the same path. Extra leading slashes are collapsed so
    # `file:////tmp/db.sqlite3` locks `/tmp/db.sqlite3`. The filesystem root
    # is not a database file, so a path of `/` has no lock.
    #
    # @param uri [String] a database name that starts with `file:`.
    # @return [String, nil]
    def self.sqlite_uri_file(uri)
      parsed = sqlite_uri_parts(uri)
      return unless parsed

      path, memory = parsed
      return if memory || path.empty? || path == ":memory:"

      expanded = File.expand_path(path).sub(%r{\A/{2,}}, "/")
      # `/` is not a database file. The lock name would be `/-mutineer.lock`.
      return if expanded == "/"

      expanded
    end

    # Path and memory flag of a `file:` URI, or nil when SQLite rejects it.
    #
    # The steps match SQLite's `file:` parser. The authority is empty or
    # `localhost`. `%HH` is decoded. `%00` ends the part being read. A raw
    # `?` starts the query and `#` starts a fragment, which is ignored.
    # `mode=memory` is in-memory. Any other `mode` or `cache` value makes
    # SQLite refuse the open, so there is no shared file to lock.
    # `vfs` and the other query keys do not change the path.
    #
    # @param uri [String] a database name that starts with `file:`.
    # @return [Array(String, Boolean), nil] the decoded path and whether
    #   `mode=memory` won, or nil when the URI is rejected.
    def self.sqlite_uri_parts(uri)
      bytes = uri.b.bytes
      index = 5
      if bytes[index] == 0x2f && bytes[index + 1] == 0x2f
        index += 2
        auth_at = index
        index += 1 while index < bytes.length && bytes[index] != 0x2f
        authority = bytes[auth_at...index].pack("C*")
        return if !authority.empty? && authority != "localhost"
      end

      path = []
      name = []
      value = []
      state = :path
      options = { mode: nil, cache: nil }
      while index < bytes.length
        byte = bytes[index]
        break if byte == 0x23 # #

        index += 1
        if byte == 0x25 && sqlite_uri_hex?(bytes[index]) && sqlite_uri_hex?(bytes[index + 1]) # %
          octet = bytes[index, 2].pack("C*").to_i(16)
          index += 2
          if octet.zero?
            index = sqlite_uri_skip_null(bytes, index, state)
            next
          end
          byte = octet
        elsif state == :name && (byte == 0x26 || byte == 0x3d) # & or =
          if name.empty?
            index = sqlite_uri_skip_empty_option(bytes, index)
            next
          end
          if byte == 0x26
            return unless sqlite_uri_option(name, [], options)

            name = []
            next
          end
          state = :value
          value = []
          next
        elsif (state == :path && byte == 0x3f) || (state == :value && byte == 0x26) # ? or &
          if state == :value
            return unless sqlite_uri_option(name, value, options)

            name = []
            value = []
          end
          state = :name
          next
        end
        case state
        when :path then path << byte
        when :name then name << byte
        when :value then value << byte
        end
      end
      if state == :name && !name.empty?
        return unless sqlite_uri_option(name, [], options)
      elsif state == :value
        return unless sqlite_uri_option(name, value, options)
      end

      memory = (options[:open_flags].to_i & 0x80) != 0
      [sqlite_uri_text(path), memory]
    end

    # Advance to the delimiter that ends the part a `%00` truncated.
    # The delimiter itself stays, so the caller can parse it.
    #
    # @param bytes [Array<Integer>]
    # @param index [Integer]
    # @param state [Symbol] `:path`, `:name`, or `:value`.
    # @return [Integer]
    def self.sqlite_uri_skip_null(bytes, index, state)
      while index < bytes.length
        byte = bytes[index]
        break if byte == 0x23 # #
        break if state == :path && byte == 0x3f # ?
        break if state == :name && (byte == 0x3d || byte == 0x26) # = or &
        break if state == :value && byte == 0x26 # &

        index += 1
      end
      index
    end

    # Advance past the value of a query parameter whose name was empty.
    # SQLite ignores that parameter. `index` already points at the next byte.
    #
    # @param bytes [Array<Integer>]
    # @param index [Integer]
    # @return [Integer]
    def self.sqlite_uri_skip_empty_option(bytes, index)
      index += 1 while index < bytes.length && bytes[index] != 0x23 && bytes[index - 1] != 0x26
      index
    end

    # Record one query parameter. `mode` and `cache` are the keys that decide
    # whether a file opens. An unknown value is a URI SQLite rejects.
    # A later `mode` replaces the earlier one only when SQLite allows it.
    # Adding write or create after a narrower mode is refused.
    #
    # @param name [Array<Integer>] parameter name bytes.
    # @param value [Array<Integer>] parameter value bytes.
    # @param options [Hash] `:open_flags` and `:cache`, updated in place.
    # @return [Boolean] false when SQLite would reject this parameter.
    def self.sqlite_uri_option(name, value, options)
      key = sqlite_uri_text(name)
      text = sqlite_uri_text(value)
      case key
      when "mode"
        return false unless sqlite_uri_mode(text, options)
      when "cache"
        return false unless %w[shared private].include?(text)

        options[:cache] = text
      end
      true
    end

    # Apply one `mode` value to the open flags SQLite starts with.
    # The default is read-write and create, as in `sqlite3_open`.
    # SQLite refuses a later mode whose non-memory bits are greater than the
    # flags still set, for example `mode=ro&mode=rw`. `mode=memory` then
    # `mode=rw` is a disk file again. The memory bit is `0x80`.
    #
    # @param text [String] the mode value.
    # @param options [Hash] `:open_flags` is updated in place.
    # @return [Boolean] false when the value is unknown or not allowed.
    def self.sqlite_uri_mode(text, options)
      readonly = 0x01
      readwrite = 0x02
      create = 0x04
      memory = 0x80
      bits = {
        "ro" => readonly,
        "rw" => readwrite,
        "rwc" => readwrite | create,
        "memory" => memory
      }[text]
      return false unless bits

      mask = readonly | readwrite | create | memory
      flags = options[:open_flags] ||= readwrite | create
      return false if (bits & ~memory) > (mask & flags)

      options[:open_flags] = (flags & ~mask) | bits
      true
    end

    # @param bytes [Array<Integer>]
    # @return [String] UTF-8 when the bytes are valid text, otherwise binary.
    def self.sqlite_uri_text(bytes)
      text = bytes.pack("C*")
      utf8 = text.dup.force_encoding(Encoding::UTF_8)
      return utf8 if utf8.valid_encoding?

      text.force_encoding(Encoding::ASCII_8BIT)
    end

    # @param byte [Integer, nil]
    # @return [Boolean]
    def self.sqlite_uri_hex?(byte)
      return false if byte.nil?

      (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    end

    # Open the SQLite run lock once and take it.
    # A second open in this process would fight the first, so the same file is reused.
    # Never unlocks the file. The kernel frees the lock when the last holder exits.
    #
    # @param lock_path [String] absolute path of the lock file.
    # @param base [String] absolute database path, named in the stop message.
    # @param shared [Boolean] shared lock when true, exclusive when false.
    # @return [void]
    # @raise [ArgumentError] when this process already has the lock open for another path.
    # @raise [RuntimeError] when another run holds a conflicting lock.
    # @raise [SystemCallError] when the lock file cannot be opened.
    def self.hold_sqlite_lock(lock_path, base, shared:)
      file = @sqlite_lock_file
      if file && !file.closed?
        current = file.path
        unless current == lock_path
          raise ArgumentError, "sqlite run lock is already open for #{current}, not #{lock_path}"
        end
      else
        file = File.open(lock_path, File::RDONLY | File::CREAT, 0o644)
        @sqlite_lock_file = file
      end
      mode = shared ? File::LOCK_SH : File::LOCK_EX
      return if file.flock(mode | File::LOCK_NB)

      run_locked!(base)
    end

    # @param adapter [String]
    # @return [Boolean]
    def self.postgres_adapter?(adapter)
      adapter == "postgres" || adapter.start_with?("postgres")
    end

    # True for the mysql2 and trilogy adapters. The old `mysql` gem is not included.
    #
    # @param adapter [String]
    # @return [Boolean]
    def self.mysql_adapter?(adapter)
      adapter == "mysql2" || adapter == "trilogy"
    end

    # Classify a MySQL `SELECT VERSION()` text against the support matrix.
    # MariaDB is matched by name first: it reports 10.x or 11.x, and some
    # builds prefix `5.5.5-`, so a numeric check alone would misread it.
    #
    # @param version [String, nil]
    # @return [Symbol] `:supported` (MySQL 8), `:not_supported` (before 8),
    #   `:not_tested` (MariaDB, MySQL 9 or later), or `:unreadable`.
    def self.mysql_version_support(version)
      text = version.to_s
      return :not_tested if text.match?(/mariadb/i)

      major = text[/\A(\d+)\.\d+/, 1]
      return :unreadable unless major

      major = major.to_i
      return :not_supported if major < 8
      return :not_tested if major > 8

      :supported
    end

    # Drop and recreate slots `0...count` from the booted test database.
    # Holds the exclusive advisory lock for the copy. Then takes the shared
    # lock on the same session and only after that releases the exclusive one.
    # The lock is never free in between, so a second run cannot drop those
    # databases (#556). The shared lock stays for the rest of this process.
    #
    # @param count [Integer]
    # @return [void]
    def self.provision_postgres(count)
      hash = current_config_hash
      base = source_database_name!(hash)
      conn = open_maintenance_connection(hash, base)
      begin
        locked = try_lock(conn, base, shared: false)
      rescue StandardError => e
        close_quietly(conn) # The first lock request raised, as on a lost session (#587).
        raise provision_wrapped?(e) ? e : provision_failure(base, base, e.message)
      end
      unless locked
        conn.close
        run_locked!(base)
      end

      begin
        disconnect_app!
        count.times do |slot|
          name = postgres_worker_database(base, slot)
          recreate_from_template(conn, name, base)
        end
        # Share first, then release. The locks one session holds do not
        # conflict, and the unlock frees only the exclusive lock (#556).
        run_locked!(base) unless try_lock(conn, base, shared: true)

        unlock(conn, base)
      rescue StandardError => e
        begin
          unlock(conn, base)
        rescue StandardError
          nil # A lost session holds no lock. Close it and report the first error.
        end
        conn.close
        raise provision_wrapped?(e) ? e : provision_failure(base, base, e.message)
      end

      @lock_connection = conn
      warn "[mutineer] provisioned #{count} postgres worker database(s) from #{base}"
    end

    # Open a session on {MAINTENANCE_DATABASE} with the app's Postgres credentials.
    # Uses the `pg` client the app already loaded. The gem does not depend on it.
    # Endpoint options from the Rails config, including `service` and `url`, are
    # kept. Only the database name changes, to {MAINTENANCE_DATABASE}.
    #
    # @param config_hash [Hash]
    # @param base [String] test database name, named in the error if this fails.
    # @return [PG::Connection]
    def self.open_maintenance_connection(config_hash, base)
      unless defined?(PG::Connection)
        raise "could not provision #{base}: the app's pg client is not loaded"
      end

      PG::Connection.open(maintenance_connection_options(config_hash))
    rescue StandardError => e
      raise e if e.message.start_with?("could not provision")

      raise "could not provision #{base}: #{e.message}"
    end

    # libpq options for the maintenance session. A Rails `url:` fills anything
    # the hash does not set itself. Explicit keys win. `dbname` is always
    # {MAINTENANCE_DATABASE}, never the test database and never a name taken
    # from the URL path.
    #
    # @param config_hash [Hash] symbol or string keys, as Rails stores them.
    # @return [Hash] symbol keys for `PG::Connection.open`.
    # @raise [RuntimeError] when `url:` is present and is not a Postgres URL.
    def self.maintenance_connection_options(config_hash)
      hash = config_hash.transform_keys(&:to_sym)
      opts = options_from_database_url(hash[:url])
      opts.delete(:database)
      LIBPQ_CONNECTION_KEYS.each do |config_key, pg_key|
        next unless hash.key?(config_key)

        value = hash[config_key]
        next if blank_option?(value)

        opts[pg_key] = value
      end
      opts[:dbname] = MAINTENANCE_DATABASE
      opts
    end

    # The test database this run copies from. `database:` wins. A Postgres URL
    # supplies the name when the hash has none. A `service:` entry does not
    # carry the name, so that shape fails here instead of guessing.
    #
    # @param config_hash [Hash]
    # @return [String]
    # @raise [RuntimeError] when no database name is available.
    def self.source_database_name!(config_hash)
      hash = config_hash.transform_keys(&:to_sym)
      name = hash[:database].to_s
      name = database_name_from_url(hash[:url]) if name.empty?
      return name unless name.empty?

      raise "could not provision: the test database name is missing. " \
            "Set database: or use a URL that includes the database name."
    end

    # Database name from a postgres URL path, or "" when `url` is blank.
    #
    # @param url [String, nil]
    # @return [String]
    # @raise [RuntimeError] when `url` is present and is not a Postgres URL.
    def self.database_name_from_url(url)
      options_from_database_url(url)[:database].to_s
    end

    # Host, credentials, database name, and query options from a Rails `url:`.
    # Blank when `url` is blank. The database is returned under `:database`
    # so callers can separate it from the maintenance `dbname`.
    #
    # @param url [String, nil]
    # @return [Hash]
    # @raise [RuntimeError] when `url` is present and is not a Postgres URL.
    def self.options_from_database_url(url)
      return {} if blank_option?(url)

      uri = URI.parse(url.to_s)
      scheme = uri.scheme.to_s.downcase
      unless scheme == "postgres" || scheme == "postgresql"
        raise "could not provision: the database URL must start with postgres:// or postgresql://"
      end

      opts = {}
      host = uri.host
      opts[:host] = host if host && !host.empty?
      opts[:port] = uri.port if uri.port
      user = decode_uri_component(uri.user)
      opts[:user] = user if user && !user.empty?
      password = decode_uri_component(uri.password)
      opts[:password] = password if password && !password.empty?
      database = uri.path.to_s.sub(%r{\A/}, "")
      database = decode_uri_component(database) unless database.empty?
      opts[:database] = database if database && !database.empty?
      URI.decode_www_form(uri.query.to_s).each do |key, value|
        pg_key = LIBPQ_CONNECTION_KEYS[key.to_sym]
        next unless pg_key
        next if blank_option?(value)

        opts[pg_key] = value
      end
      opts
    rescue URI::InvalidURIError, URI::InvalidComponentError, ArgumentError
      # The parser's message repeats the URL, password included. `cause: nil`
      # keeps Ruby from printing that original error under this one.
      raise "could not provision: the database URL is not valid. " \
            "The URL is not shown because it can contain a password. " \
            "Check each part of DATABASE_URL or url: in config/database.yml. " \
            "Percent-encode the user name, password and database name. Encode each " \
            "character that is not an ASCII letter, a digit, -, ., _ or ~. " \
            "For example, write % as %25, @ as %40 and a space as %20.", cause: nil
    end

    # Percent-decode one URL component. Nil when `text` is blank.
    #
    # @param text [String, nil]
    # @return [String, nil]
    def self.decode_uri_component(text)
      return if blank_option?(text)

      # `unescape` keeps a literal `+`. The form decoder would turn it into a space.
      # The daemon runs on the app's Ruby, which may be older than 3.4.
      URI::DEFAULT_PARSER.unescape(text.to_s)
    end

    # True for nil and empty strings. Numbers and false are present values.
    #
    # @param value [Object]
    # @return [Boolean]
    def self.blank_option?(value)
      value.nil? || (value.respond_to?(:empty?) && value.empty?)
    end

    # @param conn [PG::Connection]
    # @param base [String]
    # @param shared [Boolean] shared lock when true, exclusive when false.
    # @return [Boolean]
    def self.try_lock(conn, base, shared:)
      k1, k2 = lock_keys(base)
      sql = shared ? "SELECT pg_try_advisory_lock_shared($1, $2)" : "SELECT pg_try_advisory_lock($1, $2)"
      conn.exec_params(sql, [k1, k2]).getvalue(0, 0) == "t"
    end

    # Release the exclusive advisory lock this session holds for `base`.
    # A shared lock that the same session holds stays.
    #
    # @param conn [PG::Connection]
    # @param base [String]
    # @return [void]
    def self.unlock(conn, base)
      k1, k2 = lock_keys(base)
      conn.exec_params("SELECT pg_advisory_unlock($1, $2)", [k1, k2])
    end

    # Two signed 32-bit keys for `pg_try_advisory_lock(int, int)`, from the base name.
    #
    # @param base [String]
    # @return [Array(Integer, Integer)]
    def self.lock_keys(base)
      Digest::SHA256.digest("mutineer-run:#{base}").unpack("l>l>")
    end

    # Replace `name` with a template copy of `base`. Terminates other sessions
    # on the slot only. A session on `base` is left alone and fails the copy.
    #
    # @param conn [PG::Connection]
    # @param name [String] exact worker database name.
    # @param base [String] test database used as the template.
    # @return [void]
    def self.recreate_from_template(conn, name, base)
      unless worker_database_name?(base, name)
        raise "refusing to drop #{name}"
      end

      conn.exec("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = #{conn.escape_literal(name)} AND pid <> pg_backend_pid()")
      conn.exec("DROP DATABASE IF EXISTS #{quote_ident(name)}")
      conn.exec("CREATE DATABASE #{quote_ident(name)} TEMPLATE #{quote_ident(base)}")
    rescue StandardError => e
      raise e if e.message.start_with?("refusing to drop")

      raise provision_failure(base, name, e.message)
    end

    # Close every connection this process holds through ActiveRecord, so the
    # test database can be used as a Postgres template and a MySQL slot can be
    # dropped.
    #
    # @return [void]
    def self.disconnect_app!
      handler = ActiveRecord::Base.connection_handler
      if handler.respond_to?(:clear_all_connections!)
        handler.clear_all_connections!
      else
        ActiveRecord::Base.connection_pool.disconnect!
      end
    end

    # The child inherited the parent's lock session. Drop the Ruby wrapper
    # without sending a disconnect, so the parent's locks stay held.
    # Close the SQLite lock files when they are open. Never unlock them.
    # A second call in this process does nothing for that file.
    # Clearing the held-name list stops the child from sending RELEASE_LOCK
    # on that shared session.
    #
    # @return [void]
    def self.forget_lock_connection_after_fork!
      file = @sqlite_lock_file
      @sqlite_lock_file = nil
      file.close if file && !file.closed?
      database_locks = @sqlite_database_locks
      @sqlite_database_locks = nil
      database_locks&.each_value { |lock| lock.close unless lock.closed? }

      @mysql_held_locks = []
      conn = @lock_connection
      @lock_connection = nil
      return unless conn

      detach_inherited_connection(conn)
      ObjectSpace.undefine_finalizer(conn)
    end

    # Make a fork child's copy of the lock connection safe to free. The
    # client's free function runs at the child's next GC. Left as it is, that
    # sends QUIT (mysql2) or Terminate (pg) on the socket the parent shares,
    # so the server ends the parent's session and every lock it holds.
    # These are the steps ActiveRecord's adapters take in `discard!`.
    #
    # @param conn [Mysql2::Client, Trilogy, PG::Connection]
    # @return [void]
    def self.detach_inherited_connection(conn)
      if conn.respond_to?(:automatic_close=)
        conn.automatic_close = false # mysql2: GC drops only this process's fd
      elsif conn.respond_to?(:discard!)
        conn.discard! # trilogy: closes only this process's fd
      elsif conn.respond_to?(:socket_io)
        conn.socket_io.reopen(IO::NULL) # pg: Terminate goes to /dev/null
      end
    end

    # Quote a database name for a Postgres identifier. `CREATE DATABASE` cannot
    # take a bound parameter for the name.
    #
    # @param name [String]
    # @return [String]
    def self.quote_ident(name)
      raise ArgumentError, "database name is empty" if name.nil? || name.empty?

      %("#{name.gsub('"', '""')}")
    end

    # Failure text for a copy that did not happen. Names the database and the
    # server's cause. A busy template also says to close other sessions. A
    # role that may not create databases also gets the grant that gives each
    # worker its own copy (#245). The text is a hint only: the failure's kind
    # comes from its class (DaemonServer#failure_kind), never from this text.
    #
    # @param base [String]
    # @param name [String]
    # @param cause [String]
    # @return [String]
    def self.provision_failure(base, name, cause)
      message = "could not provision #{name} from #{base}: #{cause}"
      message += ". Close other sessions on #{base}." if cause.match?(/other users|being accessed/i)
      if cause.match?(/permission denied to create database|access denied for user/i)
        message += ". #{create_grant_hint(base)}"
      end
      message
    end

    # The one-line grant that lets the app's test role create the worker
    # databases, for the provision failure text. MySQL uses backtick-quoted
    # account names so a role with `\` or `'` stays pasteable under default
    # SQL mode.
    #
    # @param base [String] the test database name.
    # @return [String]
    def self.create_grant_hint(base)
      hash = current_config_hash
      role = hash[:username] || hash[:user] || ENV["PGUSER"] || ENV["USER"] || "<role>"
      if mysql_adapter?(hash[:adapter].to_s)
        db = quote_mysql_ident("#{base}#{WORKER_NAME_MARK}%")
        user = quote_mysql_ident(role.to_s)
        host = quote_mysql_ident("%")
        "To give each worker its own copy, grant #{role} CREATE and DROP on the worker databases: " \
          "GRANT ALL PRIVILEGES ON #{db}.* TO #{user}@#{host};"
      else
        "To give each worker its own copy of #{base}, let the role create databases: ALTER ROLE #{quote_ident(role)} CREATEDB;"
      end
    rescue StandardError
      "To give each worker its own copy of #{base}, let the test database role create databases."
    end

    # Create MySQL slots `0...count`, load the app schema into each, and copy
    # rows from the test database. Holds the guard lock and every pool name
    # while copying, then keeps the guard lock. Pool names are released without
    # a gap so another run cannot drop the new databases. Worker daemons then
    # take one pool name each.
    #
    # @param count [Integer]
    # @return [void]
    # @raise [RuntimeError] when `count` exceeds {MYSQL_LOCK_SLOTS}, the server is
    #   MySQL older than 8.0, or another run holds the lock.
    def self.provision_mysql(count)
      if count > MYSQL_LOCK_SLOTS
        raise "MySQL worker databases support at most #{MYSQL_LOCK_SLOTS} workers"
      end

      hash = routing_config_hash
      remember_mysql_base_config(hash)
      base = hash[:database].to_s
      conn = open_mysql_connection(hash, base)
      if (refusal = check_mysql_server(conn, password: hash[:password]))
        conn.close
        raise "could not provision #{base}: #{refusal}"
      end
      begin
        locked = try_mysql_lock(conn, base, shared: false)
      rescue StandardError => e
        close_quietly(conn) # The first lock request raised, as on a lost session (#587).
        raise provision_wrapped?(e) ? e : provision_failure(base, base, e.message)
      end
      unless locked
        conn.close
        run_locked!(base)
      end

      begin
        disconnect_app!
        count.times do |slot|
          name = mysql_worker_database(base, slot)
          begin
            recreate_mysql_database(conn, name, base)
            load_mysql_schema(hash, name, base)
            copy_mysql_rows(conn, base, name)
          rescue StandardError => e
            raise e if provision_wrapped?(e)

            raise provision_failure(base, name, e.message)
          end
        end
        run_locked!(base) unless downgrade_mysql_lock_to_shared(conn, base)
      rescue StandardError => e
        begin
          release_held_mysql_locks(conn)
        rescue StandardError
          nil # A lost session holds no GET_LOCK name. Close it and report the first error (#571).
        end
        conn.close
        raise e if provision_wrapped?(e)

        raise provision_failure(base, base, e.message)
      end

      @lock_connection = conn
      warn "[mutineer] provisioned #{count} mysql worker database(s) from #{base}"
    end

    # Read the server version and print a warning when the matrix does not
    # test it. Does not close `conn` or raise: the caller does both. A failed
    # version query only warns, with its cause shown. URL passwords, the
    # DATABASE_URL password and the configured `password` are hidden in the
    # cause and in the version text.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param password [String, nil] the configured password, hidden when it appears.
    # @return [String, nil] the refusal text for MySQL older than 8.0, else nil.
    def self.check_mysql_server(conn, password: nil)
      secret = password.to_s
      hide = lambda do |text|
        out = Redaction.text(text)
        next out if secret.empty?
        # A short password would match inside ordinary words, so hide it only as a whole word.
        pattern = secret.length >= 4 ? secret : /(?<![[:alnum:]])#{Regexp.escape(secret)}(?![[:alnum:]])/
        out.gsub(pattern, Redaction::REDACTED)
      end
      failure = nil
      raw = begin
        mysql_rows(conn, "SELECT VERSION() AS version").first&.fetch("version", nil)
      rescue StandardError => e
        failure = hide.call("#{e.class}: #{e.message.lines.first.to_s.strip}")
        nil
      end
      support = mysql_version_support(raw)
      version = raw.nil? ? nil : hide.call(raw)

      case support
      when :not_supported
        "MySQL #{version} is not supported. The daemon needs MySQL 8.0 or later. " \
          "Pass --no-daemon (or daemon: false) to stay serial."
      when :not_tested
        warn "[mutineer] server version #{version} is not tested with the daemon. " \
             "The run continues. If a result looks wrong, pass --no-daemon."
        nil
      when :unreadable
        shown = if failure
                  "an error: #{failure}"
                elsif version.to_s.empty?
                  "nothing"
                else
                  "\"#{version}\""
                end
        warn "[mutineer] could not read the MySQL server version (got #{shown}). " \
             "The run continues. The daemon is tested on MySQL 8."
        nil
      end
    end

    # Take one shared GET_LOCK name and drop this process's app connection.
    #
    # @return [void]
    def self.prepare_mysql_worker!
      hash = current_config_hash
      base = hash[:database].to_s
      conn = open_mysql_connection(hash, base)
      begin
        locked = try_mysql_lock(conn, base, shared: true)
      rescue StandardError
        close_quietly(conn)
        raise
      end
      unless locked
        conn.close
        run_locked!(base)
      end

      @lock_connection = conn
      disconnect_app!
    end

    # Open a session with the app's MySQL client. It starts with no default
    # database, so it is not tied to the test database while it drops and
    # creates slots. {restore_mysql_triggers} later selects a slot. Every
    # other statement names its database. The gem does not depend on the client.
    #
    # @param config_hash [Hash]
    # @param base [String] test database name, named in the error if this fails.
    # @return [Mysql2::Client, Trilogy]
    def self.open_mysql_connection(config_hash, base)
      adapter = config_hash[:adapter].to_s
      opts = mysql_client_options(config_hash)
      if adapter == "trilogy"
        raise "could not provision #{base}: the app's trilogy client is not loaded" unless defined?(Trilogy)

        # Rails' adapter turns a `ssl_mode` name into the constant trilogy wants.
        if defined?(ActiveRecord::ConnectionAdapters::TrilogyAdapter)
          ActiveRecord::ConnectionAdapters::TrilogyAdapter.new_client(opts)
        else
          Trilogy.new(opts)
        end
      else
        raise "could not provision #{base}: the app's mysql2 client is not loaded" unless defined?(Mysql2::Client)

        Mysql2::Client.new(opts)
      end
    rescue StandardError => e
      raise e if e.message.start_with?("could not provision ")

      raise "could not provision #{base}: #{e.message}"
    end

    # Connection options shared by mysql2 and trilogy. The database key is left
    # out so the session is not tied to the test database. A socket wins over
    # host: trilogy ignores `socket` when `host` is set, and would then use its
    # compiled-in default instead of the app's socket. TLS and timeout keys in
    # {MYSQL_CLIENT_KEYS} are kept.
    #
    # @param config_hash [Hash]
    # @return [Hash]
    def self.mysql_client_options(config_hash)
      opts = {}
      socket = config_hash[:socket].to_s
      if socket.empty?
        host = config_hash[:host].to_s
        opts[:host] = host unless host.empty?
        port = config_hash[:port]
        opts[:port] = Integer(port) if port && !port.to_s.empty?
      else
        opts[:socket] = socket
      end
      user = config_hash[:username] || config_hash[:user]
      opts[:username] = user.to_s if user && !user.to_s.empty?
      password = config_hash[:password]
      opts[:password] = password.to_s unless password.nil?
      MYSQL_CLIENT_KEYS.each { |key| opts[key] = config_hash[key] unless config_hash[key].nil? }
      # `:encoding` is an ActiveRecord key. mysql2 and trilogy do not share it.
      # Row copy runs in the server, so the client charset does not change it.
      opts
    end

    # Take one pool name, or the guard plus every pool name when `shared` is
    # false. A miss releases any names this call already took.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @param shared [Boolean]
    # @return [Boolean]
    def self.try_mysql_lock(conn, base, shared:)
      return try_mysql_shared_lock(conn, base) if shared

      try_mysql_exclusive_lock(conn, base)
    end

    # Take the guard, then every pool name. The guard stays held across the
    # later downgrade so another run cannot start a copy in that gap.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @return [Boolean]
    def self.try_mysql_exclusive_lock(conn, base)
      guard = mysql_guard_lock_name(base)
      return false unless mysql_get_lock(conn, guard)

      held = [guard]
      mysql_lock_names(base).each do |name|
        if mysql_get_lock(conn, name)
          held << name
        else
          held.each { |got| mysql_release_lock(conn, got) }
          @mysql_held_locks = []
          return false
        end
      end
      @mysql_held_locks = held
      true
    end

    # Take the first free pool name. Does not take the guard, so worker daemons
    # can connect while the provisioning process still holds that guard.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @return [Boolean]
    def self.try_mysql_shared_lock(conn, base)
      mysql_lock_names(base).each do |name|
        next unless mysql_get_lock(conn, name)

        @mysql_held_locks = [name]
        return true
      end
      @mysql_held_locks = []
      false
    end

    # Release every pool name and keep the guard. The guard is never released
    # first, so this process always holds a lock the next copy needs.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @return [Boolean] false when this session does not hold the guard.
    def self.downgrade_mysql_lock_to_shared(conn, base)
      guard = mysql_guard_lock_name(base)
      held = Array(@mysql_held_locks)
      return false unless held.include?(guard)

      (held - [guard]).each { |name| mysql_release_lock(conn, name) }
      @mysql_held_locks = [guard]
      true
    end

    # Release the GET_LOCK names this session took for the current run.
    # Clears the list even when a release raises, so a lost session leaves no stale names (#571).
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @return [void]
    def self.release_held_mysql_locks(conn)
      Array(@mysql_held_locks).each { |name| mysql_release_lock(conn, name) }
      nil
    ensure
      @mysql_held_locks = []
    end

    # One GET_LOCK name per worker daemon. The digest keeps each name inside 64
    # characters for any base database name.
    #
    # @param base [String]
    # @return [Array<String>]
    def self.mysql_lock_names(base)
      digest = mysql_lock_digest(base)
      (0...MYSQL_LOCK_SLOTS).map { |slot| "m:#{digest}:#{slot}" }
    end

    # Lock held for the whole copy and until worker daemons hold pool names.
    # Not part of {mysql_lock_names}, so it does not reduce the worker count.
    #
    # @param base [String]
    # @return [String]
    def self.mysql_guard_lock_name(base)
      "m:#{mysql_lock_digest(base)}:g"
    end

    # Shared prefix for the guard and the pool. 16 hex characters keep the full
    # lock name inside MySQL's 64-character limit.
    #
    # @param base [String]
    # @return [String]
    def self.mysql_lock_digest(base)
      Digest::SHA256.hexdigest("mutineer-run:#{base}")[0, 16]
    end

    # @param conn [Mysql2::Client, Trilogy]
    # @param name [String]
    # @return [Boolean]
    def self.mysql_get_lock(conn, name)
      rows = mysql_rows(conn, "SELECT GET_LOCK(#{mysql_quote_string(conn, name)}, 0) AS got")
      rows.dig(0, "got").to_i == 1
    end

    # @param conn [Mysql2::Client, Trilogy]
    # @param name [String]
    # @return [void]
    def self.mysql_release_lock(conn, name)
      mysql_exec(conn, "SELECT RELEASE_LOCK(#{mysql_quote_string(conn, name)})")
    end

    # Drop and create `name`. Refuses any name that is not one of `base`'s
    # worker database names, so a name bug can never drop the test database.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param name [String]
    # @param base [String] the test database name.
    # @return [void]
    def self.recreate_mysql_database(conn, name, base)
      raise "refusing to drop #{name}" unless owned_database?(base, name, slots: MYSQL_LOCK_SLOTS, limit: MYSQL_NAME_LIMIT)

      quoted = quote_mysql_ident(name)
      charset, collation = mysql_database_defaults(conn, base)
      mysql_exec(conn, "DROP DATABASE IF EXISTS #{quoted}")
      mysql_exec(conn, "CREATE DATABASE #{quoted} CHARACTER SET #{charset} COLLATE #{collation}")
    end

    # The test database's default character set and collation. A table the
    # schema creates without its own collation then compares text the same way
    # in each worker database as in the test database.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String] the test database name.
    # @return [Array(String, String)] the character set and the collation.
    # @raise [RuntimeError] when the test database is missing or reports an unexpected name.
    def self.mysql_database_defaults(conn, base)
      row = mysql_rows(conn, "SELECT DEFAULT_CHARACTER_SET_NAME AS charset, DEFAULT_COLLATION_NAME AS collation " \
                             "FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = #{mysql_quote_string(conn, base)}").first
      values = row && [row["charset"].to_s, row["collation"].to_s]
      raise "cannot read the character set of #{base}" unless values&.all? { |value| value.match?(/\A\w+\z/) }

      values
    end

    # Load `schema.rb` or `structure.sql` into the empty slot with the app's
    # DatabaseTasks. A missing file leaves the slot empty so the row copy can
    # still clone tables that exist only on the test database.
    #
    # @param base_hash [Hash] symbol-keyed config for the test database.
    # @param name [String] worker database name.
    # @param base [String] test database name, used in the failure text.
    # @return [void]
    def self.load_mysql_schema(base_hash, name, base)
      return unless defined?(ActiveRecord::Tasks::DatabaseTasks)

      switched = false
      failure = nil
      begin
        slot_hash = base_hash.merge(database: name)
        ActiveRecord::Base.establish_connection(slot_hash)
        switched = true
        db_config = mysql_db_config(slot_hash)
        format = schema_format_for(db_config)
        file = mysql_schema_file(db_config, format)
        ActiveRecord::Tasks::DatabaseTasks.load_schema(db_config, format, file) if file
      rescue StandardError => e
        failure = e
      ensure
        if switched
          begin
            ActiveRecord::Base.establish_connection(base_hash)
          rescue StandardError => e
            failure ||= e
          end
        end
      end
      return unless failure
      raise failure if provision_wrapped?(failure)

      raise provision_failure(base, name, failure.message)
    end

    # A database config whose name is the slot, so DatabaseTasks loads into that
    # database and not the test database.
    #
    # @param slot_hash [Hash]
    # @return [ActiveRecord::DatabaseConfigurations::HashConfig]
    def self.mysql_db_config(slot_hash)
      env = ENV["RAILS_ENV"].to_s
      env = "test" if env.empty?
      ActiveRecord::DatabaseConfigurations::HashConfig.new(env, "primary", slot_hash)
    end

    # Schema format of one database config. Rails 8.1 lets each config set its
    # own `schema_format:`; older Rails has only the app-wide setting. A string
    # setting ("ruby") counts the same as the symbol.
    #
    # @param db_config [ActiveRecord::DatabaseConfigurations::DatabaseConfig]
    # @return [Symbol]
    def self.schema_format_for(db_config)
      format = db_config.respond_to?(:schema_format) ? db_config.schema_format : current_schema_format
      format.respond_to?(:to_sym) ? format.to_sym : format
    end

    # Schema format the booted app is using.
    #
    # @return [Symbol]
    def self.current_schema_format
      if ActiveRecord.respond_to?(:schema_format)
        ActiveRecord.schema_format
      else
        ActiveRecord::Base.schema_format
      end
    end

    # Absolute path of the schema file for `format`, or nil when it is absent.
    # DatabaseTasks aborts the process when the file is missing, so the caller
    # skips the load instead.
    #
    # @param db_config [ActiveRecord::DatabaseConfigurations::HashConfig]
    # @param format [Symbol]
    # @return [String, nil]
    def self.mysql_schema_file(db_config, format)
      path = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(db_config, format)
      path if path && File.exist?(path)
    end

    # Copy every base table from `base` into `dest`. Foreign key checks are off.
    # Generated columns are left out of the INSERT list. A table the schema load
    # did not create is cloned with CREATE TABLE ... LIKE, then its foreign keys
    # are added. LIKE does not copy them. Each table's AUTO_INCREMENT is set
    # from the base after the rows, so a deleted high id is not reused.
    # Triggers the schema load created are dropped for the copy and created
    # again after it, so the copied rows match the base.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @param dest [String]
    # @return [void]
    def self.copy_mysql_rows(conn, base, dest)
      mysql_exec(conn, "SET FOREIGN_KEY_CHECKS = 0")
      # MySQL 8 caches information_schema.TABLES values, AUTO_INCREMENT among
      # them, for a day by default. The copy reads them live.
      begin
        mysql_exec(conn, "SET SESSION information_schema_stats_expiry = 0")
      rescue StandardError
        nil # MariaDB has no such cache or variable.
      end
      triggers = drop_mysql_triggers(conn, dest)
      tables = mysql_rows(conn, <<~SQL)
        SELECT TABLE_NAME AS table_name
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = #{mysql_quote_string(conn, base)}
          AND TABLE_TYPE = 'BASE TABLE'
      SQL
      names = []
      cloned = []
      tables.each do |row|
        table = row["table_name"].to_s
        next if table.empty?

        names << table
        cloned << table if ensure_mysql_table(conn, base, dest, table)
        columns = copyable_mysql_columns(conn, base, table)
        next if columns.empty?

        dest_table = "#{quote_mysql_ident(dest)}.#{quote_mysql_ident(table)}"
        base_table = "#{quote_mysql_ident(base)}.#{quote_mysql_ident(table)}"
        listed = columns.map { |column| quote_mysql_ident(column) }.join(", ")
        mysql_exec(conn, "DELETE FROM #{dest_table}")
        mysql_exec(conn, "INSERT INTO #{dest_table} (#{listed}) SELECT #{listed} FROM #{base_table}")
      end
      cloned.each { |table| copy_mysql_foreign_keys(conn, base, dest, table) }
      names.each { |table| copy_mysql_auto_increment(conn, base, dest, table) }
      restore_mysql_triggers(conn, dest, triggers)
    ensure
      begin
        mysql_exec(conn, "SET FOREIGN_KEY_CHECKS = 1")
      rescue StandardError
        nil
      end
    end

    # Drop every trigger on `dest` and return what {restore_mysql_triggers}
    # needs to create each one again. Triggers on one table event come back in
    # ACTION_ORDER. MySQL 8's CREATE text has no FOLLOWS or PRECEDES, so
    # creating them in that order keeps their order.
    #
    # The CREATE text is read as utf8mb4 with an empty sql_mode. mysql2 0.5.6
    # and older open utf8mb3, which turns a 4-byte character into "?". Under
    # ANSI_QUOTES, MySQL quotes the names with double quotes, which the
    # trigger's own sql_mode may not read. Backticks read in every sql_mode.
    # The session stays on utf8mb4, so {restore_mysql_triggers} sends the
    # text back unchanged.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param dest [String]
    # @return [Array<Hash>] `:name`, `:sql`, `:sql_mode` and `:collation` for each trigger.
    # @raise [RuntimeError] when SHOW CREATE TRIGGER returns no row for a trigger.
    def self.drop_mysql_triggers(conn, dest)
      rows = mysql_rows(conn, <<~SQL)
        SELECT TRIGGER_NAME AS trigger_name
        FROM information_schema.TRIGGERS
        WHERE TRIGGER_SCHEMA = #{mysql_quote_string(conn, dest)}
        ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER
      SQL
      return [] if rows.empty?

      sql_mode = mysql_rows(conn, "SELECT @@SESSION.sql_mode AS sql_mode").first["sql_mode"]
      mysql_exec(conn, "SET NAMES utf8mb4")
      mysql_exec(conn, "SET SESSION sql_mode = ''")
      # Limit: the text comes back as utf8mb4. In a trigger saved with another
      # client charset, a _binary or _latin1 literal that holds non-ASCII bytes
      # changes bytes on replay.
      triggers = rows.map do |row|
        name = row["trigger_name"].to_s
        shown = mysql_rows(conn, "SHOW CREATE TRIGGER #{quote_mysql_ident(dest)}.#{quote_mysql_ident(name)}").first
        raise "cannot read trigger #{name} on #{dest}" unless shown

        { name: name, sql: shown["sql original statement"].to_s, sql_mode: shown["sql_mode"].to_s,
          collation: shown["collation_connection"].to_s }
      end
      # Every definition is saved before the first drop.
      triggers.each { |trigger| mysql_exec(conn, "DROP TRIGGER #{quote_mysql_ident(dest)}.#{quote_mysql_ident(trigger[:name])}") }
      mysql_exec(conn, "SET SESSION sql_mode = #{mysql_quote_string(conn, sql_mode)}")
      triggers
    end

    # Create the triggers {drop_mysql_triggers} dropped. Each one is created
    # with its own sql_mode and connection collation, which decide how MySQL
    # reads its body. The CREATE text names no database, so this session
    # switches to `dest`. The sql_mode and collation go back to their values at
    # the start of this call. The character set stays utf8mb4. A failed create
    # names the trigger, for example when the DEFINER account needs SET_USER_ID.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param dest [String]
    # @param triggers [Array<Hash>]
    # @return [void]
    # @raise [RuntimeError] when MySQL refuses to create a trigger.
    def self.restore_mysql_triggers(conn, dest, triggers)
      return if triggers.empty?

      saved = mysql_rows(conn, "SELECT @@SESSION.sql_mode AS sql_mode, @@SESSION.collation_connection AS collation").first
      mysql_exec(conn, "USE #{quote_mysql_ident(dest)}")
      triggers.each do |trigger|
        mysql_exec(conn, mysql_session_modes_sql(conn, trigger[:sql_mode], trigger[:collation]))
        mysql_exec(conn, trigger[:sql])
      rescue StandardError => e
        raise "cannot recreate trigger #{trigger[:name]} on #{dest}: #{e.message}"
      end
      mysql_exec(conn, mysql_session_modes_sql(conn, saved["sql_mode"], saved["collation"]))
    end

    # SET statement for the session's sql_mode and connection collation.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param sql_mode [String]
    # @param collation [String]
    # @return [String]
    def self.mysql_session_modes_sql(conn, sql_mode, collation)
      "SET SESSION sql_mode = #{mysql_quote_string(conn, sql_mode)}, " \
        "collation_connection = #{mysql_quote_string(conn, collation)}"
    end

    # Create `table` on `dest` when the schema load did not. LIKE copies columns,
    # including generated columns, and does not copy foreign keys. The caller
    # adds those keys after every missing table exists.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @param dest [String]
    # @param table [String]
    # @return [Boolean] true when this call created the table.
    def self.ensure_mysql_table(conn, base, dest, table)
      rows = mysql_rows(conn, <<~SQL)
        SELECT TABLE_NAME AS table_name
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = #{mysql_quote_string(conn, dest)}
          AND TABLE_NAME = #{mysql_quote_string(conn, table)}
          AND TABLE_TYPE = 'BASE TABLE'
      SQL
      return false unless rows.empty?

      mysql_exec(conn, "CREATE TABLE #{quote_mysql_ident(dest)}.#{quote_mysql_ident(table)} LIKE #{quote_mysql_ident(base)}.#{quote_mysql_ident(table)}")
      true
    end

    # Add foreign keys from `base.table` onto `dest.table`. Keys that already
    # exist on `dest` are left alone. A referenced table in `base` is retargeted
    # at `dest` so the worker does not point back at the test database.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @param dest [String]
    # @param table [String]
    # @return [void]
    def self.copy_mysql_foreign_keys(conn, base, dest, table)
      existing = mysql_rows(conn, <<~SQL)
        SELECT CONSTRAINT_NAME AS constraint_name
        FROM information_schema.TABLE_CONSTRAINTS
        WHERE TABLE_SCHEMA = #{mysql_quote_string(conn, dest)}
          AND TABLE_NAME = #{mysql_quote_string(conn, table)}
          AND CONSTRAINT_TYPE = 'FOREIGN KEY'
      SQL
      have = existing.map { |row| row["constraint_name"].to_s }
      rows = mysql_rows(conn, <<~SQL)
        SELECT k.CONSTRAINT_NAME AS constraint_name,
               k.COLUMN_NAME AS column_name,
               k.ORDINAL_POSITION AS ordinal_position,
               k.REFERENCED_TABLE_SCHEMA AS referenced_table_schema,
               k.REFERENCED_TABLE_NAME AS referenced_table_name,
               k.REFERENCED_COLUMN_NAME AS referenced_column_name,
               r.UPDATE_RULE AS update_rule,
               r.DELETE_RULE AS delete_rule,
               r.MATCH_OPTION AS match_option
        FROM information_schema.KEY_COLUMN_USAGE k
        INNER JOIN information_schema.REFERENTIAL_CONSTRAINTS r
          ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA
         AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
         AND r.TABLE_NAME = k.TABLE_NAME
        WHERE k.TABLE_SCHEMA = #{mysql_quote_string(conn, base)}
          AND k.TABLE_NAME = #{mysql_quote_string(conn, table)}
          AND k.REFERENCED_TABLE_NAME IS NOT NULL
        ORDER BY k.CONSTRAINT_NAME, k.ORDINAL_POSITION
      SQL
      rows = rows.reject { |row| have.include?(row["constraint_name"].to_s) }
      sql = mysql_add_foreign_key_sql(dest, table, rows, base: base)
      mysql_exec(conn, sql) if sql
    end

    # One ALTER TABLE that adds every foreign key in `rows`.
    #
    # @param dest [String]
    # @param table [String]
    # @param rows [Array<Hash>]
    # @param base [String] test database name. References to it are rewritten to `dest`.
    # @return [String, nil]
    def self.mysql_add_foreign_key_sql(dest, table, rows, base:)
      clauses = mysql_foreign_key_clauses(rows, base: base, dest: dest)
      return nil if clauses.empty?

      "ALTER TABLE #{quote_mysql_ident(dest)}.#{quote_mysql_ident(table)} #{clauses.join(', ')}"
    end

    # ADD CONSTRAINT fragments for `rows`, grouped by constraint name.
    #
    # @param rows [Array<Hash>]
    # @param base [String]
    # @param dest [String]
    # @return [Array<String>]
    def self.mysql_foreign_key_clauses(rows, base:, dest:)
      grouped = {}
      Array(rows).each do |row|
        name = row["constraint_name"].to_s
        next if name.empty?

        (grouped[name] ||= []) << row
      end
      grouped.filter_map do |name, cols|
        ordered = cols.sort_by { |row| row["ordinal_position"].to_i }
        local_cols = ordered.map { |row| row["column_name"].to_s }
        ref_cols = ordered.map { |row| row["referenced_column_name"].to_s }
        ref_table = ordered.first["referenced_table_name"].to_s
        next if ref_table.empty? || local_cols.any?(&:empty?) || ref_cols.any?(&:empty?)

        ref_schema = ordered.first["referenced_table_schema"].to_s
        ref_schema = dest if ref_schema.empty? || ref_schema == base
        delete_rule = mysql_referential_action(ordered.first["delete_rule"])
        update_rule = mysql_referential_action(ordered.first["update_rule"])
        match = mysql_match_clause(ordered.first["match_option"])
        local_sql = local_cols.map { |column| quote_mysql_ident(column) }.join(", ")
        ref_sql = ref_cols.map { |column| quote_mysql_ident(column) }.join(", ")
        target = "#{quote_mysql_ident(ref_schema)}.#{quote_mysql_ident(ref_table)}"
        "ADD CONSTRAINT #{quote_mysql_ident(name)} FOREIGN KEY (#{local_sql}) REFERENCES #{target} (#{ref_sql})#{match} ON DELETE #{delete_rule} ON UPDATE #{update_rule}"
      end
    end

    # A foreign-key action safe to interpolate. Unknown text raises.
    #
    # @param value [String, nil]
    # @return [String]
    # @raise [ArgumentError] when `value` is not one of {MYSQL_REFERENTIAL_ACTIONS}.
    def self.mysql_referential_action(value)
      action = value.to_s.strip.upcase.tr("_", " ")
      return action if MYSQL_REFERENTIAL_ACTIONS.include?(action)

      raise ArgumentError, "unsupported foreign key action #{value.inspect}"
    end

    # MATCH fragment, or an empty string for the default NONE.
    #
    # @param value [String, nil]
    # @return [String]
    # @raise [ArgumentError] when `value` is not NONE, FULL, or PARTIAL.
    def self.mysql_match_clause(value)
      match = value.to_s.strip.upcase
      return "" if match.empty? || match == "NONE"
      return " MATCH #{match}" if %w[FULL PARTIAL].include?(match)

      raise ArgumentError, "unsupported foreign key match #{value.inspect}"
    end

    # Set `dest.table`'s AUTO_INCREMENT from the base table when the base has one.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @param dest [String]
    # @param table [String]
    # @return [void]
    def self.copy_mysql_auto_increment(conn, base, dest, table)
      rows = mysql_rows(conn, <<~SQL)
        SELECT AUTO_INCREMENT AS auto_increment
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = #{mysql_quote_string(conn, base)}
          AND TABLE_NAME = #{mysql_quote_string(conn, table)}
      SQL
      sql = mysql_auto_increment_sql(dest, table, rows.dig(0, "auto_increment"))
      mysql_exec(conn, sql) if sql
    end

    # ALTER TABLE statement that sets AUTO_INCREMENT, or nil when `value` is blank.
    #
    # @param dest [String]
    # @param table [String]
    # @param value [Object]
    # @return [String, nil]
    def self.mysql_auto_increment_sql(dest, table, value)
      return nil if value.nil? || value.to_s.empty?

      number = Integer(value)
      return nil if number < 1

      "ALTER TABLE #{quote_mysql_ident(dest)}.#{quote_mysql_ident(table)} AUTO_INCREMENT = #{number}"
    rescue ArgumentError, TypeError
      nil
    end

    # Column names that an INSERT may set. Stored and virtual generated columns
    # are omitted. Expression defaults stay, because they are real columns.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param base [String]
    # @param table [String]
    # @return [Array<String>]
    def self.copyable_mysql_columns(conn, base, table)
      rows = mysql_rows(conn, <<~SQL)
        SELECT COLUMN_NAME AS column_name, EXTRA AS extra
        FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = #{mysql_quote_string(conn, base)}
          AND TABLE_NAME = #{mysql_quote_string(conn, table)}
        ORDER BY ORDINAL_POSITION
      SQL
      rows.filter_map do |row|
        name = row["column_name"].to_s
        next if name.empty?
        next if row["extra"].to_s.match?(/VIRTUAL GENERATED|STORED GENERATED/i)

        name
      end
    end

    # Run a statement that does not need its result rows.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param sql [String]
    # @return [void]
    def self.mysql_exec(conn, sql)
      conn.query(sql)
      nil
    end

    # Result rows as string-keyed hashes. mysql2 yields hashes from `each`.
    # trilogy yields them from `each_hash`. Keys are downcased so aliases match.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param sql [String]
    # @return [Array<Hash>]
    def self.mysql_rows(conn, sql)
      result = conn.query(sql)
      return [] if result.nil?

      rows = []
      if result.respond_to?(:each_hash)
        result.each_hash { |row| rows << stringify_mysql_row(row) }
      else
        result.each(as: :hash) { |row| rows << stringify_mysql_row(row) }
      end
      rows
    end

    # @param row [Hash]
    # @return [Hash]
    def self.stringify_mysql_row(row)
      row.to_h.transform_keys { |key| key.to_s.downcase }
    end

    # Quote a string for a SQL literal with the client the app loaded.
    #
    # @param conn [Mysql2::Client, Trilogy]
    # @param value [String]
    # @return [String]
    def self.mysql_quote_string(conn, value)
      "'#{conn.escape(value.to_s)}'"
    end

    # Quote a MySQL identifier. Backticks inside the name are doubled.
    #
    # @param name [String]
    # @return [String]
    def self.quote_mysql_ident(name)
      raise ArgumentError, "database name is empty" if name.nil? || name.empty?
      raise ArgumentError, "database name contains a null" if name.include?("\0")

      "`#{name.to_s.gsub('`', '``')}`"
    end

    # Close a session after a failure without letting a close error replace
    # the failure the caller is about to report.
    #
    # @param conn [#close]
    # @return [void]
    def self.close_quietly(conn)
      conn.close
    rescue StandardError
      nil # The session is already lost. The caller reports the first error.
    end

    # True when `error` is already a provision failure this module raised.
    #
    # @param error [StandardError]
    # @return [Boolean]
    def self.provision_wrapped?(error)
      return true if error.is_a?(RunLocked) # by class: a held lock must keep its kind

      message = error.message
      message.start_with?("could not provision", "another Mutineer run", "refusing to drop")
    end
  end
end
