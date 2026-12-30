# frozen_string_literal: true

require "fileutils"
require_relative "parser"
require_relative "result"
require_relative "coverage_map"
require_relative "daemon_client"
require_relative "progress"
require_relative "job_plan"
require_relative "orphan_guard"
require_relative "reach_probe"

module Mutineer
  # Daemon execution backend. Boots the app ONCE in a persistent subprocess under
  # the app's own bundle and forks per mutant, so a Rails run pays the boot cost
  # once instead of per mutant. Tool-side this only discovers jobs and builds the
  # ready-to-`load` payload (Prism); the daemon needs no Prism/mutineer.
  #
  # When jobs > 1 each worker runs against its OWN database, which is what makes
  # `--jobs N` safe under Rails (#26): parallel verdicts are identical to serial.
  #
  # Job collection, `--since` filtering and coverage selection live in {JobPlan},
  # which the in-process path calls too, so the daemon path can never drift from
  # it on which mutants run or which tests narrow a mutant (score parity).
  #
  # Unlike {ExternalBackend}, which is a leaf {Runner} calls into, this module owns
  # its orchestration and takes that shared vocabulary from {JobPlan}.
  module DaemonBackend
    # Default per-mutant timeout on the daemon path (seconds), overridden by
    # config.daemon_timeout. Coverage narrowing usually keeps each job short; this
    # still covers a slow suite or full-suite fallback when the map is unavailable.
    # Named like its in-process counterpart {Isolation::DEFAULT_TIMEOUT}, not like
    # {ExternalBackend::SMOKE_TIMEOUT}, which bounds a different thing.
    DEFAULT_TIMEOUT = 60

    # The daemon's per-mutant tempfile, written into the source dir so
    # require_relative resolves. The leading dot hides it from Zeitwerk (#253);
    # older versions wrote it without one. Daemon files only, unlike the boot
    # sweeps ({OrphanGuard::TEMP_BASENAME}): this sweep runs after the boot and
    # waits up to {SWEEP_GRACE} while any file it matches is still owned, so a
    # parallel in-process run's live files would add that wait to every daemon run.
    DAEMON_TEMP_GLOB = "{.,}mutineer_daemon#{"[0-9]" * 8}-*.rb"

    # Seconds the end-of-run sweep waits for an orphaned child to die. Its
    # watchdog notices a dead daemon within {OrphanGuard::POLL}.
    SWEEP_GRACE = (OrphanGuard::POLL * 2) + 0.5

    # Full daemon run: collect jobs, build the coverage map once, then execute
    # serially or across N worker daemons. Fail-fast forces serial so the survivor
    # set matches jobs 1.
    #
    # @param config [Mutineer::Config] run configuration (daemon set).
    # @param operator_classes [Array<Class>] resolved operators.
    # @return [Array(Mutineer::AggregateResult, Hash<String,String>, Hash)] aggregate,
    #   source map, and the {JobPlan.collect_jobs} extras.
    def self.execute(config, operator_classes)
      return capture_map(config) if config.capture_only

      jobs, ignored_results, source_map, extras = JobPlan.collect_jobs(config, operator_classes)
      jobs, ignored_results, extras[:unscoped_mutants] =
        JobPlan.scope_since(jobs, ignored_results, source_map, config, extras: extras)

      # Nothing to mutate (`--since` matched no changed line, or every mutant is
      # suppressed). Return before booting anything: the coverage daemon and the
      # worker daemons below each boot the whole app, and README documents
      # `--since origin/<base>` for PR CI, where a docs-only PR is routine.
      return [AggregateResult.new(ignored_results), source_map, extras] if jobs.empty?

      # With `since_paired_tests`, keep only the tests paired with the sources
      # that have a job (#496). The daemon still gets every source.
      narrowed_config = JobPlan.narrow_tests_for_since(config, jobs)
      narrowed = !narrowed_config.equal?(config)
      extras[:tests_narrowed] = narrowed
      config = narrowed_config
      abs_tests = config.tests.map { |t| File.expand_path(t, config.project_root) }

      # Worker count = resolved --jobs, capped at the job count (no idle daemons).
      # >1 → N concurrent daemon handles, each on its OWN worker DB (N-handles, the
      # spike-proven shape). 1 → the serial single-daemon path. --fail-fast forces
      # serial: parallel's stop flag fires on the first survivor by WALL-CLOCK, not
      # input index, so the verdict set would diverge from serial (a different,
      # non-deterministic survivor set/score). The "identical to --jobs 1" guarantee
      # below only holds when fail-fast cannot race.
      # A second database config is only known after the app boots, so the first
      # daemon can still lower this count before any worker starts.
      worker_count = [config.jobs || 1, 1].max
      worker_count = 1 if config.fail_fast
      worker_count = [worker_count, jobs.size].min

      # One booted process copies worker databases, then builds the coverage map.
      # A cached map still provisions: the copy has to happen while no worker is
      # connected to the template database. That process keeps its database lock
      # until the run ends in a serial Rails run, and until the worker daemons
      # have taken theirs in a parallel run (#416).
      prepare_client = nil
      # #495: phase seconds for the report. The worker daemons' boots add to boot_seconds.
      timing = { boot_seconds: nil, coverage_seconds: nil, clean_check_seconds: nil, mutants_seconds: nil }
      begin
        # Under --since the clean check runs only the tests of the sources
        # that hold a mutant, as in-process (#594). --only keeps the wide check.
        mutant_sources = jobs.map { |subject,| subject.file }.uniq if config.since && !config.only
        coverage_map, worker_count, prepare_client, clean_check =
          prepare_run(config, abs_tests, worker_count, timing, narrowed: narrowed, mutant_sources: mutant_sources)
        extras[:narrowed_clean_failed] = coverage_map&.narrowed_clean_failed # #728

        results =
          if worker_count > 1
            run_parallel(jobs, worker_count, config, abs_tests, coverage_map, source_map, prepare_client, timing,
                         clean_check: clean_check)
          else
            run_serial(jobs, config, abs_tests, coverage_map, source_map, prepare_client, timing,
                       clean_check: clean_check)
          end
      ensure
        # run_serial quits this client when a Rails run ends, or once its worker
        # has booted in a run without rails. run_parallel quits it once workers
        # hold locks. Quit again here when they never reached that point.
        # A second quit is a no-op.
        prepare_client&.quit
      end

      extras[:timing] = timing
      [AggregateResult.new(results + ignored_results), source_map, extras]
    ensure
      sweep_daemon_temps(config)
    end

    # Removes daemon mutant files left in the source dirs, on every exit path.
    # The daemon sweeps at boot, but an empty run boots nothing, and a daemon
    # that dies mid-mutant orphans a child that lives on until its watchdog
    # fires (#250). The respawned daemon sweeps before that, and a run that
    # ends or aborts right after the crash does too. So a file whose owner is
    # still alive gets {SWEEP_GRACE} to go. A clean run leaves no file and pays
    # nothing. A file a concurrent run still owns stays in place, but looks the
    # same as a dying child's, so this run then waits the full grace.
    #
    # @param config [Mutineer::Config] the run config.
    # @return [void]
    def self.sweep_daemon_temps(config)
      dirs = JobPlan.source_dirs(config)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SWEEP_GRACE
      loop do
        still_owned = JobPlan.sweep_orphans(dirs, DAEMON_TEMP_GLOB)
        break if still_owned.empty?
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.1
      end
    rescue SystemCallError
      nil # never replace the run's own result or exception with a cleanup error
    end

    # Build the coverage map via a short-lived daemon (boots the app once, captures
    # per-test coverage app-side, ships the map back). Returns a query-only
    # CoverageMap, or nil when the build fails / returns empty. Callers then run the
    # full --test set. An empty map that came with boot lines returns a map with
    # those lines only: it narrows nothing, but still classifies `ran_at_load`.
    # Each capture is bounded by capture_timeout (#101); the client's wait for
    # the whole map is not, because its length grows with the number of test
    # files. A normal nonempty map scores like in-process;
    # nil falls back to the full suite (more testing, not comparable).
    #
    # @param config [Mutineer::Config] the run config.
    # @param abs_tests [Array<String>] absolute --test paths.
    # @return [Mutineer::CoverageMap, nil]
    def self.build_coverage_map(config, abs_tests)
      client = DaemonClient.new(boot: boot_config(config, abs_tests, coverage: true),
                                app_root: config.project_root).start
      begin
        coverage_map_from_client(client, config)
      ensure
        client.quit
      end
    rescue DaemonBootTimeout
      raise
    rescue DaemonBootError => e
      warn_coverage_fallback("#{e.class}: #{e.message}")
      nil
    end

    # Boot the first daemon, copy worker databases, then read the coverage map
    # from that same process. A boot failure still falls back to the full test
    # set. A provisioning failure does not: it stops the run.
    #
    # @param config [Mutineer::Config]
    # @param abs_tests [Array<String>]
    # @param worker_count [Integer] slots requested before the database count is known.
    # @return [Array] the coverage map (or nil), the worker count to start,
    #   the prepare daemon, and the deadline in seconds of the clean check a
    #   worker must run before the fallback to every kept test (#733, #758),
    #   or nil when the build ran it. The caller quits that daemon when a
    #   serial Rails run ends, once the worker has booted in a serial run
    #   without rails, or after the worker daemons of a parallel run hold
    #   their locks. It is nil when this process could not boot one.
    # @param timing [Hash] phase seconds; this fills boot, coverage and clean check.
    # @param narrowed [Boolean] passed to {coverage_map_from_client} (#496).
    # @param mutant_sources [Array<String>, nil] passed to {boot_config} (#594).
    def self.prepare_run(config, abs_tests, worker_count, timing = {}, narrowed: false, mutant_sources: nil)
      client = nil
      boot_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        client = DaemonClient.new(boot: boot_config(config, abs_tests, coverage: true, mutant_sources: mutant_sources),
                                  app_root: config.project_root).start
      rescue DaemonBootTimeout
        raise
      rescue DaemonBootError => e
        warn_coverage_fallback("#{e.class}: #{e.message}", narrowed: narrowed, capture_only: config.capture_only,
                                                           unchecked: true)
        # No daemon listed a Rails app's databases, so no second worker may
        # share them. A --boot app without --rails has no database routing,
        # and it keeps its worker count with no shared-store warning (#696).
        unknown = { "error" => "the first daemon did not boot" }
        timing[:boot_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - boot_started
        return [nil, config.rails ? worker_count_for(unknown, [], worker_count) : worker_count, nil,
                fallback_clean_seconds(config)]
      end

      begin
        # Raises ConfigError when shared_databases lists the primary database.
        worker_count = worker_count_for(client.databases, config.shared_databases, worker_count)
        warn_unrouted_workers(config, client, worker_count)
        # Raises DaemonBootError. Callers must not score mutants after this.
        client.provision(worker_count)
        timing[:boot_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - boot_started
        coverage_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        clean_check = nil
        on_unchecked = ->(measured) { clean_check = fallback_clean_seconds(config, measured) }
        coverage_map = coverage_map_from_client(client, config, timing, narrowed: narrowed,
                                                                        capture_only: config.capture_only,
                                                                        on_unchecked: on_unchecked)
        # The daemon runs the clean checks inside its map build; report them apart.
        timing[:coverage_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - coverage_started - timing[:clean_check_seconds].to_f
        [coverage_map, worker_count, client, clean_check]
      rescue Exception # rubocop:disable Lint/RescueException
        # An interrupt must also quit it, or the daemon keeps its database lock.
        client.quit
        raise
      end
    end

    # Warns once per run when more than one worker runs and no worker gets a
    # database of its own: a `--boot` run without `--rails` in an app with
    # ActiveRecord (#625), a `--rails` run whose daemon could not route
    # databases, or a `--rails` app with no ActiveRecord (#640). The count is
    # kept: Mutineer cannot know if the tests write to a shared store. Silent
    # for a `--boot` app with no ActiveRecord at boot, also one whose test
    # helper loads it (#702). Also warns when the workers
    # connect from a hash, so a `connects_to` can move them back to the base
    # database (the report's "hash_route", #695).
    #
    # @param config [Mutineer::Config] the run config (reads `rails`).
    # @param client [Mutineer::DaemonClient] the booted first daemon.
    # @param worker_count [Integer] the workers that run.
    # @return [void]
    def self.warn_unrouted_workers(config, client, worker_count)
      return unless worker_count > 1

      if client.databases
        return unless client.databases["hash_route"]

        warn "[mutineer] this app's primary database has no declared config with the settings of its connection, so a " \
             "`connects_to` in a test can move a worker back to the shared test database (#695). Mutineer keeps " \
             "#{worker_count} workers. If the app calls connects_to, a verdict can be wrong: pass --jobs 1."
        return
      end

      if client.active_record
        cause = config.rails ? "" : " (--boot without --rails)"
        fix = config.rails ? "Pass --jobs 1." : "Pass --jobs 1, or --rails if this is a Rails app."
        warn "[mutineer] the workers get no database of their own in this run#{cause}. Mutineer keeps #{worker_count} workers. " \
             "If the tests write to this app's test database, the workers can change each other's data and a verdict can be wrong. #{fix}"
      elsif config.rails
        warn "[mutineer] this app has no ActiveRecord database, so Mutineer cannot give each worker its own data. " \
             "Mutineer keeps #{worker_count} workers. If the tests write to a shared store (Redis, files, another " \
             "database library), a verdict can be wrong: pass --jobs 1."
      end
    end

    # The worker count once the booted app's databases are known. Each worker
    # copies only the primary database, so a second database forces one worker
    # unless `shared_databases` lists it. Listing the primary is a config error.
    # A failed lookup also forces one worker: a database nobody counted must
    # never be shared by accident.
    #
    # @param databases [Hash, nil] the daemon's report: "names" and "primary",
    #   or "error" (with "primary" when it resolves). nil when the app has no
    #   worker-DB adapter.
    # @param shared [Array<String>] the `shared_databases` config names.
    # @param worker_count [Integer] the workers requested.
    # @return [Integer] the workers to start.
    # @raise [Mutineer::ConfigError] when `shared` lists the primary database.
    def self.worker_count_for(databases, shared, worker_count)
      return worker_count if databases.nil?

      primary = databases["primary"]
      if shared.include?(primary)
        raise ConfigError, "shared_databases lists #{primary}, the database each worker copies. " \
                           "List only the other databases, the ones parallel workers may share."
      end

      if databases["error"]
        if worker_count > 1
          warn "[mutineer] could not list this app's databases (#{databases["error"]}); Mutineer runs one worker."
        end
        return 1
      end

      names = Array(databases["names"])
      unknown = shared - names
      if unknown.any?
        warn "[mutineer] shared_databases names no test database: #{unknown.join(", ")}. " \
             "This app has #{names.join(", ")}."
      end

      unshared = names - shared
      return worker_count unless unshared.size > 1 && worker_count > 1

      outside = shared.empty? ? "" : " outside shared_databases"
      warn "[mutineer] this app has #{unshared.size} databases#{outside}; Mutineer runs one worker. " \
           "Parallel runs support one database. To run in parallel, list each one " \
           "your tests never use under shared_databases: #{(unshared - [primary]).join(", ")}."
      1
    end

    # Turn one daemon's coverage reply into a map. Does not start or stop the daemon.
    #
    # @param client [Mutineer::DaemonClient]
    # @param config [Mutineer::Config]
    # @param timing [Hash] phase seconds; this sets the clean check from the reply.
    # @param narrowed [Boolean] true when `since_paired_tests` narrowed the
    #   test list. An empty map from a capture that worked is then a real map
    #   (its mutants are no_coverage, as in the full run), not a fallback (#496).
    # @param capture_only [Boolean] a --capture-only run (#739): the messages
    #   say that the run stops, not that every mutant runs.
    # @param on_unchecked [Proc, nil] called when the map falls back and no
    #   clean check ran every kept test: the daemon died or failed during the
    #   build (#733), or no test recorded coverage and a capture failed (#758).
    #   It gets the deadline the daemon measured, or nil.
    # @return [Mutineer::CoverageMap, nil]
    def self.coverage_map_from_client(client, config, timing = {}, narrowed: false, capture_only: false, on_unchecked: nil)
      data = client.coverage
      # #495: read it here, so a reply with an empty map keeps it too.
      timing[:clean_check_seconds] = data["clean_check_seconds"] if data.is_a?(Hash)
      # A red unmutated suite must abort, even when the shipped map is empty.
      # Falling back to the full --test set would treat those failures as kills.
      if data.is_a?(Hash) && Array(data["failed_clean_tests"]).any?
        begin
          JobPlan.abort_if_unclean!(CoverageMap.from_data(
            map: data["map"] || {},
            failed_test_files: data["failed_test_files"] || [],
            project_root: config.project_root,
            failed_clean_tests: data["failed_clean_tests"],
            failed_clean_details: data["failed_clean_details"] || {},
            clean_timeouts: data["clean_timeouts"] || {}
          ), framework: config.framework)
        rescue SmokeCheckError => e
          # After the cut of the failure report, so the note is never cut off (#500).
          raise SmokeCheckError, DaemonClient.with_load_env_hint(e.message)
        end
      end

      # #729: the fallback runs every --test file with each mutant. The daemon
      # checks them all clean first; when it could not, a red one would count
      # as a kill, so stop instead.
      if data.is_a?(Hash) && data["error"] && data["fallback_unchecked"]
        consequence = if capture_only
                        "--capture-only stops."
                      else
                        "Without a map every mutant runs every --test file, so a failing one would count as a kill."
                      end
        raise SmokeCheckError, "the daemon could not build the coverage map (" \
                               "#{DaemonClient.with_load_env_hint(data["error"])}), and could not check the " \
                               "unmutated --test files either. #{consequence} Fix the cause and run again."
      end

      if narrowed && data.is_a?(Hash) && data["map"] == {} && data["error"].nil?
        empty = CoverageMap.from_data(map: {}, failed_test_files: data["failed_test_files"] || [],
                                      project_root: config.project_root, load_lines: data["load_lines"] || [],
                                      load_methods: data["load_methods"] || [],
                                      clean_check_seconds: data["clean_check_seconds"])
        # As in process: no coverage and a failed capture stops the run.
        JobPlan.abort_if_unclean!(empty, framework: config.framework)
        warn "[mutineer] --since: the test files since_paired_tests kept cover no source line, so every mutant " \
             "that did not run at load scores no_coverage. Run without --since-paired-tests to check."
        return empty
      end

      unless data && !(data["map"] || {}).empty?
        failed = data.is_a?(Hash) ? Array(data["failed_test_files"]) : []
        reason = (data["error"] if data.is_a?(Hash)) ||
                 (failed.any? ? "no test recorded coverage, and capture failed for #{failed.join(", ")}" : "empty map")
        # A reply with an error ran the fallback check (#729). No reply means
        # the daemon died mid-build (#733). A build that finished left the
        # files whose capture failed out of its clean check (#758).
        unchecked = !data.is_a?(Hash) || (data["error"].nil? && failed.any?)
        warn_coverage_fallback(reason, narrowed: narrowed, capture_only: capture_only, unchecked: unchecked)
        on_unchecked&.call(data && data["fallback_clean_timeout"]) if unchecked
        # No narrowing ({job_result} runs every test), but the lines and
        # methods that ran at boot still classify a survivor on one of them.
        load_lines = data.is_a?(Hash) ? Array(data["load_lines"]) : []
        load_methods = data.is_a?(Hash) ? Array(data["load_methods"]) : []
        # A wide retry the daemon named (#728) is kept, though the save failed.
        narrowed_failed = data.is_a?(Hash) ? data["narrowed_clean_failed"] : nil
        return nil if load_lines.empty? && load_methods.empty? && narrowed_failed.nil?

        return CoverageMap.from_data(map: {}, failed_test_files: [], project_root: config.project_root,
                                     load_lines: load_lines, load_methods: load_methods, fallback: true,
                                     narrowed_clean_failed: narrowed_failed)
      end

      CoverageMap.from_data(map: data["map"], failed_test_files: data["failed_test_files"] || [],
                            project_root: config.project_root, load_lines: data["load_lines"] || [],
                            load_methods: data["load_methods"] || [],
                            clean_check_seconds: data["clean_check_seconds"],
                            narrowed_clean_failed: data["narrowed_clean_failed"])
    rescue DaemonBootTimeout
      raise # a second daemon for the mutant runs would hang just as long
    rescue DaemonBootError => e
      warn_coverage_fallback("#{e.class}: #{e.message}", narrowed: narrowed, capture_only: capture_only, unchecked: true)
      on_unchecked&.call(nil)
      nil
    end

    # The id of the clean check request; mutant ids are job indices (0 and up).
    CLEAN_CHECK_REQUEST_ID = -1

    # Runs every kept test unmutated on a worker daemon before any mutant, when
    # the map build did not check them all (#733, #758). The fallback runs all of them
    # with each mutant, so a red one would count as a kill.
    #
    # @api private
    # @param client [Mutineer::DaemonClient] a booted worker daemon.
    # @param config [Mutineer::Config]
    # @param abs_tests [Array<String>] every kept test.
    # @param timing [Hash] the run's phase seconds; this adds to `:clean_check_seconds`.
    # @param seconds [Numeric] the deadline ({fallback_clean_seconds}).
    # @return [void]
    # @raise [Mutineer::SmokeCheckError] when a test fails, the run times out, or
    #   the check cannot run.
    def self.check_fallback_clean!(client, config, abs_tests, timing, seconds)
      label = CoverageMap::FALLBACK_CLEAN_LABEL
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      verdict = client.request(id: CLEAN_CHECK_REQUEST_ID, payload: nil, tests: abs_tests, timeout: seconds)
      # Added: a build with failed captures may have timed a check of the other files (#758).
      timing[:clean_check_seconds] = timing[:clean_check_seconds].to_f + (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      return if verdict == "survived"

      if verdict == "error"
        raise SmokeCheckError, "the daemon could not run the unmutated --test files before its fallback " \
                               "(#{client.last_cause.to_s.empty? ? "a test ended the process before the suite finished" : client.last_cause}). Without a map every mutant runs every --test file, so a " \
                               "failing one would count as a kill. Fix the cause and run again."
      end

      failed = { failed_clean_tests: [label] }
      failed[:clean_timeouts] = { label => seconds } if verdict == "timeout"
      JobPlan.abort_if_unclean!(CoverageMap.from_data(map: {}, failed_test_files: [], project_root: config.project_root,
                                                      **failed), framework: config.framework)
    end
    private_class_method :check_fallback_clean!

    # The deadline of {check_fallback_clean!}: the one the daemon measured, and
    # at least {CoverageMap::FALLBACK_CLEAN_TIMEOUT_FACTOR} capture timeouts, as
    # for the daemon's own fallback check (#736).
    #
    # @api private
    # @param config [Mutineer::Config]
    # @param measured [Numeric, nil] the reply's deadline; nil with no reply.
    # @return [Numeric] seconds.
    def self.fallback_clean_seconds(config, measured = nil)
      floor = (config.capture_timeout || CoverageMap::DEFAULT_CAPTURE_TIMEOUT) * CoverageMap::FALLBACK_CLEAN_TIMEOUT_FACTOR
      [floor, measured].compact.max
    end
    private_class_method :fallback_clean_seconds

    # Stderr note when daemon coverage is unavailable (every kept test per mutant).
    #
    # @api private
    # @param reason [String] short cause (boot error message, empty map, …).
    # @param narrowed [Boolean] `since_paired_tests` narrowed the test list, so
    #   the mutants run against that narrowed list, not the full one (#496).
    # @param capture_only [Boolean] a --capture-only run (#739): it runs no
    #   mutant, so the line says that the run stops. An empty map can
    #   still be on disk, so the line does not say that none was saved.
    # @param unchecked [Boolean] the first worker runs those tests unmutated
    #   before any mutant, and a red one stops the run (#733, #758).
    # @return [void]
    def self.warn_coverage_fallback(reason = "unknown", narrowed: false, capture_only: false, unchecked: false)
      if capture_only
        warn "[mutineer] daemon coverage map unavailable (#{DaemonClient.with_load_env_hint(reason)}); --capture-only stops."
        return
      end
      tests = narrowed ? "the test files since_paired_tests kept" : "the full --test set"
      first = unchecked ? "checking the unmutated tests first, then " : ""
      # A missing file gets the dropped RUBYOPT/RUBYLIB note, as a mutant does (#500).
      warn "[mutineer] daemon coverage map unavailable (#{DaemonClient.with_load_env_hint(reason)}); #{first}running every " \
           "mutant against #{tests} (score not comparable to an in-process run)."
    end
    private_class_method :warn_coverage_fallback

    # A --capture-only run (#739): the first daemon builds and saves the
    # coverage map, with the clean check, and no worker daemon starts. A map
    # that could not be built raises, so the run exits 1.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration (daemon and capture_only set).
    # @return [Array(Mutineer::AggregateResult, Hash, Hash)] an empty result,
    #   an empty source map, and `{ capture_only: true, failed_test_files: [...] }`.
    # @raise [Mutineer::SmokeCheckError] when the map could not be built.
    def self.capture_map(config)
      abs_tests = config.tests.map { |t| File.expand_path(t, config.project_root) }
      coverage_map, _count, client = prepare_run(config, abs_tests, 1)
      if coverage_map.nil? || coverage_map.fallback?
        raise SmokeCheckError, "--capture-only could not build the coverage map (the line above gives the reason)"
      end

      [AggregateResult.new([]), {}, { capture_only: true, failed_test_files: coverage_map.failed_test_files }]
    ensure
      client&.quit # execute's ensure sweeps the daemon temps
    end
    private_class_method :capture_map

    # Serial path: one worker daemon (worker 0), one mutant at a time. Honors
    # --fail-fast (stop at the first survivor). In a Rails run the prepare
    # daemon stays up until the run ends, so its lock still covers the
    # databases while the worker daemon respawns after a crash (#416). A run
    # without `rails` takes no database lock, so it quits that daemon once
    # the worker has booted.
    #
    # @api private
    # @param prepare_client [Mutineer::DaemonClient, nil] the daemon that copied
    #   the databases. Quit when this run ends, after the last mutant. nil when
    #   the first daemon did not boot: a Rails worker then boots as "solo", so
    #   it takes the run lock and copies its own database itself (#416).
    # @param timing [Hash] phase seconds; this adds the worker boot and sets the mutant runs.
    # @param clean_check [Numeric, nil] the deadline in seconds to run every kept
    #   test unmutated first (#733); nil runs no check.
    # @return [Array<Mutineer::Result>] results in input order.
    def self.run_serial(jobs, config, abs_tests, coverage_map, source_map, prepare_client = nil, timing = {},
                        clean_check: nil)
      client = nil
      begin
        boot_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        db_role = prepare_client.nil? && config.rails ? "solo" : nil
        # Assigned before start, so the ensure quits a daemon interrupted mid-boot.
        client = DaemonClient.new(boot: boot_config(config, abs_tests, db_role: db_role),
                                  app_root: config.project_root)
        client.start
        timing[:boot_seconds] = timing[:boot_seconds].to_f + (Process.clock_gettime(Process::CLOCK_MONOTONIC) - boot_started)
        unless config.rails
          prepare_client&.quit
          prepare_client = nil
        end
        check_fallback_clean!(client, config, abs_tests, timing, clean_check) if clean_check
        results = []
        progress = Progress.new(jobs.size)
        mutants_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        jobs.each_with_index do |job, i|
          r = job_result(job, i, client, 0, config, coverage_map, abs_tests, source_map)
          results << r
          progress.tick
          break if config.fail_fast && r.survived?
        end
        timing[:mutants_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - mutants_started
        results
      ensure
        begin
          prepare_client&.quit
        ensure
          client&.quit
        end
      end
    end

    # Parallel path: N daemon handles, each pinned to its own worker slot (own DB).
    # A shared queue of job indices feeds N tool-side threads; results are placed by
    # input index so the verdict set matches serial. Callers must not pass fail_fast
    # here ({execute} forces serial for fail-fast). Per-mutant crashes are classified
    # in {job_result}, shared with the serial path. Any error that escapes a worker
    # (a {DaemonBootError}, or a defect) clears the queue, and the run ends once
    # every worker has joined, rather than scoring the remainder first.
    #
    # @api private
    # @param prepare_client [Mutineer::DaemonClient, nil] the daemon that copied
    #   the databases. Quit once every worker has booted and taken its lock.
    # @param timing [Hash] phase seconds; this adds the worker boots and sets the mutant runs.
    # @param clean_check [Numeric, nil] the deadline in seconds to run every kept
    #   test unmutated first, on the first worker (#733); nil runs no check.
    # @return [Array<Mutineer::Result>] one result per input job, in input order.
    def self.run_parallel(jobs, worker_count, config, abs_tests, coverage_map, source_map, prepare_client = nil,
                          timing = {}, clean_check: nil)
      results  = Array.new(jobs.size)
      progress = Progress.new(jobs.size)
      queue    = Queue.new
      errors   = Queue.new
      jobs.each_index { |i| queue << i }

      # Both lists grow one entry at a time, so a refused spawn part-way (EMFILE
      # under a high --jobs) or a Ctrl-C leaves the ensure below every daemon
      # already up. Each client joins its list before it starts, so one
      # interrupted mid-boot is quit too. The prepare daemon stays up through
      # this loop so its lock still covers the databases until each worker
      # holds one.
      clients = []
      threads = []
      boot_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        worker_count.times do
          clients << DaemonClient.new(boot: boot_config(config, abs_tests, parallel: true),
                                      app_root: config.project_root)
          clients.last.start
        end
      ensure
        prepare_client&.quit
      end
      timing[:boot_seconds] = timing[:boot_seconds].to_f + (Process.clock_gettime(Process::CLOCK_MONOTONIC) - boot_started)
      check_fallback_clean!(clients.first, config, abs_tests, timing, clean_check) if clean_check

      mutants_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      finished = Queue.new
      clients.each_with_index do |client, worker|
        threads << Thread.new do
          loop do
            i = begin
              queue.pop(true)
            rescue ThreadError
              break
            end
            results[i] = job_result(jobs[i], i, client, worker, config, coverage_map, abs_tests, source_map)
            progress.tick
          end
          # #495: before the quit in `ensure`, as run_serial stops its timer.
          finished << Process.clock_gettime(Process::CLOCK_MONOTONIC)
        rescue Exception => e # rubocop:disable Lint/RescueException
          # The daemon gave up for good, or a defect escaped. Stop feeding the
          # other workers, so they stop after their current mutant, and hand the
          # error to the main thread. The thread itself ends cleanly.
          queue.clear
          errors << e
        ensure
          client.quit
        end
      end
      # Join every worker before raising, so all daemons have quit and the
      # end-of-run sweep sees each child gone.
      threads.each(&:join)
      last = Array.new(finished.size) { finished.pop }.max
      timing[:mutants_seconds] = last - mutants_started if last
      raise errors.pop unless errors.empty?

      # Every job was popped by some worker and every pop assigns, so no slot can
      # be nil here: a worker error is raised above instead.
      results
    ensure
      # An exception from outside (Ctrl-C, a caller's Timeout) skips the joins
      # above. Kill every worker first, so their daemons quit at the same time,
      # then wait for them. A second Ctrl-C during that wait still exits.
      queue&.clear
      threads&.each(&:kill)
      threads&.each(&:join)
      # Quit every client too. One may have no thread yet (startup failed or
      # was interrupted), and a thread killed before its block began never runs
      # its own ensure. A second quit of a client is a no-op.
      clients&.each(&:quit)
    end

    # Build the payload for one job, run it on the given daemon/worker, and attach
    # the subject/mutation/id. Shared body of both daemon paths, so `--jobs 1` and
    # `--jobs N` classify an identical fault identically.
    #
    # Error model, in one place because both paths call this: a crash while running
    # ONE mutant is {DaemonClient}'s business: it respawns and answers `"error"`.
    # Nothing is caught here on purpose — anything reaching this far is either
    # {DaemonBootError}, which must end the run, or a defect, which must stay visible.
    #
    # @param job [Array(Mutineer::Subject, Mutineer::Mutation, String)] the work item.
    # @param req_id [Integer] request id (echoed back for IPC ordering safety).
    # @param client [Mutineer::DaemonClient] the daemon handle to run on.
    # @param worker [Integer] the worker slot (→ worker DB) this daemon routes to.
    # @api private
    # @raise [Mutineer::DaemonBootError] when the daemon has given up; ends the run.
    # @return [Mutineer::Result] the decorated result.
    def self.job_result(job, req_id, client, worker, config, coverage_map, abs_tests, source_map)
      subject, mutation, id = job
      source  = source_map[subject.file]
      mutated = mutation.apply(source)
      # Skip an invalid mutant tool-side: never ship a payload that would fail to
      # load and read as a false `killed`.
      # Narrow to covering tests (shared with the in-process path via
      # JobPlan.coverage_selection, so scores match). :verdict = no_coverage/uncapturable,
      # no fork. No map, or the fallback map of a failed build (boot lines only)
      # → run every test the run kept, not narrowed by coverage. A narrowed
      # run's empty map from a capture that worked is a real map (#496).
      sel = coverage_map && (!coverage_map.map.empty? || !coverage_map.fallback?) &&
            JobPlan.coverage_selection(subject.file, mutation, subject, source, coverage_map)
      seconds = nil # #495: set only when a request ran the mutant
      r =
        if Parser.invalid?(mutated)
          Result.skipped
        elsif sel && sel[0] == :verdict
          sel[1]
        elsif subject.unplaceable?("reload") # the daemon always reloads the whole file
          # A :maybe mutant that cannot be placed stays no_coverage, as in-process.
          sel && sel[0] == :maybe ? Result.no_coverage : Result.unplaceable
        else
          # Same probe as in-process (#345, #493): the daemon child loads this text.
          candidate = JobPlan.stored_block_candidate?(sel && sel[0], subject.file, mutation, subject, source,
                                                      coverage_map)
          sentinel = (sel && sel[0] == :maybe) || candidate ? ReachProbe.sentinel : nil
          reach_key = sentinel && ReachProbe.reach_key
          begin
            # The same text as in-process (Runner.run): a hook-block def placed
            # (#297), a live superclass kept (#492, #512, #503).
            # The daemon child writes the placement record, and this process
            # reads it after the reply (#712).
            placement = JobPlan.placement_record(subject, File.expand_path(config.cache_dir, config.project_root))
            code, hook_def = JobPlan.reload_code(mutated, mutation, subject, source,
                                                 reach_path: sentinel&.path, reach_key: reach_key,
                                                 placement_path: placement)
            payload = { "code" => code, "source_file" => File.expand_path(subject.file, config.project_root) }
            if hook_def
              payload["hook_def"] = hook_def.to_h { |key, value| [key.to_s, key == :name ? value.to_s : value] }
            end
            # #479: Runner.execute set the log for this run; the child appends to it.
            payload["callback_growth_log"] = ReloadGuards.callback_growth_log if ReloadGuards.callback_growth_log
            # The daemon clears these after load and before tests (#345).
            if sentinel
              payload["reach_path"] = sentinel.path
              payload["reach_key"] = reach_key
            end
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            verdict = client.request(
              id: req_id, worker: worker, timeout: config.daemon_timeout || DEFAULT_TIMEOUT,
              payload: payload, tests: sel ? sel[1] : abs_tests
            )
            seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
            # A survivor whose line ran at load, as in-process (Runner.run).
            details = client.last_cause if verdict == "error"
            loaded = JobPlan.load_verdict(result_for(verdict, details), subject.file, mutation, subject, source,
                                           coverage_map)
            # A :maybe survivor the probe saw run counts; one it did not stays
            # no_coverage, as in-process (#254, #345).
            reached = ReachProbe.reached?(sentinel)
            selected = JobPlan.selection_verdict(sel && sel[0], loaded, reached: reached)
            # A survivor in a block whose call ran at load, whose mutated
            # expression did not return in a test, as in-process (#493). No
            # conclusive probe in the sent text means no change.
            stored = JobPlan.stored_block_verdict(selected, candidate: candidate, reached: reached,
                                                            probed: candidate && ReachProbe.conclusive?(payload["code"], reach_key))
            JobPlan.placement_verdict(sel && sel[0], stored, subject, placement)
          ensure
            ReachProbe.close_sentinel(sentinel)
            FileUtils.rm_f(placement) if placement
          end
        end
      r.with(subject: subject, mutation: mutation, id: id, seconds: seconds)
    end

    # The boot config the daemon needs to boot the app once: where to boot, the
    # --require files to load after it, the test load roots (so
    # `require "test_helper"` resolves in every fork) and the `load_path`
    # directories, framework, whether this
    # is Rails, and --verbose for the coverage build's capture warnings.
    #
    # @param config [Mutineer::Config] the run config.
    # @param abs_tests [Array<String>] absolute --test paths.
    # @param coverage [Boolean] whether this daemon builds the coverage map.
    # @param db_role [String, nil] "prepare" (copy databases on command),
    #   "worker" (lock only), "solo" (the one worker of a run whose first
    #   daemon did not boot: lock and copy one slot at boot), or nil to pick
    #   from `coverage`.
    # @param parallel [Boolean] whether this daemon is one of several workers.
    #   Only then does it check `shared_databases` after each mutant.
    # @param mutant_sources [Array<String>, nil] the sources that hold a mutant
    #   of this run, under --since only (#594); nil when not known.
    # @return [Hash] the boot config shipped to the daemon.
    def self.boot_config(config, abs_tests, coverage: false, db_role: nil, parallel: false, mutant_sources: nil)
      extra_dirs = JobPlan.extra_load_dirs(config)
      {
        project_root: config.project_root,
        boot: File.expand_path(config.boot || "config/environment", config.project_root),
        # Required after the boot, as in-process (Runner.execute); also part of
        # the coverage digest.
        require_paths: config.require_paths.map { |f| File.expand_path(f, config.project_root) },
        # DaemonServer#boot! unshifts one entry at a time, so the last is
        # searched first: the test-helper roots, then the load_path
        # directories in the written order (#491), as in-process.
        load_paths: extra_dirs.reverse + JobPlan.test_load_roots(abs_tests, project_root: config.project_root),
        # The same directories in the written order, for the coverage cache key.
        extra_load_paths: extra_dirs,
        cache_dir: File.expand_path(config.cache_dir, config.project_root),
        # The report and the baseline: the coverage cache does not count them as changed files (#595).
        # A name that is not UTF-8 is left out: JSON cannot hold it, and the cache never matches it.
        own_paths: JobPlan.own_paths(config).map { |path| FsPath.read(path) }.select { |path| WorkTree.json_name(path).equal?(path) },
        source_dirs: JobPlan.source_dirs(config), # so the daemon can sweep orphan mutant temps
        framework: config.framework,
        rails: config.rails,
        # Databases the workers share. A parallel worker fails a mutant whose
        # tests used one. One worker shares nothing, so it gets no names.
        shared_databases: parallel ? config.shared_databases : [],
        # Coverage narrowing. Only the map-building daemon starts Coverage
        # (before boot); worker daemons boot with it OFF (no wasted
        # instrumentation/memory across every mutant fork). `sources`/`tests` are the
        # map-build inputs.
        coverage: coverage,
        # "prepare" copies worker databases when asked. "worker" only locks.
        # "solo" locks and copies one slot at boot (#416). A direct client
        # that omits this provisions at boot instead.
        db_role: db_role || (coverage ? "prepare" : "worker"),
        # The map-building daemon's capture limit (--capture-timeout); nil = default.
        capture_timeout: config.capture_timeout,
        # --verbose: the map-building daemon's capture warning shows the real
        # error, as in-process (#517). Not part of the coverage digest.
        verbose: config.verbose,
        sources: config.sources.map { |s| File.expand_path(s, config.project_root) },
        # The sources that hold a mutant: the clean check runs only their tests
        # (#594). nil when not known. A name that is not UTF-8 sends nil, the
        # wide check: dropping that name would leave its tests unchecked.
        mutant_sources: mutant_sources && mutant_daemon_sources(mutant_sources, config.project_root),
        tests: abs_tests
      }
    end

    # The sources that hold a mutant, as absolute paths for the daemon boot
    # config (#594), or nil when one name is not UTF-8: JSON cannot hold it, and
    # nil keeps the wide clean check.
    #
    # @api private
    # @param paths [Array<String>] the files of the run's mutants.
    # @param root [String] the project root.
    # @return [Array<String>, nil]
    def self.mutant_daemon_sources(paths, root)
      abs = paths.map { |path| File.expand_path(FsPath.read(path), root) }
      abs.all? { |path| WorkTree.json_name(path).equal?(path) } ? abs : nil
    end

    # Map a daemon verdict string to a Result. The daemon reports the four
    # run-time states it can decide; pre-fork states (skipped/no_coverage/…) are
    # resolved tool-side before a request is ever sent.
    #
    # @param verdict [String] the daemon's verdict word.
    # @param details [String, nil] the cause the daemon sent with an `"error"`.
    # @api private
    # @return [Mutineer::Result] the matching result.
    def self.result_for(verdict, details = nil)
      case verdict
      when "survived" then Result.survived
      when "killed"   then Result.killed
      when "timeout"  then Result.timeout
      else Result.error(details || "daemon verdict: #{verdict}")
      end
    end

    # The module's contract is {execute} (the backend entry point) plus the two the
    # tests drive directly: {boot_config} from the Rails-free suite and
    # {build_coverage_map} from the daemon suite. Everything else is daemon-pipeline
    # internals with no caller outside this file.
    private_class_method :sweep_daemon_temps, :run_serial, :run_parallel, :job_result, :result_for,
                         :prepare_run, :coverage_map_from_client, :worker_count_for, :warn_unrouted_workers,
                         :mutant_daemon_sources
  end
end
