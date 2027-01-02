# frozen_string_literal: true

require "json"
require "tempfile"
require_relative "child_stdout"
require_relative "child_coverage"
require_relative "orphan_guard"
require_relative "concern_blocks"
require_relative "redaction"
require_relative "database_urls"
require_relative "output_filter"
require_relative "child_cause"
require_relative "source_bytes"
require_relative "full_reload"
require_relative "worker_env"

module Mutineer
  # App-side daemon (persistent worker).
  #
  # Runs UNDER THE APP'S OWN BUNDLE/RUBY (the tool's DaemonClient spawns it via
  # `bundle exec ruby`). It boots the app ONCE, then serves per-mutant test-run
  # requests over stdin/stdout as newline-delimited JSON (the protocol keeps a
  # private copy of the original stdout; the app's own stdout goes to stderr).
  # For each request it FORKS a child that loads the mutated source text the
  # tool sent, runs the covering tests, and exits with a status the parent
  # decodes into a verdict.
  #
  # HARD CONSTRAINT: this file must be loadable WITHOUT Prism or the rest of
  # mutineer. The app's bundle may have no prism (#777) and no mutineer. So it
  # requires ONLY stdlib + the app's own boot file; it re-implements the
  # fork/timeout/decode loop rather than requiring `isolation.rb` (which pulls
  # in Prism). All parsing/mutation happened
  # tool-side; the daemon only `load`s text.
  #
  # Protocol (one JSON object per line, both directions):
  #   boot in  : {"cmd":"boot","project_root":"...","boot":"config/environment","require_paths":[...],
  #               "load_paths":["test"],"framework":"minitest","rails":true,"verbose":false,"db_role":"worker",
  #               "parallel":true,"worker":1}
  #              ("worker" is the daemon's 0-based number, for MUTINEER_WORKER, #616)
  #              ("parallel" is true for each worker daemon of a run with more than
  #               one worker: its mutant forks check the databases their tests used, #337)
  #              (db_role: "prepare" copies databases on the provision command, "worker"
  #               takes the shared lock, "solo" provisions one slot at boot (#416),
  #               "base" routes nothing: the one worker uses the test database itself (#245),
  #               absent provisions "slots" at boot)
  #              ("load_paths" holds the test-helper roots and the user's
  #               load_path directories; boot! unshifts each in turn, #491;
  #               "extra_load_paths" repeats those directories in order for
  #               the coverage cache key; "own_paths" holds the report and the
  #               baseline, which the cache does not count as changed files, #595;
  #               "mutant_sources" holds the sources that hold a mutant under
  #               --since, or null, and narrows the clean check, #594)
  #   ready out: {"ready":true,"ruby":"3.3.6","databases":{"names":["primary"],"primary":"primary","copied":["primary"],"unrouted":[],"hash_route":false},
  #               "unmanaged_sources":[],"active_record":true}
  #              ("unmanaged_sources" lists real paths the reloading autoloader does not manage, under full_reload; otherwise [])
  #              ("copied" names the configs each worker may copy: every SQLite file database on a SQLite primary with Rails 7.1 or later, else the primary; a name in shared_databases stays on its base file, #332)
  #              ("unrouted" labels each registered pool that a worker cannot point at its own copy, #337)
  #              ("databases" is null with no worker-DB adapter, {"error":"...","primary":"primary"|null} when the lookup fails)
  #              ("active_record" is true when the booted app defines ActiveRecord::Base, #640, #625)
  #              ("hash_route" is true when the workers connect from a hash, #695)
  #              (or {"ready":false,"error":"...","kind":"locked"|"error"} then exit;
  #               "locked": another Mutineer run holds the database lock)
  #   provision: {"cmd":"provision","slots":N} -> {"ok":true} or {"ok":false,"error":"...","kind":K}
  #              (K is "locked" for a held run lock, "refused" for an error that
  #               RailsWorkerDb raised on purpose (an adapter or database it cannot
  #               copy, a server that refused the copy), else "error". "refused"
  #               exists only on this reply: the client then raises
  #               WorkerDatabaseRefused, the one signal for the one-worker fallback)
  #   use_base_database: {"cmd":"use_base_database"} -> {"ok":true}
  #              (after a refused provision of the default daemon: routing off, so
  #               the coverage forks use the test database itself)
  #   run  in  : {"id":N,"worker":I,"payload":{"code":"<ruby>","source_file":"app/models/order.rb"},
  #               "tests":["test/models/order_test.rb"],"timeout":30}
  #              (a mutant with a reach probe, #345 and #493, also sends "reach_path" and "reach_key" inside
  #               "payload". The child clears that file, and the thread variable
  #               named by reach_key, after load and before tests, so a
  #               load-time call is not a test reaching the expression, #345)
  #              (a mutant of a def in a concern's hook block adds to the payload
  #               "hook_def":{"line":12,"name":"total","singleton":false}, #297)
  #              (a reload run adds "callback_growth_log":"/tmp/...", the file
  #               the child appends a class whose callback count grew to, #479)
  #   verdict  : {"id":N,"verdict":"survived"|"killed"|"error"|"timeout"|"worker_db_failed"}
  #              (an "error" adds "details" when the child sent a cause line:
  #               a raise → "Class: message" (#388); an in-test database error →
  #               "a test failed with a database error: Class: message" (#417))
  #              ("worker_db_failed": the worker database setup raised in a
  #               mutant fork, before any test; "details" starts with
  #               ChildCause::WORKER_DB_FAILED. The client ends the run, exit 3)
  #   quit in  : {"cmd":"quit"}
  #
  # Worker isolation: when the app is Rails, each fork is routed to its own
  # database via {RailsWorkerDb} BEFORE any test loads, so concurrent workers
  # cannot clobber each other's transactional fixtures. `worker` defaults to 0
  # (serial). SQLite copies a file per slot. Postgres and MySQL use
  # `<base>-mutineer-<w>`, created once before the worker daemons start.
  #
  # Verdict mapping: child exit 0=survived (suite passed), 1=killed (suite
  # failed), 2=error (child raised AROUND the test: load or boot); parent-detected
  # timeout. A worker-DB setup failure also exits 2, but its cause line starts
  # with ChildCause::WORKER_DB_FAILED, so the reply is `worker_db_failed`. Exit 2 also covers a run whose
  # first failing test failed with an Active Record connection or lock error
  # inside the test (#296): {MinitestIntegration::InTestDatabaseError} decides.
  module DaemonServer
    # Poll interval (seconds) for the per-fork deadline wait loop.
    POLL = 0.02
    # A cause of one of these classes makes a provisioning failure kind
    # "error", never "refused": it is a defect, not a refusal (see failure_kind).
    # NameError covers NoMethodError.
    PROGRAMMING_ERRORS = [NameError, TypeError, ArgumentError, ScriptError].freeze

    # The exit code of a clean-check child whose tests all ran and passed. It is
    # not 0, so a test that calls `exit!(0)` early reads as `error` (#733).
    CLEAN_CHECK_PASS_EXIT = 7
    # Skips mutant files of both modes ({OrphanGuard::TEMP_BASENAME}) when
    # Zeitwerk scans an autoload directory. The boot sweep keeps a file another
    # process still holds. Zeitwerk skips a hidden one (#253), but one an older
    # version wrote has no dot, and it would stop the next boot, because its
    # name is not a constant.
    module DaemonTempIgnore
      # @return [void]
      def setup
        dirs = Array(Mutineer::DaemonServer.instance_variable_get(:@source_dirs))
        dirs.each do |dir|
          ignore(File.join(dir, Mutineer::OrphanGuard::TEMP_BASENAME))
        end
        super
      end
    end

    class << self
      # Serve the protocol on the given IO pair (defaults to stdio). Returns on quit.
      #
      # @param input [IO] request stream.
      # @param output [IO, nil] verdict stream. nil (the default) reserves the
      #   process's original stdout for the protocol and points fd 1 at stderr.
      # @param errio [IO] diagnostics stream (never the IPC channel).
      # @return [void]
      def run(input: $stdin, output: nil, errio: $stderr)
        # Only a stream `run` reserved itself is the daemon's to close in a fork.
        @protocol = output ? nil : reserve_protocol_output
        output ||= @protocol
        @errio = errio
        @output = output
        # The client sends UTF-8 JSON; with LANG unset the pipe would read as US-ASCII (#303).
        # Replies are UTF-8 too, including a non-ASCII path (#346).
        input.set_encoding(Encoding::UTF_8)
        output.set_encoding(Encoding::UTF_8)
        boot_line = input.gets
        return if boot_line.nil? # client vanished before boot

        boot!(JSON.parse(boot_line.strip))
        output.puts(JSON.generate("ready" => true, "ruby" => RUBY_VERSION, "databases" => databases,
                                  "unmanaged_sources" => Array(@unmanaged_sources),
                                  "active_record" => (defined?(ActiveRecord::Base) ? true : false)))
        output.flush

        input.each_line do |line|
          line = line.strip
          next if line.empty?

          begin
            req = JSON.parse(line)
          rescue JSON::ParserError => e
            # A corrupt line has no id to address a reply to (and the client only
            # ever sends valid JSON, so it cannot be a pending request). Log and
            # read on rather than write an unaddressable verdict onto the channel.
            @errio.puts("[daemon] dropped unparseable line: #{e.message}")
            next
          end
          break if req["cmd"] == "quit"

          # Create worker databases before coverage forks or mutant forks.
          # The first daemon does this. A restarted worker daemon does not.
          if req["cmd"] == "provision"
            output.puts(JSON.generate(provision_slots(req["slots"])))
            output.flush
            next
          end
          # After a refused copy: run on the test database itself, unrouted.
          if req["cmd"] == "use_base_database"
            @worker_db = nil
            @schema_path = nil
            output.puts(JSON.generate("ok" => true))
            output.flush
            next
          end

          # Build the coverage map app-side and ship it to the tool, which then
          # selects covering tests per mutant. One-shot control message.
          if req["cmd"] == "coverage"
            output.puts(JSON.generate(build_coverage_map))
            output.flush
            next
          end

          output.puts(JSON.generate(run_mutant(req)))
          output.flush
        end
      end

      private

      # Move the protocol channel off fd 1 before the app boots. The app may
      # print through `puts`, `STDOUT`, or a raw fd 1 write (a logger, a
      # subprocess). A line like that ahead of the ready message would break
      # the client's JSON read. The protocol keeps a private dup of the
      # original stdout. Fd 1 then points at stderr, so app output stays
      # visible in the tool's diagnostics.
      #
      # @return [IO] the reserved protocol stream.
      def reserve_protocol_output
        protocol = STDOUT.dup
        STDOUT.reopen(STDERR)
        $stdout = STDOUT
        protocol
      end

      # BOOT ONCE. chdir + require the app's boot file so the whole app is loaded
      # and inherited by every fork. Never requires mutineer.
      def boot!(cfg)
        @cfg = cfg
        @framework = cfg.fetch("framework", "minitest")
        @source_dirs = Array(cfg["source_dirs"]).map { |d| File.expand_path(d) }
        Dir.chdir(cfg["project_root"]) if cfg["project_root"]
        # The parent's drain knows the tool's DATABASE_URL. A URL the app
        # loads from a dotenv file, or assigns before it prints, is hidden
        # here, where this process can see it (#341). Stderr only: stdout is
        # the protocol channel reserved above. Point fd 1 at the filtered
        # stderr so `puts` from the app takes the same path.
        Redaction.extra_urls = DatabaseUrls.from_files(Dir.pwd)
        unless OutputFilter.install(streams: [:stderr]) == :started
          raise "cannot redirect stderr, so a database password would be printed"
        end
        if @protocol
          STDOUT.reopen(STDERR)
          $stdout = STDOUT
        end
        ENV["RAILS_ENV"] ||= "test" if cfg["rails"]
        WorkerEnv.set(cfg.fetch("worker", 0))
        Array(cfg["load_paths"]).each { |d| $LOAD_PATH.unshift(File.expand_path(d)) }
        # Start Coverage BEFORE the app loads, so booted source lines are
        # instrumented. The map build (build_via_fork) forks this booted parent.
        if cfg["coverage"]
          require "coverage"
          Coverage.start(lines: true, methods: true)
        end
        # Clear a mutant tempfile a prior SIGKILLed child orphaned in a source
        # dir BEFORE the app boots. Zeitwerk skips a hidden one, but it would
        # choke on the non-constant name of one an older version wrote without
        # the dot (#253). A file another
        # live process still owns stays: this runs before the database lock,
        # so a refused boot must not delete that run's mutant. The kept file
        # is hidden from Zeitwerk instead.
        sweep_temps
        install_zeitwerk_ignore! if cfg["rails"]
        # After the sweep and before the app boots: a file that changes from
        # here on is a changed file for the next run's coverage cache (#595).
        # work_tree.rb needs only the standard library.
        if cfg["coverage"]
          require_relative "work_tree"
          @work_tree = WorkTree.record(Dir.pwd)
        end
        @full_reload = cfg["strategy"] == "full_reload"
        FullReload.enable_reloading! if @full_reload
        prepare_rspec!(required: false) if @framework == "rspec"
        require File.expand_path(cfg["boot"]) if cfg["boot"]
        @zeitwerk_trace&.disable
        # The --require files, after the boot as in-process (Runner.execute), so
        # the coverage peek sees what they ran at load.
        Array(cfg["require_paths"]).each { |f| require File.expand_path(f) }
        prepare_rspec! if @framework == "rspec"
        if @full_reload
          FullReload.after_boot!
          @unmanaged_sources = FullReload.unmanaged(Array(cfg["sources"]).select { |file| File.file?(file) })
        end
        setup_worker_db(cfg) if cfg["rails"]
      rescue Exception => e # rubocop:disable Lint/RescueException
        # Boot failed (bad boot path, app error). Tell the client and exit so it
        # can surface a clean error rather than hang on the handshake.
        # An error of the app's own boot file must never read as a refusal,
        # so the boot reply has two kinds only.
        kind = failure_kind(e) == "locked" ? "locked" : "error"
        @output.puts(JSON.generate("ready" => false, "error" => describe_error(e), "kind" => kind))
        @output.flush
        # exit! skips at_exit, so flush the stderr pipe before it.
        OutputFilter.uninstall
        exit!(1)
      end

      # Load the per-worker DB adapter app-side (sibling gem file, by relative path
      # so it bypasses the app bundle, like this daemon itself). No-op unless the
      # app has ActiveRecord. Records the adapter + schema path so each fork can
      # route to its own database.
      #
      # `db_role` "prepare" waits for a provision command (the first daemon).
      # "worker" only takes the shared lock (a worker daemon, including a
      # respawn). "solo" provisions one slot now: it is the one worker of a
      # run whose first daemon did not boot, so it must take the exclusive
      # lock and copy its own database (#416). A respawn does the same.
      # "base" routes nothing and provisions nothing: the one worker of the
      # one-worker fallback uses the test database itself (#245).
      # Anything else provisions now, which is what a direct client that
      # never sends the command needs. SQLite takes the run lock and copies
      # files on first use.
      #
      # Only a LoadError from loading the adapter file turns routing off. Any
      # later failure (the schema lookup, the lock, or a PostgreSQL or MySQL
      # copy) raises, so the boot fails: a daemon with routing off would run
      # mutants against the app's own test database (#416).
      def setup_worker_db(cfg)
        # Every worker daemon of a parallel run gets `parallel`, and gets the
        # shared names when the config has them (DaemonBackend.boot_config).
        @shared_databases = Array(cfg["shared_databases"]).map(&:to_s)
        @parallel = cfg["parallel"] ? true : false
        # Each SQLite slot is seeded once, on first use (not every mutant fork).
        # Postgres and MySQL slots are copied at provision time, so this flag is unused there.
        @slot_ready = {}
        begin
          require_relative "rails_worker_db"
        rescue LoadError => e
          @errio.puts("[daemon] worker-DB routing unavailable: #{redact(e.message)}")
          @worker_db = nil
          return
        end
        @worker_db = RailsWorkerDb.available? ? RailsWorkerDb : nil
        # Only the booted app knows its schema file (`schema_dump:` can rename it).
        @schema_path = @worker_db&.ruby_schema_path
        return unless @worker_db

        case cfg["db_role"]
        when "prepare"
          nil
        when "base"
          # One worker on the test database itself: no copy, no routing.
          @worker_db = nil
          @schema_path = nil
        when "worker"
          @worker_db.prepare_worker!
        when "solo"
          @worker_db.provision(1)
        else
          @worker_db.provision(cfg.fetch("slots", 2).to_i)
        end
      end

      # The booted test environment's database config names and the one each
      # worker copies, for the tool's worker count. nil when the app has no
      # worker-DB adapter. A failed lookup is reported, not hidden: the tool
      # then keeps one worker. That report still names the primary when it
      # resolves, so the tool still rejects a `shared_databases` that lists it.
      #
      # @return [Hash, nil]
      def databases
        return nil unless @worker_db

        @worker_db.database_names.merge("unrouted" => @worker_db.unrouted_pools)
      rescue StandardError => e
        { "error" => describe_error(e), "primary" => primary_database_name }
      end

      # The primary config name alone, or nil when it does not resolve either.
      #
      # @return [String, nil]
      def primary_database_name
        @worker_db.primary_database_name
      rescue StandardError
        nil
      end

      # Raise when a test in this fork used a database that parallel workers
      # share (`shared_databases`). Its verdict may rest on another worker's
      # rows, so the mutant is scored `error`. A serial run sends no names.
      #
      # @return [void]
      # @raise [RuntimeError] when a shared database holds a connection.
      def check_shared_databases!
        return if @worker_db.nil? || @shared_databases.nil? || @shared_databases.empty?

        used = @worker_db.touched_shared_databases(@shared_databases)
        return if used.empty?

        raise "shared database used during a parallel run: #{used.join(", ")}. " \
              "Remove it from shared_databases, or see https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#more-than-one-database"
      end

      # Raise when a test in this parallel fork used a pool that is not on
      # the worker's own database (#337): an inline `establish_connection`, a
      # second class on the primary, or a replica read outside a transaction.
      # Another worker may write that database, so the mutant is scored
      # `error`. One worker runs no check (shortcut: a pool that passes by the
      # copy at one worker is not seen, #617).
      #
      # @return [void]
      # @raise [RuntimeError] when such a pool was used.
      def check_outside_databases!
        return unless @worker_db && @parallel

        used = @worker_db.touched_outside_databases
        return if used.empty?

        # The primary class left its copy: code in the fork connected it to another database.
        primary = @worker_db.primary_moved?
        raise "a test used a database that parallel workers share: #{used.join(", ")}. " \
              "The result of this mutant is not reliable, so it scores error. Run with --jobs 1" \
              "#{". ActiveRecord::Base left its worker database; if a class a test loads first moved it, " \
                 "turn on eager load" if primary}. " \
              "See https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#more-than-one-database"
      end

      # Run {RailsWorkerDb.provision} and report success or the cause. A failure
      # stays on this reply. It does not become a mutant verdict.
      #
      # @param slots [Integer, String]
      # @return [Hash]
      def provision_slots(slots)
        @worker_db.provision(Integer(slots)) if @worker_db
        { "ok" => true }
      rescue Exception => e # rubocop:disable Lint/RescueException
        { "ok" => false, "error" => describe_error(e), "kind" => failure_kind(e) }
      end

      # The kind of a provisioning failure, for the client. Typed, never read
      # from the message text, so a reworded message cannot change which runs
      # take the one-worker fallback.
      #
      # "locked": another run holds the lock ({RailsWorkerDb::RunLocked}).
      # "refused": an error {RailsWorkerDb} raises on purpose. That is a
      # NotImplementedError (an adapter or database it cannot copy), or an
      # error of exactly RuntimeError (a copy the server refused), unless its
      # cause is a programming error: the PostgreSQL and MySQL copy code wraps
      # every StandardError in a plain RuntimeError, so a defect there must
      # still stop the run. "error": anything else.
      #
      # @param error [Exception]
      # @return [String] "locked", "refused" or "error".
      def failure_kind(error)
        return "locked" if defined?(RailsWorkerDb::RunLocked) && error.is_a?(RailsWorkerDb::RunLocked)
        return "error" if PROGRAMMING_ERRORS.any? { |klass| error.cause.is_a?(klass) }
        return "refused" if error.is_a?(NotImplementedError) || error.instance_of?(RuntimeError)

        "error"
      end

      # Build the coverage map app-side (Coverage was started at boot) and return
      # it as `{map, failed_test_files, load_lines, load_methods}` for the tool to select covering tests.
      # Capture forks route to worker 0's DB (isolated, serial). On any failure
      # return an empty map + an error string. The tool then falls back to the
      # full test set rather than mis-scoring everything as no_coverage. Before
      # that reply it runs every --test file once, unmutated, so a red test the
      # fallback would run stops the run instead of killing each mutant (#729).
      def build_coverage_map
        require_relative "coverage_map"
        root = @cfg["project_root"] || Dir.pwd
        cmap = CoverageMap.new(
          source_paths: Array(@cfg["sources"]), test_paths: Array(@cfg["tests"]),
          load_paths: Array(@cfg["load_paths"]), project_root: root,
          extra_load_paths: Array(@cfg["extra_load_paths"]),
          own_paths: Array(@cfg["own_paths"]), work_tree: @work_tree, # #595
          mutant_sources: @cfg["mutant_sources"], # nil stays nil: not known (#594)
          boot_path: @cfg["boot"], require_paths: Array(@cfg["require_paths"]),
          strategy: @cfg["strategy"],
          check_every_test: @cfg["check_every_test"] == true,
          framework: @framework, cache_dir: @cfg["cache_dir"] || File.join(root, ".mutineer"),
          capture_timeout: @cfg["capture_timeout"] || CoverageMap::DEFAULT_CAPTURE_TIMEOUT,
          verbose: @cfg["verbose"] == true # the capture warning shows the real error (#517)
        )
        cmap.build_via_fork(after_fork: coverage_after_fork)
        # Nothing reads Coverage after the map, so a mutant forked from this
        # daemon does not pay for it (#228).
        Coverage.suspend if Coverage.running?
        { "map" => cmap.map, "failed_test_files" => cmap.failed_test_files,
          "failed_clean_tests" => cmap.failed_clean_tests,
          "failed_clean_details" => cmap.failed_clean_details,
          "clean_timeouts" => cmap.clean_timeouts,
          # #495: the tool reports this as timing.clean_check_seconds.
          "clean_check_seconds" => cmap.clean_check_seconds,
          # #728: the report names a narrowed set that failed when the wide one passed.
          "narrowed_clean_failed" => cmap.narrowed_clean_failed,
          # #758: the deadline when a worker must check every --test file.
          "fallback_clean_timeout" => cmap.fallback_clean_timeout,
          "load_lines" => cmap.load_lines.to_a,
          "load_methods" => cmap.load_methods.to_a,
          "stale_reach" => cmap.stale_reach,
          # Beside the map. The tool does not give these to CoverageMap.from_data (#397).
          "timings" => cmap.timings }
      rescue Exception => e # rubocop:disable Lint/RescueException
        error = describe_error(e)
        @errio.puts("[daemon] coverage build failed: #{error}")
        { "map" => {}, "failed_test_files" => [], "error" => error }.merge(fallback_clean_check(cmap, e))
      end

      # The clean check of a failed build: every --test file, run together and
      # unmutated, because the tool's fallback runs all of them with each
      # mutant (#729). When it cannot run (no map object, an interrupt, or a
      # check that raised), the reply says so and the tool stops the run.
      #
      # @param cmap [CoverageMap, nil] the map whose build raised, or nil.
      # @param error [Exception] what the build raised.
      # @return [Hash] the clean-check keys of the reply.
      def fallback_clean_check(cmap, error)
        return { "fallback_unchecked" => true } unless cmap && error.is_a?(StandardError)

        cmap.verify_fallback_clean(after_fork: coverage_after_fork)
        Coverage.suspend if Coverage.running? # as after a build: mutants need no coverage (#228)
        { "failed_clean_tests" => cmap.failed_clean_tests, "failed_clean_details" => cmap.failed_clean_details,
          "clean_timeouts" => cmap.clean_timeouts, "clean_check_seconds" => cmap.clean_check_seconds,
          # #728: a failed save must not hide the wide retry the warning named.
          "narrowed_clean_failed" => cmap.narrowed_clean_failed }
      rescue StandardError => e
        @errio.puts("[daemon] fallback clean check failed: #{describe_error(e)}")
        { "fallback_unchecked" => true }
      end

      # `Class: message` for an error the daemon reports, with credentials hidden.
      # Rails parses DATABASE_URL itself, so its URI error can carry the password.
      # {Redaction.describe} never raises, so a rescue that calls this cannot
      # make the raw error the cause of a new one.
      #
      # @param error [Exception]
      # @return [String]
      def describe_error(error)
        Redaction.describe(error)
      end

      # Hide database credentials in text bound for the client or stderr.
      #
      # @param text [String]
      # @return [String]
      def redact(text)
        Redaction.text(text)
      end

      # Fork-safety hook for coverage capture. Each capture fork drops its copy
      # of the protocol channel (see close_protocol) and, when the app has a
      # worker-DB adapter, routes to a fresh copy of the base DB in worker 0's
      # slot (captures run serially, so one worker is enough).
      def coverage_after_fork
        worker_db = @worker_db
        schema = @schema_path
        full = @full_reload
        sources = Array(@cfg["sources"])
        lambda do
          close_protocol
          worker_db&.after_fork(0, schema, seed: true)
          if full
            # Same autoload-only load as a mutant fork, before the test runs.
            FullReload.reload!(autoload_sources: sources)
            worker_db&.route_again
          end
        end
      end

      # A forked child never answers on the protocol channel. Closing its
      # inherited copy lets a daemon crash read as EOF on the client at once,
      # not only after a slow or hung child exits. A caller-supplied output
      # (for example STDOUT) is left open.
      def close_protocol
        @protocol&.close rescue nil # rubocop:disable Style/RescueModifier
      end

      # Fork a child to run one mutant in isolation; decode its exit into a verdict.
      def run_mutant(req)
        timeout = req.fetch("timeout", 30)
        worker  = req.fetch("worker", 0)
        # Seed the slot's DB until the first killed/survived fork for this worker slot.
        first_use = @worker_db && !@slot_ready[worker]
        clean_check = !req["payload"] # no payload: the check before an unchecked fallback (#733)
        daemon = Process.pid
        cause_rd, cause_wr = IO.pipe
        cause_wr.sync = true
        pid = fork do
          WorkerEnv.set(worker) # the fork follows the worker number of its request, not of the boot
          child = Process.pid
          cause_rd.close
          ChildCause.arm!(cause_wr, child)
          # New process group so a per-fork timeout can SIGKILL the whole subtree,
          # and silence the child's stdout so test output stays out of the diagnostics.
          Process.setpgid(0, 0) rescue nil # rubocop:disable Style/RescueModifier
          OrphanGuard.start(daemon)
          setup_failed = false
          code =
            begin
              ChildStdout.silence
              ChildCoverage.allow_start
              close_protocol
              # Route THIS fork at its own worker database before any test loads.
              # A routing failure raises here and ends the run (worker_db_failed,
              # exit 3), never a false verdict. SQLite databases in
              # shared_databases keep the base file.
              begin
                @worker_db&.after_fork(worker, first_use ? @schema_path : nil,
                                       seed: first_use, shared: Array(@shared_databases))
              rescue Exception # rubocop:disable Lint/RescueException
                setup_failed = true
                raise
              end
              # No payload: the clean check before an unchecked fallback (#733).
              # Under full_reload it reloads as a capture does, so the tests
              # meet the state they have after a mutant's reload.
              if req["payload"]
                apply_payload(req["payload"])
              elsif @full_reload
                FullReload.reload!(autoload_sources: Array(@cfg["sources"]))
              end
              # A class body can call connects_to during the reload. Connect the
              # first route again so the tests stay on the worker database.
              @worker_db&.route_again if @full_reload
              # A reload can run the probed expression while the file loads.
              # Drop that write before tests, matching the in-process child (#345).
              # A request with no payload has no probe, so nothing to clear.
              loaded = req["payload"] || {}
              forget_load_reach(loaded["reach_path"], loaded["reach_key"])
              # A parallel worker records each pool that runs SQL, so a test
              # that closes its shared connection is still caught below.
              if @worker_db && @parallel
                @worker_db.skip_schema_check!
                @worker_db.watch_sql
              end
              result = run_tests(Array(req["tests"]))
              @worker_db&.recheck_routing!
              check_shared_databases!
              check_outside_databases!
              # A clean-check request passes only by reaching this line: a test
              # that calls exit!(0) must not read as green (#733).
              clean_check && result.zero? ? CLEAN_CHECK_PASS_EXIT : result
            rescue Exception => e # rubocop:disable Lint/RescueException
              @errio.puts("[daemon-child] #{describe_error(e)}")
              if setup_failed
                ChildCause.write_text("#{ChildCause::WORKER_DB_FAILED}#{ChildCause.line(e)}")
              else
                ChildCause.write(cause_wr, e, child)
              end
              2
            ensure
              ChildCause.disarm!
            end
          exit!(code)
        end
        cause_wr.close
        verdict = wait_verdict(pid, timeout, pass: clean_check ? CLEAN_CHECK_PASS_EXIT : 0)
        # Mark ready only when the child finished cleanly after seeding
        # (killed/survived). Timeout can interrupt mid-copy; error can be a
        # routing failure or a database error inside a test (#296). Both leave
        # the slot unready so the next fork seeds again. A shared-database
        # error (check_shared_databases!) or an outside-database error
        # (check_outside_databases!) also exits 2, so it seeds again too:
        # the exit code cannot tell it from a routing failure. That costs only
        # time, in a run where that check then fails every mutant.
        # A clean check leaves its committed writes in a SQLite slot, so that
        # slot seeds again before the first mutant (#733).
        @slot_ready[worker] = true if first_use && !clean_check && %w[killed survived].include?(verdict)
        # A SIGKILLed timeout child skipped its Tempfile unlink. Sweep the orphan
        # so it cannot outlive the run.
        sweep_temps if verdict == "timeout"
        reply = { "id" => req["id"], "verdict" => verdict }
        cause = verdict == "error" && ChildCause.read(cause_rd)
        reply["details"] = cause if cause
        # The marker, not the exit status, says the setup failed (KTD5).
        reply["verdict"] = "worker_db_failed" if cause && cause.start_with?(ChildCause::WORKER_DB_FAILED)
        reply
      ensure
        cause_rd&.close
        cause_wr.close if cause_wr && !cause_wr.closed?
      end

      # Hide kept mutant files from Zeitwerk before the app builds its loaders.
      # The loader class may not exist yet. Watch for it, then stop watching.
      #
      # @return [void]
      def install_zeitwerk_ignore!
        if defined?(Zeitwerk::Loader)
          prepend_daemon_temp_ignore
          return
        end

        @zeitwerk_trace = TracePoint.new(:end) do |event|
          next unless event.self.is_a?(Class) && event.self.name == "Zeitwerk::Loader"

          @zeitwerk_trace.disable
          prepend_daemon_temp_ignore
        end
        @zeitwerk_trace.enable
      end

      # @return [void]
      def prepend_daemon_temp_ignore
        return if Zeitwerk::Loader.ancestors.include?(DaemonTempIgnore)

        Zeitwerk::Loader.prepend(DaemonTempIgnore)
      end

      # Remove orphaned mutant tempfiles of both modes from the source dirs
      # (parent-side; the SIGKILL path cannot run the child's ensure). Mirrors
      # JobPlan.sweep_orphans. Skips a file another process still owns
      # ({OrphanGuard.mutant_file_in_use?}).
      def sweep_temps
        @source_dirs.to_a.each do |dir|
          Dir.glob(File.join(dir, OrphanGuard::TEMP_BASENAME)).each do |path|
            next if OrphanGuard.mutant_file_in_use?(path)

            File.unlink(path) rescue nil # rubocop:disable Style/RescueModifier
          end
        end
      end

      # Single-waiter deadline loop (mirrors Isolation.run and
      # ExternalBackend.wait_with_timeout, re-implemented here because Isolation
      # pulls in Prism which is forbidden app-side). NOTE: this is the 3rd copy of
      # the waitpid2(WNOHANG)+deadline+pgroup-SIGKILL+decode discipline. A fix to
      # the kill/reap/decode logic must be applied to all three in lockstep.
      # CoverageMap#await_child applies the same deadline and group kill to
      # coverage capture.
      # SIGKILL the child's process group past the deadline; a signalled child
      # (nil exitstatus) is `error`.
      def wait_verdict(pid, timeout, pass: 0)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        loop do
          reaped, status = Process.waitpid2(pid, Process::WNOHANG)
          if reaped
            return { pass => "survived", 1 => "killed" }.fetch(status.exitstatus, "error")
          end
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            begin
              Process.kill(:KILL, -pid)
            rescue Errno::ESRCH, Errno::EPERM
              Process.kill(:KILL, pid) rescue nil # rubocop:disable Style/RescueModifier
            end
            begin
              _reaped, status = Process.waitpid2(pid)
              if status && status.exited? && !status.signaled?
                return { pass => "survived", 1 => "killed" }.fetch(status.exitstatus, "error")
              end
            rescue Errno::ECHILD
              # already reaped
            end
            return "timeout"
          end
          sleep POLL
        end
      end

      # Empties the reach sentinel after the mutant file has loaded. Same rule
      # as {ReachProbe.forget_load}. Written here because this file cannot
      # require Prism.
      #
      # @param path [String, nil] sentinel path, inside the run payload.
      # @param key [String, nil] thread-local key, `mutineer_r` plus 16 hex
      #   digits, the same pattern as {ReachProbe::KEY_FORMAT}.
      # @return [void]
      def forget_load_reach(path, key)
        return unless path.is_a?(String) && !path.empty?

        Thread.current.thread_variable_set(key.to_sym, nil) if key.is_a?(String) && key.match?(/\Amutineer_r[0-9a-f]{16}\z/)
        # A late child must not recreate a file the parent already removed.
        File.truncate(path, 0)
      end

      # Write the tool-built mutated text beside the real source and `load` it,
      # reopening the mutated class/method in THIS child only. It goes in the
      # source file's directory (like Isolation.apply_whole_file) so a
      # `require_relative` in the mutated source resolves against its real
      # neighbours. Writing it to the tmpdir would LoadError on such files and
      # score a spurious `error` that diverges from the in-process path. The
      # leading dot keeps the file away from Zeitwerk, which skips hidden files:
      # loading it can be the first time Zeitwerk scans a namespace directory,
      # and a parallel worker's file may sit there too (#253). `sweep_temps` only
      # removes orphans and never touches a live file. Same path for reload
      # (whole file) and redefine (wrapped snippet). The backend sends the whole
      # file, so the concern blocks it stores replace the forgotten ones (#256).
      # With a `"hook_def"`, the load places the mutated hook-block def into each
      # class that has the method, before the rest of the file runs; it raises
      # when none was stored, so the mutant scores `error` (#297, #348).
      def apply_payload(payload)
        hook = payload["hook_def"]
        hook &&= { line: hook.fetch("line"), name: hook.fetch("name").to_sym, singleton: hook.fetch("singleton") }
        ReloadGuards.callback_growth_log = payload["callback_growth_log"] # #479
        dir = File.dirname(File.expand_path(payload.fetch("source_file")))
        Tempfile.create([".mutineer_daemon", ".rb"], dir) do |f|
          # Held until this block ends, including SIGKILL (the kernel drops it).
          # Another run's sweep sees the lock and does not delete the file.
          f.flock(File::LOCK_EX) rescue nil # rubocop:disable Style/RescueModifier
          # JSON delivered Unicode. Write the encoding the comment names (#346).
          f.binmode
          f.write(SourceBytes.for_file(payload.fetch("code")))
          f.flush
          if @full_reload
            FullReload.reload!(payload.fetch("source_file"), f.path)
          else
            ConcernBlocks.load_mutant(payload.fetch("source_file"), f.path, hook_def: hook)
          end
        end
      end

      # Install the RSpec seed hooks before the boot file and the --require
      # files load, as the in-process run does, so a seed they set is kept (#282).
      # Those files can be what puts RSpec on $LOAD_PATH, so {#boot!} calls this
      # again after them, and only that call fails without RSpec.
      #
      # @param required [Boolean] false to return when RSpec cannot be loaded yet.
      # @return [void]
      # @raise [Mutineer::FrameworkUnavailable] when required and RSpec cannot be loaded.
      def prepare_rspec!(required: true)
        require_relative "test_runners/rspec"
        TestRunners::RSpec.require_rspec!
        ::RSpec::Core::Runner.disable_autorun!
        TestRunners::RSpecSeed.install!
      rescue Mutineer::FrameworkUnavailable
        raise if required
      end

      # Load the covering test files and run them; 0 = all passed (survived),
      # 1 = a failure/error (killed), 2 = the first failure was an in-test
      # database error (error, #296, #347). RSpec runs through {TestRunners::RSpec.run}.
      # For Minitest, {MinitestIntegration.run} is the method the daemon's clean check uses,
      # so each mutant fork gets the same seed and, within each file, the same
      # class order as the clean check (#282). It loads
      # only stdlib, so the daemon still needs no Prism. The fork requires
      # nothing else first: the test files' `require "test_helper"` loads
      # rails/test_help after the class list is reset, as in the clean check.
      # One failing test already kills the mutant, so the fork stops there, as
      # the in-process mutant run does (#490). `--matrix` never reaches the
      # daemon: the CLI rejects `--matrix` with `--daemon`.
      def run_tests(tests)
        if @framework == "rspec"
          require_relative "test_runners/rspec"
          return TestRunners::RSpec.run(tests.map { |t| File.expand_path(t) }, stop_at_first_failure: true)
        end
        raise "unsupported framework #{@framework.inspect}" unless @framework == "minitest"

        require_relative "minitest_integration"
        MinitestIntegration.run(tests.map { |t| File.expand_path(t) }, stop_at_first_failure: true)
      end
    end
  end
end
