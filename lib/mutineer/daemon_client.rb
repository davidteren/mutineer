# frozen_string_literal: true

require "json"
require "io/wait"
require "open3"
require_relative "external_backend"
require_relative "rails_run_env"
require_relative "redaction"

module Mutineer
  # Raised when the daemon cannot be booted or is gone for good: a bad boot path, an
  # app error, a failed handshake, a spawn the OS refused, MAX_RESTARTS crashes, or
  # a worker database that could not be set up in a mutant fork (a
  # `worker_db_failed` reply, #244).
  # It means "stop the run" — a backend that scored the remaining mutants against a
  # dead daemon would report a score covering a fraction of the work. The CLI maps it
  # to an untrustworthy run (exit 3).
  class DaemonBootError < StandardError; end

  # A boot that has not answered the handshake within DaemonClient::BOOT_TIMEOUT
  # (#101). Unlike other boot errors it is not worth retrying with a second
  # daemon, which would wait just as long.
  class DaemonBootTimeout < DaemonBootError; end

  # Another Mutineer run holds the run lock of the app's test database (the
  # daemon reply kind `locked`). The run stops with exit 3 and never takes the
  # one-worker fallback: that worker takes no lock, so it would share
  # the database with the other run.
  class RunLockHeld < DaemonBootError; end

  # The first daemon booted, and RailsWorkerDb refused to set up worker
  # databases on purpose (the `provision` reply kind `refused`): an in-memory
  # SQLite database, an adapter it cannot copy, or a server that refused the
  # copy. The one signal for the one-worker fallback of a default daemon
  # (DaemonBackend.use_base_database). A written `--daemon` exits 3.
  class WorkerDatabaseRefused < DaemonBootError; end

  # Tool-side handle for the app-side daemon.
  #
  # Spawns `daemon_server.rb` UNDER THE APP'S BUNDLE/RUBY. The child gets the
  # environment from before the tool's Bundler activated, with
  # <tt>unsetenv_others</tt>, because Open3 keeps a key the hash omits. The
  # daemon file is loaded by absolute path with `-r`, which bypasses the app
  # bundle that has no mutineer. The client completes the ready handshake,
  # then ships per-mutant payloads and reads structured verdicts.
  # If the daemon dies mid-run it respawns (bounded) and marks the in-flight
  # mutant `error` rather than corrupting the run. Reuses the cleaned-env spawn
  # and stderr-drain proven in the spike driver and the spawn discipline of
  # ExternalBackend.
  class DaemonClient
    # Absolute path to the daemon entry, loaded app-side by `-r` (bypasses the bundle).
    DAEMON_PATH = File.expand_path("daemon_server.rb", __dir__)
    # How many times to respawn a crashing daemon before aborting the run.
    MAX_RESTARTS = 3
    # Seconds a verdict may lag the request's own timeout. The daemon enforces
    # that timeout on the mutant child, so a reply later than this means the
    # daemon itself is wedged (#101): it is killed and respawned.
    REPLY_GRACE = 30
    # Seconds the daemon gets to boot the app and answer the handshake. A boot
    # that never returns ends the run instead of hanging it (#101).
    BOOT_TIMEOUT = 600
    # Most seconds close_io waits for the stderr drain to finish. The drain
    # ends at EOF, or once the daemon has exited and the pipe is empty, so
    # only a grandchild that keeps writing makes close_io wait this long.
    DRAIN_GRACE = 1
    # Seconds the stderr drain waits for output before it checks whether the
    # daemon has exited. A grandchild that holds the pipe open never sends EOF.
    DRAIN_POLL = 0.1
    # Bundler's marker for a variable that was unset before it activated.
    BUNDLER_UNSET = "BUNDLER_ENVIRONMENT_PRESERVER_INTENTIONALLY_NIL"
    # Variables the daemon never inherits, so a parent require cannot run in
    # the app (#100). A load path set in them is missing in the daemon; the
    # load_path setting replaces it through the boot config (#491).
    LOAD_ENV = %w[RUBYOPT RUBYLIB].freeze
    # A missing required file: a `LoadError` at a line start or after `: `,
    # as a cause line, a boot error, Minitest (`LoadError: cannot load ...`)
    # and RSpec (`LoadError:`, then the message on the next line) print it.
    MISSING_FILE_CAUSE = /(?:^\s*|: )LoadError:\s+cannot load such file/
    # A RUBYOPT that adds a load path: `-Itest`, `-I test`, `Itest` (the dash
    # is optional there), or `-wItest` after the flag-only switches.
    RUBYOPT_LOAD_PATH = /(?:\A|\s)-?[dvwWU]*I/
    # Start of the daemon's warning for a test file whose coverage capture
    # failed. CoverageMap::Capture#fail_test writes it. The stderr drain adds
    # the load note to the first such line (#517). The line carries the
    # error without --verbose since #537.
    COVERAGE_SKIPPED = "[mutineer] coverage skipped for "
    # Published guide to the load_path setting, for an installed gem's users.
    LOAD_PATH_GUIDE = "https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#extra-load-paths"

    # @param boot [Hash] boot config sent to the daemon: project_root, boot,
    #   load_paths, framework, rails, verbose (see {DaemonBackend.boot_config}).
    # @param app_root [String] directory to spawn the daemon in (the app root).
    # @param ruby_version [String, nil] RBENV_VERSION for the app's Ruby.
    #   nil keeps a pin already in the environment. That pin is often the
    #   Ruby that started the tool.
    # @param gemfile [String, nil] BUNDLE_GEMFILE for the app's bundle (nil = app_root/Gemfile).
    # @param errio [IO] where daemon stderr is drained.
    def initialize(boot:, app_root:, ruby_version: nil, gemfile: nil, errio: $stderr)
      @boot = boot
      @app_root = app_root
      @ruby_version = ruby_version
      @gemfile = gemfile || File.join(app_root, "Gemfile")
      @errio = errio
      @restarts = 0
      @capture_noted = false # one load note on the capture warnings (#517)
    end

    # Spawn the daemon and complete the ready handshake. Raises DaemonBootError on
    # failure (surfaced by the CLI as a clean runtime error, not a hang).
    #
    # @return [self]
    def start
      spawn_daemon
      self
    end

    # The booted test environment's databases, as the daemon reported them:
    # "names", "primary", "copied" (#332), "unrouted" (#337) and "hash_route"
    # (#695), or "error" when the lookup failed. nil when the
    # app has no worker-DB adapter.
    #
    # @return [Hash, nil]
    attr_reader :databases

    # Real paths of sources the reloading autoloader does not manage. An empty
    # array for a strategy other than `full_reload`, and when the ready reply
    # omits the key.
    #
    # @return [Array<String>]
    attr_reader :unmanaged_sources

    # Whether the booted app defines `ActiveRecord::Base`, as the daemon
    # reported it. With {#databases} nil, it tells an app with no ActiveRecord
    # from one whose workers get no database of their own (#640, #625).
    #
    # @return [Boolean]
    attr_reader :active_record

    # Why the last {#request} answered `"error"`: the redacted `Class: message`
    # line from the daemon's child (#388), or `daemon crashed` / `daemon
    # stopped answering` when no reply came. nil when the reply carried no
    # cause, or the last request answered anything else. A missing-file
    # `LoadError` line can end with a note on dropped load variables
    # ({#with_load_env_hint}, #491). Read it right after
    # {#request}: a client serves one worker thread at a time
    # ({DaemonBackend} gives each thread its own), so no other request can
    # replace it in between.
    #
    # @return [String, nil]
    attr_reader :last_cause

    # Ask the daemon to create `slots` worker databases. Raises when the copy
    # fails or another run holds the database, so the caller stops before any
    # mutant is scored. The class follows the reply's `kind`. A reply with no
    # kind, or no reply, is a plain DaemonBootError: a lost signal stops the
    # run, never starts the one-worker fallback.
    #
    # @param slots [Integer] worker slots to create.
    # @return [void]
    # @raise [Mutineer::WorkerDatabaseRefused] for kind `refused`.
    # @raise [Mutineer::RunLockHeld] for kind `locked`.
    # @raise [Mutineer::DaemonBootError] for any other failure.
    def provision(slots)
      raise DaemonBootError, "daemon is not running" if @stdin.nil?

      send_line("cmd" => "provision", "slots" => slots)
      reply = read_line(BOOT_TIMEOUT)
      return if reply && reply["ok"]

      detail = reply && reply["error"] ? reply["error"] : "provision failed"
      klass = case reply && reply["kind"]
              when "refused" then WorkerDatabaseRefused
              when "locked" then RunLockHeld
              else DaemonBootError
              end
      raise klass, detail
    end

    # Turn worker-database routing off in this daemon, after a refused
    # provision of the default daemon: its coverage forks then use the test
    # database itself, as the one worker of the run does (db_role "base").
    #
    # @return [void]
    # @raise [Mutineer::DaemonBootError] when the daemon does not answer ok.
    def use_base_database
      raise DaemonBootError, "daemon is not running" if @stdin.nil?

      reply =
        begin
          send_line("cmd" => "use_base_database")
          read_line(BOOT_TIMEOUT)
        rescue Errno::EPIPE, IOError
          nil # a daemon that died: the run ends below (exit 3), never as a usage error
        end
      raise DaemonBootError, "the daemon did not turn worker databases off" unless reply && reply["ok"]
    end

    # Run one mutant: ship the payload + covering tests, return the verdict string.
    # On a daemon crash (EOF/dead pipe) respawn (bounded) and return `"error"` for
    # this mutant. Never a wrong verdict, never a wedged run.
    #
    # @param id [Integer] request id (echoed back for ordering safety).
    # @param payload [Hash] mutated ruby under the "code" key, path under "source_file".
    # @param tests [Array<String>] covering test file paths.
    # @param timeout [Numeric] per-mutant wall-clock timeout (seconds).
    # @param worker [Integer] worker slot; the daemon routes the fork to
    #   `<db>-<worker>` for isolation. Defaults to 0 (serial).
    # @return [String] one of survived/killed/error/timeout. An `"error"`
    #   reply's cause is in {#last_cause}.
    # @raise [Mutineer::DaemonBootError] when the reply is `worker_db_failed`:
    #   the worker database setup raised in the mutant fork, so the run ends.
    def request(id:, payload:, tests:, timeout:, worker: 0)
      @last_cause = nil
      # A write that fails reads no reply, so a stale flag must not name it a hang.
      @timed_out = false
      # close_io nils the pipes, so a client whose respawn never completed would
      # otherwise fail per-mutant forever (NoMethodError on nil) and let the backend
      # score every remaining mutant against nothing. Deadness is a property of the
      # client, not of whichever exception happened to escape.
      raise DaemonBootError, "daemon is not running" if @stdin.nil?

      # A crash can surface on the WRITE (daemon died idle between requests →
      # Errno::EPIPE) as well as the read (EOF), so guard both: either way, respawn
      # for future mutants and score THIS one error (re-running a crash-causing
      # mutant could loop). Never let a dead pipe abort the whole run.
      reply =
        begin
          send_line("id" => id, "worker" => worker, "payload" => payload, "tests" => tests, "timeout" => timeout)
          read_line(timeout + REPLY_GRACE)
        rescue Errno::EPIPE, IOError
          nil
        end
      if reply && reply["id"] == id
        # The worker database could not be set up: the run is not trustworthy.
        raise DaemonBootError, reply["details"].to_s if reply["verdict"] == "worker_db_failed"

        @last_cause = with_load_env_hint(reply["details"]) if reply["verdict"] == "error"
        return reply["verdict"]
      end

      @last_cause = @timed_out ? "daemon stopped answering" : "daemon crashed"
      restart!
      "error"
    end

    # Ask the daemon to build the coverage map app-side and return it. One-shot
    # control message (no id). On success, returns
    # `{"map"=>..., "failed_test_files"=>..., "failed_clean_tests"=>...}`.
    # On coverage-build failure, returns
    # `{"map"=>{}, "failed_test_files"=>[], "error"=>...}`.
    # Returns nil if the daemon vanished. The caller then falls back to running
    # the full test set (no narrowing) rather than mis-scoring, except a red
    # unmutated suite which aborts.
    #
    # @return [Hash, nil] the coverage payload, or nil on a dead pipe.
    def coverage
      send_line("cmd" => "coverage")
      read_line
    rescue Errno::EPIPE, IOError
      nil
    end

    # Graceful shutdown; leaves no orphaned daemon/child.
    #
    # @return [void]
    def quit
      return unless @stdin

      send_line("cmd" => "quit") rescue nil # rubocop:disable Style/RescueModifier
      @wait_thr&.join(REPLY_GRACE) # a wedged daemon is killed by close_io
    ensure
      close_io
    end

    private

    # Full environment for the daemon child. Spawn with +unsetenv_others+ so a
    # key deleted here does not leak back from the parent. Undo only what
    # Bundler saved before it activated, then point the child at the target app.
    #
    # @api private
    # @return [Hash{String => String}]
    def app_env
      env = restored_user_env
      scrub_managed_ruby_bins!(env)
      env.delete("BUNDLER_SETUP")
      env["BUNDLE_GEMFILE"] = @gemfile
      env["RBENV_VERSION"] = @ruby_version if @ruby_version
      env["RAILS_ENV"] = "test" if rails_boot? && !env.key?("RAILS_ENV")
      # The daemon loads tests after boot. Rails reads this when parallelize runs.
      RailsRunEnv.pin_child!(env)
      env
    end

    # Environment with every <tt>BUNDLER_ORIG_*</tt> value put back. Bundler
    # writes one saved key per variable it replaced. Restoring all of them
    # undoes the tool bundle without a copied key list.
    #
    # @api private
    # @return [Hash{String => String}]
    def restored_user_env
      env = ENV.to_h
      restored = []
      env.keys.each do |saved_key|
        next unless saved_key.start_with?("BUNDLER_ORIG_")

        key = saved_key.delete_prefix("BUNDLER_ORIG_")
        saved = env.delete(saved_key)
        restored << key
        if saved == BUNDLER_UNSET
          env.delete(key)
        else
          env[key] = saved
        end
      end
      # A parent require must not run in the app, even when Bundler saved it.
      LOAD_ENV.each { |key| env.delete(key) }
      # No saved original means the value belongs to the tool process.
      %w[GEM_HOME GEM_PATH BUNDLE_PATH BUNDLE_WITHOUT BUNDLER_VERSION].each do |key|
        env.delete(key) unless restored.include?(key)
      end
      env
    end

    # {.with_load_env_hint} for a mutant's cause line.
    #
    # @api private
    # @param cause [String, nil] the child's cause line.
    # @return [String, nil]
    def with_load_env_hint(cause) = self.class.with_load_env_hint(cause)

    # A text that reports a missing file, with a note when this run set a
    # load variable that the daemon dropped (#491). The text is a mutant's
    # cause line, or the coverage build's error or red clean-check message
    # (#500), or the daemon's capture warning for one test file (#517).
    # Names only the variables, never their values: RUBYOPT can hold a secret.
    #
    # @api private
    # @param cause [String, nil] the text to note.
    # @return [String, nil]
    def self.with_load_env_hint(cause)
      return cause unless cause&.match?(MISSING_FILE_CAUSE)

      note = load_env_note
      note ? "#{cause} (#{note})" : cause
    end

    # Says which load variables the user set that +who+ does not pass to
    # +to+, and how to replace them with `load_path`. The daemon puts it in
    # parentheses after a missing-file cause ({.with_load_env_hint}); the
    # `--test-command` smoke check puts it in its missing-file hint (#535).
    # Names only the variables, never their values: RUBYOPT can hold a secret.
    #
    # @api private
    # @param who [String] what drops the variables.
    # @param to [String] what does not get them.
    # @return [String, nil] nil when the user set no load variable.
    def self.load_env_note(who: "the daemon", to: "the app")
      names = LOAD_ENV.select do |key|
        value = user_value(key).to_s
        key == "RUBYOPT" ? value.match?(RUBYOPT_LOAD_PATH) : !value.strip.empty?
      end
      return nil if names.empty?

      "#{who} does not pass your #{names.join(' or ')} to #{to}; if the missing file is in a " \
        "directory set there, add that directory to load_path: in .mutineer.yml, or pass -I DIR to mutineer (it replaces that list), " \
        "see #{LOAD_PATH_GUIDE}"
    end

    # The value the user set for +key+, before Bundler changed it.
    #
    # @api private
    # @param key [String]
    # @return [String, nil]
    def self.user_value(key)
      saved = ENV.fetch("BUNDLER_ORIG_#{key}", nil)
      return ENV.fetch(key, nil) if saved.nil?

      saved == BUNDLER_UNSET ? nil : saved
    end
    private_class_method :user_value

    # Drop rbenv and asdf version bins so shims can select the app Ruby.
    # Leave those bins in place when no shim directory exists, so +bundle+
    # stays on PATH. Leave chruby bins in place.
    #
    # @api private
    # @param env [Hash{String => String}]
    # @return [void]
    def scrub_managed_ruby_bins!(env)
      parts = env["PATH"].to_s.split(File::PATH_SEPARATOR)
      rbenv = rbenv_shim_dirs(env)
      asdf = asdf_shim_dirs(env)
      dropped_rbenv = false
      dropped_asdf = false
      kept = parts.reject do |part|
        if rbenv_version_bin?(part, env) && rbenv.any?
          dropped_rbenv = true
        elsif asdf_version_bin?(part, env) && asdf.any?
          dropped_asdf = true
        else
          false
        end
      end
      return if kept.size == parts.size

      shims = []
      shims.concat(rbenv) if dropped_rbenv
      shims.concat(asdf) if dropped_asdf
      env["PATH"] = (shims + kept).uniq.join(File::PATH_SEPARATOR)
    end

    # Existing rbenv shim directory. +RBENV_ROOT+ wins. Otherwise the home
    # directory's <tt>.rbenv</tt> is used.
    #
    # @api private
    # @param env [Hash{String => String}]
    # @return [Array<String>]
    def rbenv_shim_dirs(env)
      root = rbenv_root(env)
      return [] if root.nil?

      dir = File.join(root, "shims")
      File.directory?(dir) ? [dir] : []
    end

    # rbenv install root. +RBENV_ROOT+ wins over <tt>~/.rbenv</tt>.
    #
    # @api private
    # @param env [Hash{String => String}]
    # @return [String, nil]
    def rbenv_root(env)
      root = env["RBENV_ROOT"]
      return File.expand_path(root) if root && !root.empty?

      home = env["HOME"]
      return nil if home.nil? || home.empty?

      File.join(home, ".rbenv")
    end

    # Existing asdf shim directories. A custom install uses +ASDF_DATA_DIR+.
    #
    # @api private
    # @param env [Hash{String => String}]
    # @return [Array<String>]
    def asdf_shim_dirs(env)
      dirs = []
      data = env["ASDF_DATA_DIR"]
      dirs << File.join(data, "shims") if data && !data.empty?
      home = env["HOME"]
      dirs << File.join(home, ".asdf", "shims") if home && !home.empty?
      dirs.select { |dir| File.directory?(dir) }.uniq
    end

    # True when `part` is a version bin under the active rbenv root.
    #
    # @api private
    # @param part [String] one PATH entry.
    # @param env [Hash{String => String}]
    # @return [Boolean]
    def rbenv_version_bin?(part, env)
      root = rbenv_root(env)
      return false if root.nil?

      prefix = File.join(root, "versions")
      File.expand_path(part).match?(%r{\A#{Regexp.escape(prefix)}/[^/]+/bin/?\z})
    end

    # True when `part` is an asdf Ruby version bin under ~/.asdf or +ASDF_DATA_DIR+.
    #
    # @api private
    # @param part [String] one PATH entry.
    # @param env [Hash{String => String}]
    # @return [Boolean]
    def asdf_version_bin?(part, env)
      return true if part.match?(%r{/\.asdf/installs/ruby/[^/]+/bin/?\z})

      data = env["ASDF_DATA_DIR"]
      return false if data.nil? || data.empty?

      prefix = File.join(File.expand_path(data), "installs", "ruby")
      File.expand_path(part).match?(%r{\A#{Regexp.escape(prefix)}/[^/]+/bin/?\z})
    end

    # True when this daemon boots a Rails app.
    #
    # @api private
    # @return [Boolean]
    def rails_boot?
      @boot[:rails] || @boot["rails"]
    end

    # Spawn the daemon under the app bundle and complete the ready handshake.
    #
    # @return [void]
    # @raise [Mutineer::DaemonBootError] when the daemon fails to boot.
    def spawn_daemon
      # Plain `bundle exec ruby`, NOT `rbenv exec`, which would break CI and any
      # non-rbenv setup. An explicit ruby_version replaces RBENV_VERSION.
      # With no argument, a pin already in the environment stays. That pin is
      # often the Ruby that started the tool. `.ruby-version` applies only
      # when no pin is set. rbenv and asdf version bins leave PATH when a shim
      # directory exists. chruby bins stay.
      # Everything up to the handshake is terminal, not one mutant's problem: a spawn
      # the OS refuses (EMFILE/ENOMEM under --jobs N, ENOENT when `bundle` does not
      # resolve) and a daemon that dies before accepting the boot payload (EPIPE on
      # the write) both leave a client that cannot recover. Raise the class that ends
      # the run — a SystemCallError would reach the CLI as the plain system-error stop
      # (exit 3), without the daemon's message.
      ready =
        begin
          @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(
            app_env, "bundle", "exec", "ruby",
            "-r", DAEMON_PATH, "-e", "Mutineer::DaemonServer.run",
            unsetenv_others: true, chdir: @app_root
          )
          # Requests and replies are UTF-8 JSON, so both pipes are tagged
          # UTF-8 and do not depend on LANG (#303, #346). `JSON.generate`
          # already returns UTF-8; the stdin tag keeps a later write of a
          # UTF-8 string from being converted. The stderr drain reads bytes
          # and marks each line UTF-8 itself (write_redacted).
          @stdin.set_encoding(Encoding::UTF_8)
          @stdout.set_encoding(Encoding::UTF_8)
          # Drain daemon stderr to the tool's stderr so child/boot errors are visible,
          # redacted line by line (#288: the app's output goes through here too).
          # Tracked (not fire-and-forget) so close_io can reclaim it on quit/respawn.
          @drain = Thread.new { drain_stderr(@stderr) } # rubocop:disable ThreadSafety/NewThread

          send_line(@boot)
          read_line(BOOT_TIMEOUT)
        rescue SystemCallError, IOError => e
          close_io
          raise DaemonBootError, "daemon could not be started: #{e.class}: #{e.message}"
        end

      unless ready && ready["ready"]
        detail =
          if ready && ready["error"] then ready["error"]
          elsif @timed_out then "the daemon did not finish booting within #{BOOT_TIMEOUT}s"
          else "daemon exited before the handshake"
          end
        timed_out = @timed_out
        close_io
        klass = if timed_out then DaemonBootTimeout
                elsif ready && ready["kind"] == "locked" then RunLockHeld
                else DaemonBootError
                end
        raise klass, "daemon failed to boot under the app bundle: #{detail}"
      end
      @databases = ready["databases"]
      @unmanaged_sources = Array(ready["unmanaged_sources"])
      @active_record = ready["active_record"] == true
    end

    # Respawn after a crash, up to MAX_RESTARTS, then hard-fail loudly.
    def restart!
      close_io
      @restarts += 1
      if @restarts > MAX_RESTARTS
        raise DaemonBootError, "daemon crashed or stopped answering #{@restarts} times; aborting the run"
      end

      cause = @timed_out ? "stopped answering" : "crashed"
      @errio.puts("[mutineer] daemon #{cause} — respawning (#{@restarts}/#{MAX_RESTARTS})")
      spawn_daemon
    end

    # Write one JSON object as a line to the daemon.
    #
    # @param obj [Hash] the message to encode.
    # @return [void]
    def send_line(obj)
      @stdin.puts(JSON.generate(obj))
      @stdin.flush
    end

    # Read one JSON reply line; nil on EOF/dead pipe, or when no line arrives
    # within `timeout` seconds (caller treats either as a crash).
    #
    # @param timeout [Numeric, nil] seconds to wait; nil waits for the reply.
    # @return [Hash, nil]
    def read_line(timeout = nil)
      @timed_out = timeout && !@stdout.wait_readable(timeout)
      return nil if @timed_out

      line = @stdout.gets
      line && JSON.parse(line.strip)
    rescue IOError, Errno::EPIPE, JSON::ParserError
      nil
    end

    # Copy each line of the daemon's stderr to the tool's stderr, redacted.
    # A line is the unit the daemon and the app write, so a password is never
    # split across two redaction calls. The line break is kept outside the
    # redaction, so a line redaction hides as a whole still ends its line.
    # The drain ends at EOF, or once the daemon has exited and the pipe is
    # empty: a grandchild that keeps the pipe open would otherwise hold it
    # until close_io's DRAIN_GRACE (#341). Either way it writes a last line
    # that has no newline. After a write fails (EPIPE from a tool stderr that
    # went away), the drain keeps reading and drops the lines, so the daemon
    # never blocks on a full pipe. The outer rescue swallows the benign
    # EBADF/IOError raised when close_io closes the pipe under an in-flight
    # read, so the thread never ends with an error that close_io's join would
    # re-raise.
    #
    # @param io [IO] the daemon's stderr pipe.
    # @return [nil]
    def drain_stderr(io)
      writable = true
      pending = "".b
      loop do
        # Read the exit before the pipe: everything the daemon wrote is in the
        # pipe by the time it has exited, so an empty read after it is the end.
        exited = @wait_thr && !@wait_thr.alive?
        chunk = io.read_nonblock(4096, exception: false)
        break if chunk.nil?

        if chunk == :wait_readable
          # After the exit, one more quiet poll before stopping, so a mutant
          # child's last line, written just after the daemon died, still shows.
          ready = io.wait_readable(DRAIN_POLL)
          break if exited && !ready

          next
        end
        pending << chunk.b
        # Nothing new can be emitted before a newline, so a long line is not
        # rescanned on every read.
        next unless chunk.include?("\n")

        ready, pending = Redaction.take_redactable(pending, flush: false)
        writable &&= write_redacted(ready) if writable && !ready.empty?
      rescue Errno::EINTR # a signal cut the read short; read again
        next
      end
      if writable && !pending.empty?
        ready, = Redaction.take_redactable(pending, flush: true)
        write_redacted(ready) unless ready.empty?
      end
      nil
    rescue StandardError
      nil
    end

    # Write daemon stderr to the tool's stderr, redacted. One line at a time,
    # unless a password form itself contains a newline: then the chunk is one
    # redaction so the form is not split. A failed redaction still keeps each
    # ordinary line's break.
    #
    # @param chunk [String] raw bytes, with or without a trailing newline.
    # @return [Boolean] false when the write failed.
    def write_redacted(chunk)
      return true if chunk.nil? || chunk.empty?

      if chunk.include?("\n") && Redaction.newline_forms.any?
        write_redacted_piece(chunk)
      else
        chunk.each_line { |line| write_redacted_piece(line) }
      end
      true
    rescue StandardError
      false
    end

    # Write one piece of daemon stderr, redacted. The trailing newline is kept
    # outside the replacement.
    #
    # @param line [String]
    # @return [void]
    def write_redacted_piece(line)
      newline = line.end_with?("\n")
      body = (newline ? line.chomp("\n") : line).dup.force_encoding(Encoding::UTF_8)
      body.scrub! unless body.valid_encoding? # an invalid byte must not stop the drain
      @errio.write(with_capture_note(Redaction.text(body)))
      @errio.write("\n") if newline
    end

    # Adds the load note ({.with_load_env_hint}) to the first capture warning
    # that reports a missing file (#517). The daemon prints that warning in
    # the app, which cannot see the dropped variables; the drain runs here,
    # which can. Later warnings stay as they are, so one note does not repeat
    # on every line of a suite that cannot load its helper. A piece holds
    # more than one line when a password form spans a newline. The warning
    # names the error without --verbose since #537, so the note shows in the
    # first run.
    #
    # @api private
    # @param text [String] redacted daemon stderr, without its last newline.
    # @return [String]
    def with_capture_note(text)
      return text if @capture_noted || !text.include?(COVERAGE_SKIPPED)

      text.split("\n", -1).map do |line|
        next line if @capture_noted || !line.start_with?(COVERAGE_SKIPPED)

        noted = with_load_env_hint(line)
        @capture_noted = true unless noted.equal?(line)
        noted
      end.join("\n")
    end

    # Close the IPC pipes, stop the stderr-drain thread, and reap the daemon so a
    # respawn or quit leaves no leaked fd, thread, or zombie.
    #
    # @return [void]
    def close_io
      # A wedged daemon may never read the closed stdin, so the reap below would
      # wait forever: kill it first. An exited daemon makes this a no-op.
      begin
        Process.kill(:KILL, @wait_thr.pid) if @wait_thr&.alive?
      rescue Errno::ESRCH
        nil # it exited between the check and the kill
      end
      # The drain ends on its own once the daemon has exited and the pipe is
      # empty, writing a boot error with no final newline. Wait for that, then
      # stop it BEFORE closing its fd (avoids an EBADF mid-read).
      @drain&.join(DRAIN_GRACE)
      @drain&.kill
      [@stdin, @stdout, @stderr].each { |io| io&.close rescue nil } # rubocop:disable Style/RescueModifier
      @wait_thr&.join # reap the exited daemon so respawn/quit leaves no zombie
      @stdin = @stdout = @stderr = @drain = @wait_thr = nil
    end
  end
end
