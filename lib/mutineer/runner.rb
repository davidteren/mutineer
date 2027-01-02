# frozen_string_literal: true

require "fileutils"
require "pathname"
require "rbconfig"
require_relative "parser"
require_relative "project"
require_relative "result"
require_relative "isolation"
require_relative "minitest_integration"
require_relative "test_runners"
require_relative "coverage_map"
require_relative "mutator_registry"
require_relative "worker_pool"
require_relative "progress"
require_relative "project_path"
require_relative "file_swap"
require_relative "external_backend"
require_relative "daemon_backend"
require_relative "reach_probe"
require_relative "job_plan"
require_relative "rails_run_env"
require_relative "worker_env"
require_relative "redaction"
require_relative "database_urls"
require_relative "output_filter"

module Mutineer
  # Marks the Errno::ENOENT of a boot, source or `require:` file that does not
  # exist when the run needs it. The CLI maps it to a usage error (exit 2), while
  # another system error in the run exits 3 (#631). A module, not a subclass: Ruby
  # compares error numbers, so a rescue of a subclass catches every ENOENT.
  module MissingProjectFile; end

  # Raised when the tool process cannot load a project file: the boot file, a
  # standalone source, or a `--require` path. The message is redacted and the
  # original exception is not kept as `cause`, so neither can show the
  # DATABASE_URL password. The CLI maps it to an untrustworthy run (exit 3).
  class ProjectLoadError < StandardError
    # @return [Array<String>] the redacted `Class: message` of each exception
    #   in the original `cause` chain, outermost first.
    attr_reader :causes

    # @return [String, nil] an extra line when a source raises NameError
    #   (including NoMethodError) and the run has no boot file. Nil for
    #   every other load failure, including a NameError in the boot file
    #   or a `require:` file.
    attr_reader :hint

    # @param message [String] the redacted message.
    # @param causes [Array<String>] see {#causes}.
    # @param hint [String, nil] see {#hint}.
    # @return [ProjectLoadError]
    def initialize(message, causes: [], hint: nil)
      super(message)
      @causes = causes
      @hint = hint
    end
  end

  # Orchestrates one mutation end-to-end: apply it textually, validate the
  # result, select its covering test files from the coverage map, then run only
  # those against the mutated source in an isolated child process (strategy
  # whole-file reload via `load`).
  #
  # The source file path is passed explicitly because Mutation carries only byte
  # offsets, not its file. Coverage-map selection replaces a hardcoded test file:
  # a mutation whose line no test exercises is :no_coverage (no fork); otherwise
  # exactly the covering test files run in the child.
  class Runner
    # Seconds a pool worker gets on top of the per-mutant timeout, for the parse
    # and the selection around the test run. Wide, so that a slow worker on a
    # busy machine is never stopped: it only ends a worker that hangs (#774).
    WORKER_MARGIN = 60

    # Full orchestration: resolve operators, discover subjects, build the
    # coverage map, run every mutation, and aggregate. Returns
    # [AggregateResult, source_map, extras], where extras is the hash
    # {JobPlan.collect_jobs} returns (`:id_map`,
    # `:dropped_id_map`, `:copies`, `:declined`, `:subjects`, `:unmutated_subjects`), plus
    # `:unscoped_mutants` under `--since`, and `:callback_growth`: each class and file
    # whose callback count grew after a reload (#479), empty under redefine, and
    # nil when a reload or `--daemon` run could not create its log, so it checked
    # nothing (#505). A `--test-command` run leaves that key out: it does not
    # reload, so read it with `fetch(:callback_growth, [])`.
    # A `capture_only` run (#739) runs no mutant and returns other extras:
    # `:capture_only` (true) and `:failed_test_files` (the test files whose
    # capture failed). An in-process one leaves `:callback_growth` out too.
    # The CLI then reports + applies the exit code; the integration test asserts
    # directly on the AggregateResult.
    #
    # The parent process `require`s each source file so its classes exist; forked
    # children inherit them, so a covering test file's own require_relative of the
    # source is a no-op and does not clobber the mutated `load` (spec §7).
    #
    # @param config [Mutineer::Config] run configuration.
    # @return [Array(Mutineer::AggregateResult, Hash<String, String>, Hash)] aggregate,
    #   source map, and run extras.
    # @raise [Mutineer::WorkerDatabaseRefused] when a daemon run could not set up
    #   worker databases because RailsWorkerDb refused, under a written --daemon.
    # @raise [Mutineer::RunLockHeld] when another run holds the database lock.
    # @raise [Mutineer::ConfigError] when `operators` names a class-body macro
    #   operator and the backend cannot place a class-body edit (#397).
    # @raise [ArgumentError] when a `test_command` run has a `load_path` entry
    #   the command cannot use (#645).
    def self.execute(config)
      # Rails reads PARALLEL_WORKERS when a test helper calls parallelize.
      # Set it before any boot or child spawn, then put the caller's value back.
      # The ensure below reads these. Set them before anything that can raise.
      filter_owned = false
      urls_owned = false
      own_coverage = false
      previous_parallel_workers = ENV["PARALLEL_WORKERS"]
      previous_worker = ENV[WorkerEnv::NAME]
      # Before boot, coverage or a daemon. The ensure below puts PARALLEL_WORKERS back (#397).
      config.check_macro_operators!
      config.check_full_reload!
      RailsRunEnv.pin_process!
      WorkerEnv.set(0) # every child inherits it; a parallel worker sets its own number (#616)
      # The CLI installs the filter first and owns it for the report that
      # follows this method. A library caller owns it for the run itself.
      # Direct writes from a fork or a subprocess then go through the pipe (#341).
      case OutputFilter.install
      when :started
        filter_owned = true
      when :failed
        raise "cannot redirect stdout and stderr for redaction"
      end
      if Redaction.extra_urls.empty?
        Redaction.extra_urls = DatabaseUrls.from_files(config.project_root)
        urls_owned = true
      end
      operator_classes = MutatorRegistry.resolve(config.operators || MutatorRegistry::DEFAULT_NAMES)

      # External backend: run the suite as a subprocess in the app's own runtime.
      # It does no in-process boot/require or coverage build, so branch before any
      # of that. The in-process path below is untouched.
      # The CLI exits 2 first; a library caller gets the same refusal (#739).
      if config.capture_only && (config.test_command || JobPlan.coverage_from_reused?(config))
        raise ConfigError, "capture_only cannot be combined with test_command or a reused coverage_from"
      end
      return execute_external(config, operator_classes) if config.test_command

      # Daemon backend: boot the app ONCE in a persistent subprocess under the
      # app's bundle and fork per mutant. Tool-side we only discover jobs + build
      # payloads (Prism), so branch before any in-process boot.
      # #479: each reload child logs a class whose callback count grew, and
      # the run returns them once each in extras[:callback_growth].
      checks_growth = !config.full_reload? && (config.daemon || config.strategy == "reload")
      growth_log = JobPlan.create_callback_growth_log if checks_growth
      ReloadGuards.callback_growth_log = growth_log

      if config.daemon
        # The daemon loads these files itself and would report a missing one as
        # a boot failure. Check here so a library caller gets Errno::ENOENT, as in
        # process. The command exits 2.
        check_boot_files!(config)
        result = DaemonBackend.execute(config, operator_classes)
        result[2][:callback_growth] = callback_growth(growth_log, checks_growth, config.project_root)
        return result
      end

      # Both strategies (whole-file reload and redefine, #279) write
      # .mutineer_mutant*.rb into each source dir. Redefine falls back to the
      # system temp dir for a read-only source dir, which this sweep does not
      # reach; the OS cleans it, as in 1.x. The snippet rewrites `__dir__`,
      # `__FILE__`, and `require_relative` to the original file, so that
      # fallback does not false-kill (#339). A SIGKILL'd child skips the
      # tempfile's ensure-unlink, orphaning it. `ensure` is unreliable vs
      # SIGKILL, so the PARENT sweeps each source dir before and after the run.
      # Orphans are impossible after a normal run. The first sweep runs before
      # the boot: a file an older version left without the dot would stop
      # Zeitwerk (#253).
      dirs = JobPlan.source_dirs(config)
      JobPlan.sweep_orphans(dirs)
      # A `--since` run with no changed mutant has nothing to execute. Collect
      # and scope once before loading the app or capturing coverage so an empty
      # scope can return without paying for a full clean-suite run. Nonempty
      # scopes reuse this work after coverage capture instead of repeating source
      # discovery, parsing, and git diff. With `since_paired_tests`, a nonempty
      # scope then keeps only the tests paired with the sources that have a job
      # (#496). Every source still loads.
      since_scope = nil
      # A capture-only run captures every source, so it ignores --since (#739).
      if config.since && !config.capture_only
        # The empty-scope return skips the later require calls. Check here so a
        # library caller gets Errno::ENOENT for a missing boot or require file on
        # that path too. The command exits 2.
        check_boot_files!(config)

        since_jobs, since_ignored, since_source_map, since_extras =
          JobPlan.collect_jobs(config, operator_classes)
        since_jobs, since_ignored, since_extras[:unscoped_mutants] =
          JobPlan.scope_since(since_jobs, since_ignored, since_source_map, config, extras: since_extras)
        if since_jobs.empty?
          # As the daemon path reports an empty run (#505).
          since_extras[:callback_growth] = callback_growth(growth_log, checks_growth, config.project_root)
          return [AggregateResult.new(since_ignored), since_source_map, since_extras]
        end
        narrowed = JobPlan.narrow_tests_for_since(config, since_jobs)
        since_extras[:tests_narrowed] = !narrowed.equal?(config)
        config = narrowed
        since_scope = [since_jobs, since_ignored, since_source_map, since_extras]
      end

      # Before boot and `--require`, so a `config.seed=` in those files is
      # recorded and every forked child keeps it (#282).
      # The Minitest autorun guard is here for the same reason (#599).
      prepare_rspec_seed!(config)
      autorun_original = prepare_minitest_autorun!(config)

      # #495: phase seconds for the report; nil for a phase the run skips.
      timing = { boot_seconds: nil, coverage_seconds: nil, clean_check_seconds: nil, mutants_seconds: nil }
      # Before the boot and before any source loads: a file that changes from
      # here on is a changed file for the next run's coverage cache (#595).
      # Taken before boot_started, so its git time is not boot time.
      work_tree = WorkTree.record(config.project_root)
      boot_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # The load_path directories go on $LOAD_PATH before the boot file, the
      # sources and the require: files load (#491). One splat keeps the
      # written order. Then the test-helper roots go in front of them (with
      # no boot file, lib first), in the order the capture subprocess and the
      # daemon use, before anything loads. No include? filter: bundler or
      # RUBYOPT may have put lib or a root behind the load_path directories.
      # Without load_path, nothing changes here, and the roots are added
      # later with the filter, as in earlier versions.
      refront = !config.extra_load_paths.empty?
      if refront
        $LOAD_PATH.unshift(*JobPlan.extra_load_dirs(config))
        abs_tests = config.tests.map { |t| File.expand_path(t, config.project_root) }
        if config.boot
          # One at a time, as DaemonServer#boot! does.
          JobPlan.test_load_roots(abs_tests, project_root: config.project_root).each { |d| $LOAD_PATH.unshift(d) }
        else
          libs = config.load_paths.map { |p| File.expand_path(p, config.project_root) }
          $LOAD_PATH.unshift(*(libs + JobPlan.test_load_roots(abs_tests, project_root: config.project_root)).uniq)
        end
      end
      # Boot mode: require the boot file ONCE so the app env (e.g. Rails) is booted
      # in the parent and inherited by every fork. Do NOT manually require the
      # sources. Under Zeitwerk a manual require of an autoloadable file raises;
      # the booted env autoloads them, and subject discovery is a static Prism
      # parse that needs nothing loaded. Standalone mode requires the sources as
      # before so their classes exist for the children to inherit.
      if config.boot
        # Under --rails an unset RAILS_ENV boots development, where the test
        # suite is not loaded. Coverage comes back empty and EVERY mutant is
        # falsely reported no_coverage (score N/A, exit 0). Default it to test.
        ensure_rails_env(config)

        # Coverage instruments only files loaded AFTER it starts. Start it BEFORE
        # the boot require so the entire app loaded during boot is instrumented;
        # forked children then measure each test's coverage delta against it.
        # An earlier run in this process leaves Coverage suspended (see below).
        # Coverage a host started is the host's: it is left running.
        require "coverage"
        own_coverage = !Coverage.running?
        case Coverage.state
        when :idle then Coverage.start(lines: true, methods: true)
        when :suspended then Coverage.resume
        end
        require_project_file(config.project_root, config.boot)
      else
        # No boot file, so each source loads here, and require: files load
        # after this loop (#217). A NameError means the source named
        # something that is not loaded yet; the hint points at boot:, which
        # loads first (#376).
        config.sources.each do |f|
          require_project_file(config.project_root, f, on_name_error: SOURCE_NEEDS_BOOT_HINT)
        end
      end
      config.require_paths.each { |f| require_project_file(config.project_root, f) }
      preload_owners(config) if config.boot && config.strategy == "redefine"
      timing[:boot_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - boot_started

      coverage_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # Under --since the mutants are known first, so the clean check runs only
      # the tests of the sources that hold one (#594); nil keeps the wide check.
      # --only keeps it too: it narrows the mutants, not the run's code (#722).
      mutant_sources = since_scope[0].map { |subject,| subject.file }.uniq if since_scope && !config.only
      if config.boot
        # Rails/Minitest test files do `require "test_helper"`, which needs the
        # test root on $LOAD_PATH (`bin/rails test` adds it). Prepend each test
        # file's helper root here in the parent so loading them in the fork
        # children (both coverage capture and per-mutant) resolves.
        boot_tests = config.tests.map { |t| File.expand_path(t, config.project_root) }
        JobPlan.test_load_roots(boot_tests, project_root: config.project_root).each { |d| $LOAD_PATH.unshift(d) unless refront || $LOAD_PATH.include?(d) }

        # Boot mode now uses coverage selection too: capture each test's coverage
        # by forking the booted parent, then select covering tests per mutant.
        coverage_map = CoverageMap.new(
          source_paths: config.sources, test_paths: config.tests,
          cache_dir: File.expand_path(config.cache_dir, config.project_root), project_root: config.project_root,
          load_paths: config.load_paths + config.extra_load_paths, framework: config.framework,
          extra_load_paths: config.extra_load_paths, # cache key only (#536, #539, #544)
          boot_path: File.expand_path(config.boot, config.project_root),
          require_paths: config.require_paths, # loaded above; here only for the cache digest
          verbose: config.verbose,
          coverage_from: config.coverage_from && File.expand_path(config.coverage_from, config.project_root),
          own_paths: JobPlan.own_paths(config), work_tree: work_tree, mutant_sources: mutant_sources,
          preloaded_owners: config.strategy == "redefine", # see preload_owners above (#596)
          capture_timeout: config.capture_timeout || CoverageMap::DEFAULT_CAPTURE_TIMEOUT
        ).build_via_fork(after_fork: (config.rails ? -> { reconnect_active_record } : nil))
        # Nothing reads Coverage once the map is built (cache hit or not), so
        # stop paying for it in every mutant fork (#228).
        Coverage.suspend if own_coverage && Coverage.running?
      else
        # As in boot mode, and with lib first as `rake test` does.
        test_roots = JobPlan.test_load_roots(config.tests.map { |t| File.expand_path(t, config.project_root) },
                                             project_root: config.project_root)
        libs = config.load_paths.map { |p| File.expand_path(p, config.project_root) }
        $LOAD_PATH.unshift(*(libs + test_roots).uniq.reject { |d| $LOAD_PATH.include?(d) }) unless refront
        # Relative, so the cache digest does not depend on the checkout path.
        rel_roots = test_roots.map { |d| Pathname(d).relative_path_from(File.expand_path(config.project_root)).to_s }
        coverage_map = CoverageMap.new(
          source_paths: config.sources, test_paths: config.tests,
          cache_dir: File.expand_path(config.cache_dir, config.project_root), project_root: config.project_root,
          load_paths: config.load_paths + rel_roots + config.extra_load_paths, framework: config.framework,
          extra_load_paths: config.extra_load_paths, # cache key only (#536, #539, #544)
          require_paths: config.require_paths, verbose: config.verbose,
          own_paths: JobPlan.own_paths(config), work_tree: work_tree, mutant_sources: mutant_sources,
          tests_by_source: config.tests_by_source,
          capture_timeout: config.capture_timeout || CoverageMap::DEFAULT_CAPTURE_TIMEOUT
        ).build_or_load
      end
      timing[:clean_check_seconds] = coverage_map.clean_check_seconds
      # The clean checks run inside the map build; report them apart.
      timing[:coverage_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - coverage_started - timing[:clean_check_seconds].to_f
      JobPlan.abort_if_unclean!(coverage_map, framework: config.framework)
      # --capture-only (#739): the map is saved; run no mutant.
      if config.capture_only
        return [AggregateResult.new([]), {}, { capture_only: true, failed_test_files: coverage_map.failed_test_files }]
      end

      # Collect every (subject, mutation) up front so the pool can fan them out.
      if since_scope
        jobs, ignored_results, source_map, extras = since_scope
      else
        jobs, ignored_results, source_map, extras = JobPlan.collect_jobs(config, operator_classes)
        jobs, ignored_results, extras[:unscoped_mutants] =
          JobPlan.scope_since(jobs, ignored_results, source_map, config, extras: extras)
      end

      strategy = config.strategy
      # Fail-fast must be serial: a parallel stop_when fires on the first survivor
      # by wall-clock, not input order, so the survivor set would diverge from
      # --jobs 1 (daemon already forces serial for the same reason).
      jobs_n = config.fail_fast ? 1 : config.jobs
      results =
        begin
          framework = config.framework
          stop_when = config.fail_fast ? ->(r) { r.survived? } : nil
          progress  = Progress.new(jobs.size)
          mutants_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          timeout = config.timeout || Isolation::DEFAULT_TIMEOUT
          bare = WorkerPool.new(jobs_n).run(jobs, stop_when: stop_when, on_result: ->(_r) { progress.tick },
                                                  deadline: timeout + WORKER_MARGIN,
                                                  label: ->(subject, *) { subject.qualified_name }) do |subject, mutation|
            run(mutation, source_file: subject.file, coverage_map: coverage_map,
                subject: subject, strategy: strategy, rails: config.rails, framework: framework,
                timeout: timeout, matrix: config.matrix)
          end
          timing[:mutants_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - mutants_started unless jobs.empty?
          # The bare Results carry only status (Subjects hold live AST nodes that
          # do not marshal); reattach subject+mutation+id in the parent, in order.
          # filter_map drops nils for jobs --fail-fast left unscheduled.
          share_tests(bare.each_with_index.filter_map do |r, i|
            r = unreported_row(r) if r && config.matrix
            r&.with(subject: jobs[i][0], mutation: jobs[i][1], id: jobs[i][2])
          end)
        ensure
          JobPlan.sweep_orphans(dirs)
        end

      extras[:callback_growth] = callback_growth(growth_log, checks_growth, config.project_root)
      extras[:narrowed_clean_failed] = coverage_map.narrowed_clean_failed # #728
      extras[:timing] = timing
      [AggregateResult.new(results + ignored_results), source_map, extras]
    ensure
      # A boot, a require: file or a map build that raised leaves it running.
      Coverage.suspend if own_coverage && Coverage.running?
      ReloadGuards.callback_growth_log = nil
      File.delete(growth_log) if growth_log && File.exist?(growth_log)
      # A caller that set PARALLEL_WORKERS keeps that value after the run.
      RailsRunEnv.restore_process!(previous_parallel_workers)
      ENV[WorkerEnv::NAME] = previous_worker
      OutputFilter.uninstall if filter_owned
      # The CLI set its own list before this method and restores it. Clear
      # only the list this call loaded.
      Redaction.extra_urls = [] if urls_owned
      restore_minitest_autorun!(autorun_original)
    end

    # A `--matrix` error or timeout without a {Kills} row gets an empty,
    # incomplete row. The worker could not create a reach probe, crashed,
    # was stopped or lost its result. The report cannot say which tests
    # would have caught the mutant.
    #
    # @param result [Mutineer::Result] a worker's result.
    # @return [Mutineer::Result]
    def self.unreported_row(result)
      return result unless (result.error? || result.timeout?) && result.kills.nil?

      result.with(kills: Kills.new(killed_by: [], ran: [], complete: false))
    end

    # External backend orchestration. Runs each mutant's whole-file mutation on
    # disk (crash-safe swap) and executes the user's --test-command as a subprocess
    # in the app's own runtime. Serial by construction (one shared DB, no
    # per-worker isolation yet). No coverage narrowing: every mutant runs the full
    # --test set; the score is therefore an upper bound and not comparable to an
    # in-process run (the CLI discloses this).
    #
    # @param config [Mutineer::Config] run configuration (test_command set).
    # @param operator_classes [Array<Class>] resolved operators.
    # @return [Array(Mutineer::AggregateResult, Hash<String,String>, Hash)] aggregate,
    #   source map, and the {JobPlan.collect_jobs} extras.
    def self.execute_external(config, operator_classes)
      abs_tests = config.tests.map { |t| File.expand_path(t, config.project_root) }
      sources   = config.sources.map { |s| FileSwap.canonical_path(File.expand_path(s, config.project_root)) }
      dirs      = sources.map { |s| File.dirname(s) }.uniq

      # Own every source before healing leftovers or reading bytes for mutation.
      # A backup file alone is not ownership; flock is. Canonical paths so
      # symlink aliases of one inode share one lock, independent of cache_dir.
      FileSwap.owning(sources) do
        # Heal any file a prior hard-killed run left mutated BEFORE reading source.
        # collect_jobs computes mutation offsets/ids from the on-disk bytes, so a
        # still-mutated file would yield garbage offsets against the later-healed
        # source. Heal first, then discover jobs from the clean tree.
        FileSwap.restore_orphans(dirs)

        jobs, ignored_results, source_map, extras = JobPlan.collect_jobs(config, operator_classes)
        jobs, ignored_results, extras[:unscoped_mutants] =
          JobPlan.scope_since(jobs, ignored_results, source_map, config, extras: extras)

        # Nothing to mutate: return before the smoke check, which runs the whole
        # --test set to calibrate a timeout no mutant would use (#76).
        next [AggregateResult.new(ignored_results), source_map, extras] if jobs.empty?

        notice = JobPlan.macro_notice(jobs.select { |_subject, mutation, _id| MutatorRegistry.macro?(mutation.operator.to_s) },
                                    abs_tests, project_root: config.project_root)
        warn notice if notice

        # Calibrate the per-mutant timeout from the clean run (a real suite far
        # outlasts the 10s in-process fork budget), and abort if it is not green.
        # 3x the clean run, floor 30s, ceiling 300s: a heuristic. The floor covers
        # a fast suite; the ceiling bounds a hung mutant (infinite loop) so a
        # handful cannot stall a serial run for ~45min on a slow suite.
        # #535: the usable `load_path` directories reach the command in RUBYLIB.
        # A library call does not pass CLI.validate_paths!, so it fails here, not with fewer paths (#645).
        extra_load_dirs, skipped = ExternalBackend.split_load_dirs(config)
        raise ArgumentError, "--test-command cannot use these load_path entries: #{skipped.join(', ')}" unless skipped.empty?
        smoke_elapsed, check_summary, random_order, clean_summaries = ExternalBackend.smoke_check!(
          config.test_command, abs_tests,
          extra_load_dirs: extra_load_dirs,
          load_note: DaemonClient.load_env_note(who: "--test-command", to: "the command")
        )
        # #495: each command boots the app itself, and nothing captures coverage.
        timing = { boot_seconds: nil, coverage_seconds: nil, clean_check_seconds: smoke_elapsed, mutants_seconds: nil }
        timeout = [[smoke_elapsed * 3, 30].max, 300].min.ceil
        # #292: the summary check needs a summary line to look for. Without one
        # on the clean run, keep the exit-code rule and say what that costs.
        unless check_summary
          warn "[mutineer] the clean run of --test-command printed no Minitest or RSpec summary line " \
               "(such as \"3 runs, 3 assertions, 0 failures, 0 errors\" or \"3 examples, 0 failures\"), " \
               "so the crash check is off: an exit 1 counts as a kill even when the suite crashed " \
               "before its tests ran. Use the default Minitest or RSpec progress output to turn it on."
        end
        # #338: each mutant run picks its own order, so an order-dependent
        # suite can fail a mutant run for a reason the mutant did not cause.
        if random_order
          runner, seed = random_order
          fix = if runner == :minitest
                  "set SEED=#{seed} before the mutineer command (SEED=#{seed} mutineer run ...), " \
                    "not inside --test-command"
                else
                  # SPEC_OPTS is read after the command line, so it would undo the fix.
                  "add --order defined to the rspec command in --test-command and keep " \
                    "--order rand out of SPEC_OPTS"
                end
          warn "[mutineer] the clean run of --test-command printed a #{runner == :minitest ? 'Minitest' : 'RSpec'} " \
               "seed (#{seed}) and Mutineer found no fixed seed in effect, so each mutant run may use a new test " \
               "order and an order-dependent suite can give a false kill. To fix the order, #{fix}."
        end

        results = []
        progress = Progress.new(jobs.size)
        mutants_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          jobs.each do |subject, mutation, id|
            r = run_external(subject, mutation, config.test_command, abs_tests,
                             timeout: timeout, verbose: config.verbose, check_summary: check_summary,
                             clean_summaries: clean_summaries, extra_load_dirs: extra_load_dirs)
            results << r.with(subject: subject, mutation: mutation, id: id)
            progress.tick
            break if config.fail_fast && r.survived? # stop at the first survivor
          end
          # Before the cleanup below, so recovery time is not mutant time.
          timing[:mutants_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - mutants_started
        ensure
          FileSwap.restore_orphans(dirs)
        end
        extras[:timing] = timing

        [AggregateResult.new(results + ignored_results), source_map, extras]
      end
    end

    # Runs one mutant through the external backend: apply the whole-file mutation
    # on disk, run the command, restore. An invalid (non-reparsing) mutant would
    # fail to load (scored `error`, or a false `killed` without the summary
    # check), so skip it tool-side (Prism, already cheap) and never write the file, preserving the `skipped` verdict the
    # in-process path gives at the pre-fork check.
    #
    # @param check_summary [Boolean, :line] passed to {ExternalBackend.run}.
    # @param clean_summaries [Integer] passed to {ExternalBackend.run}.
    # @param extra_load_dirs [Array<String>] passed to {ExternalBackend.run}.
    # @return [Mutineer::Result] verdict for this mutant.
    def self.run_external(subject, mutation, command, abs_tests, timeout:, verbose:, check_summary:, clean_summaries: 0,
                          extra_load_dirs: [])
      source  = Parser.read(subject.file)
      mutated = mutation.apply(source)
      return Result.skipped if Parser.invalid?(mutated)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = FileSwap.with(subject.file, mutated) do
        ExternalBackend.run(command, abs_tests, timeout: timeout, verbose: verbose, check_summary: check_summary,
                            clean_summaries: clean_summaries, extra_load_dirs: extra_load_dirs)
      end
      result.with(seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
    end

    # Loads the class or module of every subject in the booted parent, before
    # the boot coverage is read. Under redefine a child resolves the owner by
    # name ({Isolation.nesting_keywords}), so a lazily loaded class (Zeitwerk,
    # `autoload`) would run its class body there, with the original method,
    # and that run would count as no load at all. Loading it here makes its
    # class-body calls load lines, the same as an eager load. A constant that
    # fails to load stays lazy.
    #
    # It then loads a source file that the boot file left unloaded
    # ({Isolation.ensure_source_loaded}), so the file-level calls of that file
    # are load lines too, and a test's own `require` of it does nothing (#742).
    # A file that raises while it loads stays unloaded here, and the mutant's
    # child raises the same error, also when the file defined the method
    # before it raised. The sources that raised in an earlier run in the same
    # process are loaded again first ({retry_failed_loads}). The name stays from #596: it now loads whole source
    # files too, not only the owners.
    #
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.preload_owners(config)
      retry_failed_loads(config)
      Project.discover(config.sources).each do |subject|
        next if subject.owner_unknown

        preload_owner(subject)
        begin
          Isolation.ensure_source_loaded(subject)
        rescue StandardError, ScriptError
          nil
        end
      end
    end

    # Loads again each source of this run whose load raised in an earlier run
    # in this process, so an old error is not replayed for a file that loads
    # now, and a file that still raises keeps its error. That file's methods
    # can be defined from the first try, so the error cannot just be dropped.
    # A recorded file that is not a source of this run keeps its error.
    #
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.retry_failed_loads(config)
      sources = config.sources.map { |f| ConcernBlocks.real_path(f) }
      Isolation::FAILED_SOURCE_LOADS.keys.each do |path|
        next unless sources.include?(path)

        Isolation::FAILED_SOURCE_LOADS.delete(path)
        Isolation.require_source(path)
      rescue StandardError, ScriptError
        nil
      end
    end
    private_class_method :retry_failed_loads

    # Loads the class or module of one subject, as the child resolves it. An
    # owner that fails to load stays lazy.
    #
    # @param subject [Mutineer::Subject] a method in the sources.
    # @return [void]
    def self.preload_owner(subject)
      Isolation.nesting_keywords(subject.lexical_namespace)
      # The owner itself: a Class.new block owner has no lexical namespace.
      Object.const_get(subject.namespace.join("::")) unless subject.namespace.empty?
    rescue StandardError, ScriptError
      nil
    end
    private_class_method :preload_owner

    # When --rails is on and RAILS_ENV is unset, default it to "test" (and say so)
    # before the app boots. Otherwise it boots development and nothing is measured.
    # An explicitly-set RAILS_ENV is always respected.
    def self.ensure_rails_env(config)
      return unless config.rails
      return unless ENV["RAILS_ENV"].nil? || ENV["RAILS_ENV"].empty?

      ENV["RAILS_ENV"] = "test"
      warn "[mutineer] RAILS_ENV was unset; defaulting to 'test' for --rails."
    end

    # Runs a single mutation through isolation.
    #
    # @param mutation [Mutineer::Mutation] mutation to run.
    # @param source_file [String] source file path.
    # @param coverage_map [Mutineer::CoverageMap, nil] coverage map.
    # @param subject [Mutineer::Subject, nil] subject for surgical strategy;
    #   redefine also loads each of its enclosing subjects.
    # @param strategy [String] mutation strategy.
    # @param timeout [Integer] child timeout in seconds.
    # @param rails [Boolean] whether Rails reconnect handling is enabled.
    # @param framework [String] test framework name.
    # @param matrix [Boolean] a `--matrix` run: run every covering test and
    #   attach the {Kills} row, with project-relative test files.
    # @return [Mutineer::Result] mutant result.
    def self.run(mutation, source_file:, coverage_map: nil, subject: nil, strategy: "reload",
                 timeout: Isolation::DEFAULT_TIMEOUT, rails: false, framework: "minitest", matrix: false)
      source  = Parser.read(source_file)
      mutated = mutation.apply(source)

      # Validity rule: a mutant that does not re-parse is skipped before forking.
      return Result.skipped if Parser.invalid?(mutated)

      # Coverage selection (both standalone and boot mode): a mutation on a line
      # no test exercises is :no_coverage (no fork); otherwise exactly the
      # covering test files run in the child. Shared with the daemon path so both
      # narrow identically (score parity).
      kind, payload = JobPlan.coverage_selection(source_file, mutation, subject, source, coverage_map)
      return payload if kind == :verdict
      # A :maybe mutant that cannot be placed stays no_coverage, as before #254.
      return kind == :maybe ? Result.no_coverage : Result.unplaceable if subject&.unplaceable?(strategy)

      abs_tests = payload
      # A :maybe mutant records whether the mutated expression ran (#345). So
      # does a mutant in a block whose call ran at load (#493).
      candidate = JobPlan.stored_block_candidate?(kind, source_file, mutation, subject, source, coverage_map)
      begin
        cache_dir = coverage_map&.cache_dir
        if kind == :maybe || candidate
          # Pass a direct map's directory as supplied, including any symlink before `..`.
          reach_path = ReachProbe.sentinel(cache_dir || File.join(coverage_map.project_root, ".mutineer"))
          cache_dir = File.dirname(reach_path)
          reach_key = ReachProbe.reach_key
        end
        # The reload text is built once, before the fork, so the parent checks
        # the text that the child loads. It is the same text the daemon loads: a
        # hook-block def placed (#297), a live superclass kept (#492, #512, #503). Under
        # redefine the child builds the def text itself
        # ({Isolation.apply_surgical}), from the same values.
        unless strategy == "redefine"
          placement = JobPlan.placement_record(subject, cache_dir)
          reload_code, hook_def = JobPlan.reload_code(mutated, mutation, subject, source,
                                                     reach_path: reach_path, reach_key: reach_key,
                                                     placement_path: placement)
        end
        # No conclusive probe in that text means no evidence, so the verdict
        # stays. A candidate is never a hook-block def.
        probed = candidate && ReachProbe.conclusive?(
          reload_code || Isolation.mutated_def(mutation, subject, source, reach_path: reach_path,
                                                                          reach_key: reach_key), reach_key
        )

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = Isolation.run(timeout: timeout, channel: matrix) do |channel|
          # Forking inherits the parent's live DB connection; sharing one socket
          # across processes corrupts it. Drop it so AR reconnects per child.
          reconnect_active_record if rails
          if strategy == "redefine"
            # Load each enclosing def too: its body holds the original nested def,
            # which a call to it would define again over the mutant (#290).
            Isolation.apply_surgical(mutation, subject, source, reach_path: reach_path, reach_key: reach_key)
            s = subject
            while (s = s.enclosing_subject)
              Isolation.apply_surgical(mutation, s, source, reach_path: reach_path, reach_key: reach_key)
            end
          else
            Isolation.apply_whole_file(reload_code, source_file, hook_def: hook_def)
          end
          # A reload can run the expression while the file loads. That is not
          # a test reaching it (#345).
          ReachProbe.forget_load(reach_path, reach_key) if reach_path
          if channel
            # --matrix: every covering test runs, and each outcome goes to the parent.
            TestRunners.for(framework).run(abs_tests, record_to: channel)
          else
            # One failing test already kills the mutant, so the child stops there.
            TestRunners.for(framework).run(abs_tests, stop_at_first_failure: true)
          end
        end
        seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        result = relative_kills(result, coverage_map.project_root)
        result = JobPlan.load_verdict(result, source_file, mutation, subject, source, coverage_map)
        reached = result.survived? && (kind == :maybe || probed) && ReachProbe.reached?(reach_path)
        result = JobPlan.selection_verdict(kind, result, reached: reached)
        result = JobPlan.stored_block_verdict(result, candidate: candidate, probed: probed, reached: reached)
        # Last: a mutant whose def the load skipped has no verdict (#712).
        result = JobPlan.placement_verdict(kind, result, subject, placement) unless strategy == "redefine"
        result.with(seconds: seconds)
      rescue ReachProbe::SentinelError => error
        Result.error(error.message).with(seconds: seconds, kills: result&.kills)
      ensure
        FileUtils.rm_f(reach_path) if reach_path
        FileUtils.rm_f(placement) if placement
      end
    end

    # Rewrites the test files of a result's {Kills} row relative to the project
    # root, the form the coverage map and the report use. A result without a
    # row comes back unchanged.
    #
    # @api private
    # @param result [Mutineer::Result] a mutant result.
    # @param root [String] project root.
    # @return [Mutineer::Result]
    def self.relative_kills(result, root)
      return result unless (kills = result.kills)

      paths = {}
      rel = lambda do |tests|
        tests.map { |file, name, id| [(paths[file] ||= ProjectPath.relative(file, root)), name, id] }.uniq.sort
      end
      result.with(kills: kills.with(killed_by: rel.call(kills.killed_by), ran: rel.call(kills.ran)))
    end

    # Makes every {Kills} row refer to one shared, frozen array per test. Each
    # row arrives with its own copy of every test it ran, and a large matrix
    # (thousands of mutants times hundreds of tests) would otherwise hold that
    # many copies. Results without a row come back unchanged.
    #
    # A test is its file and its id. The name is display data and can differ
    # between mutants (an RSpec example worded from its matcher reads
    # differently under each mutant), so every row gets the name the first
    # mutant reported, and one example stays one test.
    #
    # @api private
    # @param results [Array<Mutineer::Result>] mutant results.
    # @return [Array<Mutineer::Result>]
    def self.share_tests(results)
      shared = {}
      share = lambda do |tests|
        tests.map { |file, name, id| shared[[file, id]] ||= [file, name, id].map { |s| -s }.freeze }.uniq.sort.freeze
      end
      results.map do |r|
        next r unless (kills = r.kills)

        r.with(kills: kills.with(killed_by: share.call(kills.killed_by), ran: share.call(kills.ran)))
      end
    end

    # Reconnects ActiveRecord in a forked child when available.
    #
    # @api private
    # @return [void]
    def self.reconnect_active_record
      return unless defined?(ActiveRecord::Base)

      base = ActiveRecord::Base
      # Clearing connections here drops an open transactional-fixture
      # transaction, so the test loses its fixture rows and fails. Skip the clear
      # when a transaction is open; otherwise clear (per-fork write-safety).
      return if fixture_transaction_open?(base)

      base.connection_handler.clear_all_connections!
    rescue StandardError
      nil
    end
    private_class_method :reconnect_active_record

    # The callback growth rows of a run (#479), or nil when the run had to
    # check them and could not create its log (#505). A run that does not
    # reload checks nothing and grows nothing, so it gets an empty list.
    #
    # @api private
    # @param growth_log [String, nil] the log file, or nil when there is none.
    # @param checks_growth [Boolean] the run reloads (`reload` or `--daemon`).
    # @param project_root [String] the run's project root.
    # @return [Array<Array(String, String)>, nil] each class name and its file.
    def self.callback_growth(growth_log, checks_growth, project_root)
      return nil if checks_growth && growth_log.nil?

      JobPlan.callback_growth_rows(growth_log, project_root)
    end
    private_class_method :callback_growth

    # The absolute path of a project file `require` can load: as given, or
    # with `.rb` or the native-extension suffix.
    #
    # @api private
    # @param root [String] the project root.
    # @param path [String] the path as the user gave it.
    # @raise [Errno::ENOENT] marked {MissingProjectFile}, when the requested file does not exist.
    # @raise [ArgumentError] when Ruby cannot expand the path.
    # @return [String]
    def self.project_file!(root, path)
      file = File.expand_path(path, root)
      suffixes = ["", ".rb", ".#{RbConfig::CONFIG.fetch('DLEXT')}"]
      raise Errno::ENOENT.new(path).extend(MissingProjectFile) unless suffixes.any? { |suffix| File.file?("#{file}#{suffix}") }

      file
    end
    private_class_method :project_file!

    # Checks that the boot file and every `require:` file exist, for the run
    # paths that skip the later require.
    #
    # @api private
    # @param config [Config]
    # @raise [Errno::ENOENT] marked {MissingProjectFile}, when a file does not exist.
    # @raise [ArgumentError] when Ruby cannot expand a path.
    # @return [void]
    def self.check_boot_files!(config)
      [config.boot, *config.require_paths].compact.each { |f| project_file!(config.project_root, f) }
    end
    private_class_method :check_boot_files!

    # Installs the RSpec seed watcher in this process when the run uses
    # RSpec. Boot and `--require` files then load with the watcher on, and
    # forks inherit the record of a seed they set. A project without rspec
    # is left for the child to report, as before.
    #
    # @api private
    # @param config [Mutineer::Config]
    # @return [void]
    def self.prepare_rspec_seed!(config)
      return unless config.framework == "rspec"

      require "rspec/core"
      ::RSpec::Core::Runner.disable_autorun!
      TestRunners::RSpecSeed.install!
    rescue LoadError
      nil
    end
    private_class_method :prepare_rspec_seed!

    # Turns Minitest's autorun off in this process for a Minitest run, so a
    # boot file, a source or a `require:` file that requires
    # `minitest/autorun` adds no test run at exit, which would print a
    # Minitest summary after the report (#599). Each test run starts through
    # {MinitestIntegration.run}, never through autorun. It acts only when
    # Minitest is already active (as under `bundle exec`): a load here would
    # otherwise pick the newest installed Minitest, and a project file that
    # runs `bundler/setup` later would then fail on the locked version.
    # {restore_minitest_autorun!} puts the method back when the run ends.
    #
    # @api private
    # @param config [Mutineer::Config]
    # @return [Method, nil] the original `Minitest.autorun`, or nil when the guard did not act.
    def self.prepare_minitest_autorun!(config)
      return unless config.framework == "minitest" && Gem.loaded_specs.key?("minitest")

      require "minitest"
      original = Minitest.method(:autorun)
      # define_singleton_method, not `def Minitest.autorun`: YARD would document a `def` here as Mutineer::Runner::Minitest.autorun.
      Minitest.define_singleton_method(:autorun) { nil }
      original
    end
    private_class_method :prepare_minitest_autorun!

    # Puts back the `Minitest.autorun` that {prepare_minitest_autorun!}
    # replaced, so a later call to `Minitest.autorun` in the caller's
    # process installs its test run at exit again. A later
    # `require "minitest/autorun"` does nothing when a project file already
    # required it during the run.
    #
    # @api private
    # @param original [Method, nil] the value {prepare_minitest_autorun!} returned.
    # @return [void]
    def self.restore_minitest_autorun!(original)
      Minitest.define_singleton_method(:autorun, original) if original
      nil
    end
    private_class_method :restore_minitest_autorun!

    # Extra line when a source raises NameError and the run has no boot file.
    # `require:` files load after the sources, so they cannot define names the
    # source needs while it loads (#376, #217).
    SOURCE_NEEDS_BOOT_HINT = "a source that needs other files loaded first takes them from " \
                             "`boot:` (or `--boot`), which loads before the sources; " \
                             "`require:` files load after them"
    private_constant :SOURCE_NEEDS_BOOT_HINT

    # Require one project file in the tool process. A failure becomes a
    # {ProjectLoadError} whose message, and each cause in its list, is
    # redacted. The original backtrace is kept; the cause is not, because
    # Ruby would print its raw message.
    #
    # @api private
    # @param root [String] the project root.
    # @param path [String] the path as the user gave it.
    # @param on_name_error [String, nil] {ProjectLoadError#hint} when the file
    #   raises NameError. Sources pass {SOURCE_NEEDS_BOOT_HINT}. The boot
    #   file and `require:` files pass nil: those errors are not this case.
    # @raise [Errno::ENOENT] marked {MissingProjectFile}, when the requested file does not exist.
    # @raise [ProjectLoadError] when the file raises while it loads.
    # @return [void]
    def self.require_project_file(root, path, on_name_error: nil)
      # Outside the rescue: a path Ruby cannot expand (`~nosuchuser/boot.rb`)
      # gives a library caller its ArgumentError, not a load failure. The command
      # stops before the run: CLI.preflight_run_inputs!, exit 2.
      file = project_file!(root, path)

      begin
        require file
      rescue StandardError, ScriptError => e
        # Every part is redacted on its own, so the message build cannot raise
        # on mixed encodings and leave the raw error as the new one's cause.
        causes = []
        cause = e.cause
        while cause
          causes << Redaction.describe(cause)
          cause = cause.cause
        end
        # The exception that escaped, not an exception it wrapped. A
        # RuntimeError whose cause is a NameError is a different failure.
        hint = on_name_error if e.is_a?(NameError)
        error = ProjectLoadError.new(
          "cannot load #{Redaction.text(path)}: #{Redaction.describe(e)}",
          causes: causes, hint: hint
        )
        error.set_backtrace(e.backtrace)
        raise error, cause: nil
      end
    end
    private_class_method :require_project_file

    # Pure, injectable predicate: true when a transactional-fixture transaction is
    # already open on the connection. Keys off open_transactions so it is correct
    # whenever the transaction exists, regardless of when it opened. Any probe
    # error degrades safe to false -> caller clears (existing behaviour).
    def self.fixture_transaction_open?(base)
      pool = base.connection_pool
      pool.active_connection? && base.connection.open_transactions.positive?
    rescue StandardError
      false
    end
    private_class_method :fixture_transaction_open?
  end
end
