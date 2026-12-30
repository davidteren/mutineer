# frozen_string_literal: true

require "fileutils"
require "optparse"
require "open3"
require "shellwords"
require_relative "version"
require_relative "config"
require_relative "parser"
require_relative "project"
require_relative "pairing"
require_relative "changed_lines"
require_relative "runner"
require_relative "job_plan"
require_relative "reporter"
require_relative "kill_matrix"
require_relative "baseline"
require_relative "migrate"
require_relative "mutator_registry"
require_relative "triage"
require_relative "matrix_merge"
require_relative "init"
require_relative "redaction"
require_relative "database_urls"
require_relative "output_filter"

module Mutineer
  # Command-line entry point. `start` is the single public method called by
  # bin/mutineer; it parses argv, acts, and exits with a pinned code.
  #
  # Exit codes:
  #   0  success / requested output (--version, --help, score >= threshold)
  #   1  survivors below threshold, a runtime error, or an ignore id
  #      `migrate` could not map
  #   2  usage / flag error (unknown subcommand, invalid flag, unknown operator,
  #      out-of-range threshold)
  class CLI
    # How to run a source that pairing skipped.
    # The reporter keeps its own copy of the longer hint.
    UNPAIRED_RUN_HINT = "Add a test at the conventional path, or run those sources in a separate command with --test."

    # Command-line usage banner.
    BANNER = <<~USAGE
      Usage: mutineer [options] <command> [args]

      Commands:
        run [options] <source...> [--test <test>...]
                                                     Mutate, run, and report
        run --dry-run [options] <source...>          Print candidate mutations only
        triage REPORT.json --reason TEXT
            (--id ID ... | --all)                    Print ignore: entries for
                                                     survivors and for each copy
                                                     dropped as a repeat of one.
                                                     Does not edit files.
        matrix merge REPORT.json...                  Merge the --format json reports
                                                     of --matrix runs over different
                                                     sources into one kill matrix.
                                                     Prints JSON.
        migrate [options] <source...>                Rewrite old ignore ids in
                                                     .mutineer.yml. --dry-run lists
                                                     each change and every entry
                                                     that matches no mutant, writes
                                                     nothing, and exits 1 for a miss.
                                                     run warns and still exits 0
        init [--rails] [--force]                     Write .mutineer.yml and print
                                                     the first run command.
                                                     --force replaces an existing file.
        config KEY [run options]                     Print the cache_dir or baseline
                                                     that run would use. Writes nothing

      Run options:
        --test PATH          Test file, directory or quoted glob (repeat for more).
                             Omit to pair each source with its test by convention
                             and any tests: map in .mutineer.yml (not under
                             --dry-run). A source at app/<dir>/concerns/ with no
                             test there also pairs with a split test at its
                             namespace path. A source at packs/<pack>/app/ or
                             packs/<pack>/lib/ with no test by those rules pairs
                             by the same rules inside its pack.
                             --test replaces pairing and the map
        --operators LIST     Comma-separated operator names (default: Tier 1 set)
        --threshold FLOAT    Fail (exit 1) when score < FLOAT (default: 0 = off)
        --baseline FILE      Fail (exit 1) on NEW survivors / score drop vs a prior
                             --format json run (CI delta gate)
        --baseline-epsilon FLOAT  Score-drop tolerance for --baseline (default: 0)
        --only NAME          Restrict to one fully-qualified subject
        --since REF          Only mutate lines changed since git REF (e.g. origin/main)
        --no-since           Disable diff scoping (a typed no beats a .mutineer.yml since:)
        --since-paired-tests With --since, run only the tests paired with the sources
                             that have a mutant on a changed line (in-process and
                             --daemon; not with --test, --test-command,
                             --baseline, or --coverage-from on an in-process
                             --rails/--boot run; default: off)
        --no-since-paired-tests  Turn it off for one run (beats a .mutineer.yml
                             since_paired_tests:)
        --jobs N             Parallel worker count (default: processor count);
                             --test-command, --fail-fast, or --rails
                             without --daemon forces 1
        --strategy NAME      reload (whole-file) or redefine (surgical); default: reload
        --timeout SECONDS    Per-mutant time limit for in-process runs (default: 10;
                             not with --daemon or --test-command); a mutant over it
                             is a timeout, excluded from the score
        --capture-timeout SECONDS  Time limit for each coverage-capture subprocess
                             and the clean check (default: 120; not with --test-command);
                             the combined clean check gets the larger of this and
                             1.5x its files' summed capture time, rounded up
        --cache-dir DIR      Directory for the coverage cache (default: .mutineer;
                             not with --test-command)
        --load-path DIR, -I DIR  Put DIR on $LOAD_PATH before the boot file, the sources
                             and the tests (repeat for more; relative to the project
                             root; replaces load_path: in .mutineer.yml;
                             --test-command gets them in RUBYLIB)
        --coverage-from FILE Reuse the coverage.json of a --rails/--boot capture over
                             these sources or more; runs alone only the tests that
                             cover these sources
        --capture-only       Build and save the coverage map for every source; run no
                             mutant and write no report
        --framework NAME     minitest or rspec (default: auto-detect from --test names)
        --boot FILE          Require FILE once in the parent before the sources, then
                             fork per mutant (an app entry point or a gem's lib/<name>.rb;
                             needs a test, given or found by convention)
        --rails              Boot config/environment; without --daemon, defaults to
                             redefine and serial execution
        --test-command CMD   Run the target suite in the app's own runtime as a
                             subprocess (for apps on Ruby < 3.4). CMD must contain
                             %{files}. Scrubs Mutineer Ruby PATH pins; set RAILS_ENV
                             on the mutineer command (not as KEY=val inside CMD).
                             CMD must run tests in a fixed order: put SEED=1
                             before the mutineer command for Minitest, or add
                             --order defined to an RSpec CMD
        --daemon             Boot the app ONCE in a persistent daemon and fork per
                             mutant, with per-worker DB isolation so --jobs N is safe
                             under Rails (needs --rails/--boot; not with --test-command).
                             --no-daemon beats a .mutineer.yml daemon: (2.0 will default
                             --rails to --daemon; --no-daemon keeps it serial)
        --format human|json|html  Report format (default: human)
        --output FILE        Write the report to FILE instead of stdout
        --dry-run            List mutations without executing
        --fail-fast          Stop at the first surviving mutant (--no-fail-fast beats a
                             .mutineer.yml fail_fast:)
        --matrix             Run every covering test for each mutant and report blind and
                             redundant tests; the JSON report also lists each mutant's
                             killers (in-process only; not with --daemon, --test-command,
                             --fail-fast or --dry-run; --no-matrix beats a .mutineer.yml
                             matrix:)
        --allow-empty        Expect an empty run. Keep notices about unpaired sources
                             and changes with nothing to test (--no-allow-empty beats
                             a .mutineer.yml allow_empty:)
        --verbose            Show full error details: the backtrace and causes of a load
                             failure, the real error of a failed fork capture, the
                             --test-command output, and each errored mutant with its
                             cause in the human report (alias: --debug)

      Options:
        --list-operators  List available operators (default vs optional) and exit
        --version         Print version and exit
        --help            Print this help and exit
    USAGE

    # Parses arguments, executes the command, and exits.
    #
    # @param argv [Array<String>] raw command-line arguments.
    # @return [void]
    def self.start(argv)
      # Reports and warnings name paths. Under an ASCII locale the stdio
      # encoding is US-ASCII, so a non-ASCII path cannot be written.
      # Binary mode writes each string's own bytes: UTF-8 text stays UTF-8,
      # and a path that is not valid UTF-8 does not raise on the way out (#346).
      [$stdout, $stderr].each(&:binmode)

      # Set before any exit: the method's ensure reads it, and exit runs ensure.
      filter_owned = false
      previous_urls = nil
      if argv.first == "triage"
        exit Triage.run(argv[1..])
      end

      if argv.first == "init"
        exit Init.run(argv[1..])
      end

      if argv.first == "matrix"
        exit MatrixMerge.run(argv[2..]) if argv[1] == "merge"

        warn "mutineer: matrix takes one command, merge. #{MatrixMerge::USAGE}"
        exit 2
      end

      # The CLI layer holds only the fields the user typed, so Config.resolve
      # can tell a typed `false`/`nil` from an absent flag by whether the key exists.
      opts = {}
      show_operators = false
      parser = run_option_parser(opts) { show_operators = true }

      begin
        parser.parse!(argv)
      rescue OptionParser::ParseError, Mutineer::ConfigError => e
        warn "mutineer: #{e.message}"
        exit 2
      end

      if show_operators
        list_operators
        exit 0
      end

      if argv.empty?
        puts BANNER
        exit 0
      end

      begin
        file_path = Config.find_file
        file_hash = file_path ? Config.from_file(file_path, defer_operators: opts.key?(:operators)) : {}
        config = Config.resolve(opts, file_hash)
      rescue Mutineer::ConfigError => e
        # The lib layer raises instead of killing the host; the CLI maps a
        # config (usage) error to exit 2.
        warn "mutineer: #{e.message}"
        exit 2
      end

      case argv.first
      when "run"
        warn_config_root_mismatch(file_path, config.project_root) if file_path
        # Matrix conflicts first — same order as validate! — so a --matrix
        # clash is not hidden by a shape or expansion error (#407 OCR).
        # Expand --test before the guard. The guard reads config.tests.
        # migrate and config do not call this (#380).
        # A bad --test-command is reported next, not hidden by a --test error.
        # A capture-only run ignores --matrix (#739): CLI.run clears it.
        validate_matrix!(config) if config.matrix && !config.capture_only
        validate_test_command_shape!(config) if config.test_command
        # The test list as given, before a folder becomes its files: a folder
        # source reads it to find the test folders (#599).
        given_tests = config.explicit?(:tests) ? config.tests.dup : []
        expand_tests!(config) if config.explicit?(:tests)
        tests_as_sources = argv[1..].select do |arg|
          Pairing.test_given_as_source?(arg, project_root: config.project_root, tests: config.tests)
        end
        if config.explicit?(:tests) && tests_as_sources.any?
          warn "mutineer: #{tests_as_sources.join(', ')} looks like a test file, not a source. " \
               "A shell expands an unquoted glob into many files. " \
               "Quote the glob (--test 'test/**/*_test.rb'), pass the directory (--test test), " \
               "or repeat --test for each file"
          exit 2
        end
        # A directory source expands to its **/*.rb files; a file inside the
        # project becomes its root-relative path (#104). Test inference (when --test is omitted) happens in validate!.
        # A test folder below a typed folder, and a file of an explicit --test
        # list, is not a source (#554).
        left_out = []
        config.sources = Pairing.expand_sources(argv[1..], project_root: config.project_root,
                                                          left_out: left_out, tests: given_tests)
        in_test_folders = left_out.size
        if config.explicit?(:tests)
          # Real paths, so a symlink or another spelling of a test file still matches.
          abs = lambda do |path|
            full = File.expand_path(path, config.project_root)
            File.exist?(full) ? File.realpath(full) : full
          end
          # Under --test-command a --test folder stays a folder: read its test files here (#599).
          tests = config.tests.flat_map { |t| Pairing.expand_test(t, project_root: config.project_root) }.to_set(&abs)
          typed = argv[1..].to_set(&abs)
          dropped, config.sources = config.sources.partition { |s| tests.include?(abs.call(s)) && !typed.include?(abs.call(s)) }
          left_out.concat(dropped)
        end
        unless left_out.empty?
          noun = left_out.size == 1 ? "file" : "files"
          # Typing a folder keeps a test folder's files, not a --test list file.
          hint = in_test_folders.positive? ? "; type a test folder to keep its files" : ""
          warn "[mutineer] folder sources: left out #{left_out.size} #{noun}, such as #{left_out.first} " \
               "(a file in a test or spec folder beside app or lib, in a test, spec or tests folder that a " \
               "--test path goes through, or in the --test list, is not a source#{hint})"
        end
        # Direct writes from the app, a fork, or a subprocess inherit these
        # pipes (#341). Dotenv files are merged with any URLs the caller
        # already set, and that list is restored when start returns.
        previous_urls = Redaction.extra_urls
        Redaction.extra_urls = (previous_urls + DatabaseUrls.from_files(config.project_root)).uniq
        case OutputFilter.install
        when :started
          filter_owned = true
        when :failed
          warn "mutineer: cannot redirect stdout and stderr, so a database password would be printed"
          exit 1
        end
        run(config)
      when "migrate"
        warn_config_root_mismatch(file_path, config.project_root) if file_path
        unless file_path
          warn "mutineer: migrate needs a .mutineer.yml (none found from #{Dir.pwd})"
          exit 2
        end
        if argv[1..].empty?
          warn "mutineer: migrate requires at least one source file"
          exit 2
        end
        config.sources = Pairing.expand_sources(argv[1..], project_root: config.project_root)
        migrate(config, file_path)
      when "config"
        print_setting(config, argv[1])
      else
        warn "mutineer: unknown command '#{argv.first}'"
        exit 2
      end
    rescue StandardError, ScriptError => e
      # Last resort (#341): an error no handler above expects would otherwise
      # reach Ruby's default printer, which shows its message unredacted. Same
      # exit 1 as that printer, with the message and backtrace redacted. A
      # message that raises while it is built is not shown at all.
      details = begin
        e.full_message(highlight: false)
      rescue StandardError, ScriptError
        Redaction::FAILED
      end
      warn "mutineer: #{Redaction.text(details)}"
      exit 1
    ensure
      # Flush after the report is printed and before the process exits, while
      # extra_urls is still set. Then drop them so a later in-process call
      # does not keep this project's passwords.
      OutputFilter.uninstall if filter_owned
      Redaction.extra_urls = previous_urls unless previous_urls.nil?
    end

    # Builds the OptionParser for `mutineer run` and top-level options.
    # Populates `opts` with only the fields the user typed, so {Config.resolve}
    # can distinguish an explicit `false`/`nil` from an absent flag.
    #
    # @api private
    # @param opts [Hash{Symbol => Object}] hash populated with parsed options.
    # @yield called when `--list-operators` is parsed.
    # @return [OptionParser]
    def self.run_option_parser(opts = {}, &on_list_operators)
      OptionParser.new do |o|
        o.banner = BANNER
        o.on("--version") do
          puts Mutineer::VERSION
          exit 0
        end
        o.on("--help") do
          puts BANNER
          exit 0
        end
        o.on("--list-operators") { on_list_operators&.call }
        o.on("--dry-run") { opts[:dry_run] = true }
        o.on("--capture-only") { opts[:capture_only] = true }
        # A typed --no-* beats the .mutineer.yml key, so a file key that
        # conflicts with another flag can be turned off for one run.
        o.on("--[no-]fail-fast") { |on| opts[:fail_fast] = on }
        o.on("--[no-]matrix") { |on| opts[:matrix] = on }
        o.on("--[no-]allow-empty") { |on| opts[:allow_empty] = on }
        o.on("--[no-]since-paired-tests") { |on| opts[:since_paired_tests] = on }
        o.on("--only NAME") { |v| opts[:only] = v }
        o.on("--since REF") { |v| opts[:since] = Config.parse(:since, v) }
        # A typed "no" must beat a .mutineer.yml `since:` key: the key is present
        # with a nil value, and nil is a value.
        o.on("--no-since") { opts[:since] = nil }
        o.on("--test PATH") { |v| (opts[:tests] ||= []) << v }
        o.on("--operators LIST") do |v|
          opts[:operators] = Config.parse(:operators, v.split(",").map(&:strip))
        end
        o.on("--threshold FLOAT") { |v| opts[:threshold] = Config.parse(:threshold, v) }
        o.on("--jobs N") { |v| opts[:jobs] = Config.parse(:jobs, v) }
        o.on("--timeout SECONDS") { |v| opts[:timeout] = Config.parse(:timeout, v) }
        o.on("--capture-timeout SECONDS") { |v| opts[:capture_timeout] = Config.parse(:capture_timeout, v) }
        o.on("--cache-dir DIR") { |v| opts[:cache_dir] = Config.parse(:cache_dir, v) }
        # Repeats add to the flag's list. The whole list replaces the file's (#491).
        o.on("-I DIR", "--load-path DIR") do |v|
          (opts[:extra_load_paths] ||= []).concat(Config.parse(:extra_load_paths, v))
        end
        o.on("--coverage-from FILE") { |v| opts[:coverage_from] = Config.parse(:coverage_from, v) }
        o.on("--strategy STRAT") { |v| opts[:strategy] = Config.parse(:strategy, v) }
        o.on("--framework NAME") { |v| opts[:framework] = Config.parse(:framework, v) }
        o.on("--boot FILE") { |v| opts[:boot] = v }
        o.on("--rails") { opts[:rails] = true }
        o.on("--verbose") { opts[:verbose] = true }
        o.on("--debug") { opts[:verbose] = true } # alias of --verbose
        o.on("--format FORMAT") { |v| opts[:format] = Config.parse(:format, v) }
        o.on("--output FILE") { |v| opts[:output] = v }
        # --baseline-epsilon is CLI-only.
        o.on("--baseline FILE") { |v| opts[:baseline] = v }
        o.on("--baseline-epsilon FLOAT") { |v| opts[:baseline_epsilon] = Config.parse(:baseline_epsilon, v) }
        # Run the target suite as a subprocess in the app's OWN runtime so
        # mutineer (Ruby >= 3.4) can mutation-test apps pinned to an older Ruby.
        o.on("--test-command CMD") { |v| opts[:test_command] = v }
        # Boot the app ONCE in a persistent daemon and fork per mutant, with
        # per-worker DB isolation so --jobs N is safe under Rails.
        # A typed --no-daemon beats a .mutineer.yml `daemon: true`, and pins the
        # serial --rails path before 2.0 makes the daemon the default.
        o.on("--[no-]daemon") { |on| opts[:daemon] = on }
      end
    end

    # Settings `mutineer config` prints. The GitHub Action asks for these
    # (#394), so it does not copy the CLI's precedence and flag rules.
    PRINTABLE_SETTINGS = %w[cache_dir baseline].freeze

    # Prints the value `run` would use for one setting, resolved from the same
    # flags and .mutineer.yml, and exits 0. An unset value prints nothing.
    # Read-only: it creates no folder and writes no file. Other arguments, such
    # as sources, are ignored, so a caller can pass a run's arguments as they are.
    # An unknown or missing key is a usage error (exit 2).
    #
    # @api private
    # @param config [Mutineer::Config] the resolved configuration.
    # @param key [String, nil] the setting name.
    # @return [void]
    def self.print_setting(config, key)
      unless PRINTABLE_SETTINGS.include?(key)
        warn "mutineer: config needs one of #{PRINTABLE_SETTINGS.join(', ')}#{" (got '#{key}')" if key}"
        exit 2
      end
      value = config[key.to_sym]
      # Exactly one newline, even after a value that ends in one (puts would
      # add none), so a caller can strip it and keep the value whole.
      print value, "\n" unless value.nil?
      exit 0
    end

    # Rewrites old-format ids in the loaded `.mutineer.yml` `ignore:` list.
    # Prints each change. With `--dry-run`, writes nothing. Exits 1 when any
    # id matched no mutant in these sources and operators, or when an id in a
    # `{ id:, reason: }` entry now matches several mutants (split it by hand).
    # Those ids stay in the file. Exits 0 when every id is current or was
    # rewritten.
    # An unsupported `ignore:` shape exits 2 and leaves the file unchanged.
    #
    # @param config [Mutineer::Config] run configuration, sources already set.
    # @param file_path [String] the `.mutineer.yml` to edit.
    # @return [void]
    def self.migrate(config, file_path)
      current, old_to_new = Migrate.id_maps(config)
      text = File.read(file_path, encoding: "UTF-8")
      outcome = Migrate.rewrite(text, current, old_to_new)
      outcome.replacements.each do |rep|
        puts "[mutineer] #{rep.old_id} -> #{rep.new_ids.join(', ')}"
      end
      outcome.unmapped.each do |id|
        warn "[mutineer] ignore entry #{id} matched no mutant in these sources and operators. " \
             "It was left in place."
      end
      outcome.split.each do |rep|
        warn "[mutineer] ignore entry #{rep.old_id} has a reason and now matches several mutants " \
             "(#{rep.new_ids.join(', ')}). Split it into one entry per id by hand. It was left in place."
      end
      warn "[mutineer] dry run: .mutineer.yml was not changed" if config.dry_run
      replace_file(file_path, outcome.text) if !config.dry_run && outcome.text != text
      exit(outcome.unmapped.empty? && outcome.split.empty? ? 0 : 1)
    rescue ArgumentError => e
      warn "mutineer: #{e.message}"
      exit 2
    rescue Mutineer::ParseError => e
      warn "mutineer: error reading: #{e.message}"
      exit 1
    rescue SystemCallError => e
      warn "mutineer: #{e.message}"
      exit 2
    end

    # Replaces `path` with `contents` without truncating the original first.
    # The new bytes go to a temporary file in the same directory. That file
    # is closed before it is renamed over the target, and it keeps the
    # target's mode. A symlink is followed, so the target file changes and
    # the link stays. If the write fails, the temporary file is removed and
    # the original file is left as it was.
    #
    # @api private
    # @param path [String] the configuration file to replace.
    # @param contents [String] the full new text.
    # @return [void]
    def self.replace_file(path, contents)
      target = File.symlink?(path) ? File.realpath(path) : path
      directory = File.dirname(target)
      base = File.basename(target)
      temp = nil
      100.times do
        candidate = File.join(directory, ".#{base}.migrate-#{Process.pid}-#{rand(1_000_000_000)}.tmp")
        next if File.exist?(candidate)

        temp = candidate
        break
      end
      raise Errno::EEXIST, target unless temp

      mode = File.stat(target).mode & 0o7777
      # `perm` is still masked by the umask, so chmod restores the exact mode.
      File.write(temp, contents, perm: mode)
      File.chmod(mode, temp)
      File.rename(temp, target)
    rescue StandardError
      File.unlink(temp) if temp && File.exist?(temp)
      raise
    end

    # Lists available operators.
    #
    # @return [void]
    def self.list_operators
      MutatorRegistry::ALL.each_key do |name|
        state = MutatorRegistry.default?(name) ? "default" : "disabled"
        puts format("%-20s tier %d  %-9s %s",
                    name, MutatorRegistry.tier(name), state, MutatorRegistry::DESCRIPTIONS[name])
      end
    end

    # Runs the requested command after validation.
    #
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.run(config)
      if config.sources.empty?
        warn "mutineer: run requires at least one source file"
        exit 2
      end
      # Before validate!: it clears the settings a capture-only run ignores,
      # so their checks do not exit 2. Here, so a caller of run gets it too (#739).
      apply_capture_only!(config) if config.capture_only
      validate!(config)
      Config.warn_rails_default_change(config)
      warn_fail_fast_jobs(config)
      warn_baseline_fail_fast(config)

      config.dry_run ? dry_run(config) : execute(config)
    rescue ArgumentError => e
      # Unknown --operators value surfaces here; no backtrace reaches the user.
      warn "mutineer: #{Redaction.text(e.message)}"
      exit 2
    rescue Mutineer::ConfigError => e
      # A config value that only the booted app can check (`shared_databases`
      # naming the primary database). A usage error, raised before any mutant runs.
      warn "mutineer: #{e.message}"
      exit 2
    rescue SystemCallError => e
      # A missing/unreadable path reaches here as Errno::ENOENT etc. A plain
      # message and usage exit, never a raw backtrace.
      warn "mutineer: #{Redaction.text(e.message)}"
      exit 2
    rescue SyntaxError => e
      # Boot, source and require files report a SyntaxError as ProjectLoadError
      # below. This covers a file loaded on any other path; report it cleanly
      # rather than dumping a backtrace.
      warn "mutineer: cannot load source: #{Redaction.text(e.message)}"
      exit 1
    rescue Mutineer::ParseError => e
      warn "mutineer: error reading: #{Redaction.text(e.message)}"
      exit 1
    rescue Mutineer::SmokeCheckError => e
      # The unmutated suite is not green under --test-command: a broken
      # environment, not weak tests. Runtime error (exit 1), not usage (exit 2).
      warn "mutineer: #{Redaction.text(e.message)}"
      exit 1
    rescue Mutineer::ConcurrentRunError => e
      # Another process owns a source file. Runtime error (exit 1), not a
      # backtrace: the working tree is still the other run's responsibility.
      warn "mutineer: #{Redaction.text(e.message)}"
      exit 1
    rescue Mutineer::CoverageFromError => e
      warn "mutineer: #{Redaction.text(e.message)}"
      exit 2
    rescue Mutineer::DaemonBootError => e
      # The daemon is gone for good, so the run ended rather than scoring the rest
      # against it. A deliberate stop deserves a message, not a raw backtrace.
      warn "mutineer: #{Redaction.text(e.message)}"
      exit 1
    rescue Mutineer::ProjectLoadError => e
      # A boot file, source or --require file failed to load. The message is
      # already redacted; --verbose adds the backtrace and the cause chain.
      # A source NameError with no boot file adds one line that points at
      # boot: (#376). The hint is static text, so it needs no redaction.
      warn "mutineer: #{e.message}"
      warn "mutineer: #{e.hint}" if e.hint
      if config.verbose
        (e.backtrace || []).each { |frame| warn "\t#{Redaction.text(frame)}" }
        e.causes.each { |cause| warn "mutineer: caused by: #{cause}" }
      else
        warn "mutineer: re-run with --verbose for the backtrace and causes"
      end
      exit 1
    end

    # A written --jobs above 1 has no effect under --fail-fast, which runs one
    # worker (#638). Says so once, naming where each value came from. Runs
    # after {validate!}, so a run that a check already forced to one worker
    # (`--test-command`, `--rails` without `--daemon`) gets only that line.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.warn_fail_fast_jobs(config)
      return unless config.fail_fast && config.explicit?(:jobs) && config.jobs.to_i > 1 && !config.dry_run

      warn "[mutineer] #{config.origin(:jobs)} has no effect: #{config.origin(:fail_fast)} stops at the first " \
           "survivor and runs one worker. Remove one of the two."
    end

    # Mutineer 2.0 exits 2 for `--baseline` with fail-fast, also in a dry run,
    # so 1.x says so. A capture-only run turns fail-fast off before this check.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.warn_baseline_fail_fast(config)
      return unless config.baseline && config.fail_fast

      warn "mutineer: #{config.origin(:baseline)} is combined with #{config.origin(:fail_fast)}. A fail-fast run " \
           "stops at the first survivor, so it can miss a new survivor, and #{BECOMES_ERROR_IN_2_0}. Turn fail-fast " \
           "off in the job that uses the baseline: remove --fail-fast, or pass --no-fail-fast when the config file " \
           "sets fail_fast."
    end

    # Flag validation: every flag/usage failure exits 2, consistent with the
    # taxonomy above. CI can tell "mistyped flag" from "tests too weak."
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate!(config)
      # First, so a conflict is reported before another check rewrites the config.
      validate_matrix!(config) if config.matrix
      validate_test_command!(config) if config.test_command

      validate_since!(config) if config.since
      # Non-JSON dry runs ignore --output (warn_unused_dry_run_settings); skip
      # the path check so a missing parent does not exit 2 before that warning.
      # A capture-only run reads no baseline and writes no report (#739).
      unless config.capture_only
        if config.output && (!config.dry_run || config.format == "json")
          preflight_output!(config.output, config)
        end
        preflight_baseline!(config.baseline) if config.baseline
        # Human dry runs write nothing; JSON dry runs write --output (#362), so
        # they need the same-file guard that blocks overwriting a baseline (#281).
        if config.output && config.baseline && (!config.dry_run || config.format == "json")
          preflight_same_file!(config)
        end
      end

      # Resolve / warn for the tests: map before autopair. Dry-run skips
      # autopair but still checks unmatched patterns (#382 R5, R12).
      prepare_test_map!(config)

      # When --test is omitted, infer each source's test by convention. Autopair
      # also re-detects framework from inferred tests when --framework was not set.
      autopair!(config) unless config.dry_run

      validate_daemon!(config) if config.daemon
      warn_unused_coverage_from(config)
      warn_unused_since_paired_tests(config)
      warn_since_paired_tests_default(config)
      warn_unused_dry_run_settings(config)

      # A real boot run needs at least one --test file (nothing to select from
      # otherwise). A dry run runs no tests, so it needs none (#410).
      if config.boot && config.tests.empty? && !config.dry_run
        warn "mutineer: --boot/--rails requires at least one --test file"
        exit 2
      end

      validate_paths!(config)
    end

    # --test-command runs the target suite in the app's own runtime. Validate its
    # shape up front (usage errors → exit 2) and force serial execution: each
    # subprocess boots the app and opens its own fixture transaction against the
    # same DB, so --jobs > 1 would corrupt results (fixture-contention hazard).
    # Unlike --rails, this path has NO per-worker DB isolation to opt into, so an
    # explicit --jobs N is forced to 1 rather than honored.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate_test_command!(config)
      validate_test_command_shape!(config)
      if config.boot
        warn "mutineer: --test-command cannot be combined with --boot/--rails " \
             "(the external subprocess boots the app itself)"
        exit 2
      end
      if config.strategy == "redefine"
        warn "mutineer: --test-command supports only --strategy reload " \
             "(surgical redefine needs a shared VM; the subprocess has its own)"
        exit 2
      end
      warn_unused_settings(config, "--test-command", %i[timeout capture_timeout cache_dir])
      return unless config.jobs > 1

      warn "[mutineer] --test-command runs serially (no per-worker DB isolation yet); forcing --jobs 1."
      config.jobs = 1
    end

    # The --test-command text must not be blank and must contain %{files} as a word of its own
    # (only a whole word is replaced, see {ExternalBackend.build_argv}; a word such as
    # --files=%{files} would reach the command unchanged).
    # It prints nothing when the text is valid, so a second call is safe.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate_test_command_shape!(config)
      if config.test_command.strip.empty?
        warn "mutineer: --test-command must not be empty"
        exit 2
      end
      unless config.test_command.include?("%{files}")
        warn "mutineer: --test-command must contain %{files} (where the --test paths are substituted)"
        exit 2
      end
      return unless files_in_longer_word?(config.test_command)

      warn "mutineer: --test-command has %{files} inside a longer word; put %{files} as a word of its own " \
           "(for example `rspec %{files}`, not `rspec --files=%{files}`)"
      exit 2
    end

    # True when a word of the command holds %{files} but is not exactly %{files}.
    # An unclosed quote cannot be split; the run reports that, so it counts as false here.
    #
    # @api private
    # @param command [String] the --test-command text.
    # @return [Boolean]
    def self.files_in_longer_word?(command)
      Shellwords.split(command).any? { |word| word != "%{files}" && word.include?("%{files}") }
    rescue ArgumentError
      false
    end

    # --daemon selects the persistent-daemon backend (boot once, fork per mutant,
    # per-worker DB isolation on SQLite, Postgres, and MySQL). Usage errors exit 2:
    # cannot combine with --test-command; requires --rails or --boot;
    # reload strategy only (redefine needs a shared VM surgical path the daemon
    # does not ship).
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate_daemon!(config)
      if config.test_command
        warn "mutineer: choose one backend — --daemon and --test-command cannot be combined"
        exit 2
      end
      unless config.rails || config.boot
        warn "mutineer: --daemon needs an app to boot; add --rails (or --boot FILE)"
        exit 2
      end
      warn_unused_settings(config, "--daemon", %i[timeout])
      return if config.strategy == "reload"

      # --rails defaults strategy to redefine; daemon always whole-file loads.
      warn "[mutineer] --daemon uses --strategy reload " \
           "(redefine is not supported on the daemon path); forcing reload."
      config.strategy = "reload"
    end

    # Where each setting a backend may ignore applies, for the warning.
    UNUSED_SETTING_SCOPE = {
      timeout: "in-process runs only",
      capture_timeout: "in-process and --daemon coverage capture",
      cache_dir: "the in-process and --daemon coverage cache",
      coverage_from: "in-process --rails/--boot runs"
    }.freeze

    # Warns when `--coverage-from` is set on a run that captures no coverage.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.warn_unused_coverage_from(config)
      mode = if config.test_command then "--test-command"
             elsif config.daemon then "--daemon"
             elsif config.dry_run then "--dry-run"
             elsif !JobPlan.coverage_from_reused?(config) then "a run without --rails/--boot"
             end
      warn_unused_settings(config, mode, %i[coverage_from]) if mode
    end

    # Says when `since_paired_tests` is on under `--since` but the run keeps
    # its full test list anyway (#496): an explicit `--test` list, a
    # `--test-command` run, a `--coverage-from` capture that the run reuses
    # (its test list must match; {JobPlan.coverage_from_reused?}), or a
    # `--baseline` gate (flag or file key), which a narrowed run could pass
    # with a new survivor hidden as `no_coverage`. Names the first that
    # applies. A run without `--since`, or with the setting off, prints
    # nothing. A dry run runs no tests and prints nothing.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.warn_unused_since_paired_tests(config)
      return unless config.since_paired_tests && config.since && !config.dry_run

      reason = if config.explicit?(:tests) then "--test is given"
               elsif config.test_command then "--test-command is given"
               elsif JobPlan.coverage_from_reused?(config) then "--coverage-from is given"
               elsif config.baseline then "#{config.origin(:baseline)} is given"
               end
      warn "[mutineer] #{config.origin(:since_paired_tests)} has no effect when #{reason}" if reason
    end

    # Mutineer 2.0 turns `since_paired_tests` on by default, so a `--since` run
    # that would change says so now. The runs whose full test list 2.0 keeps
    # stay quiet: a positive `--threshold`, a `--baseline`, and each case that
    # {warn_unused_since_paired_tests} names. A written value is the user's
    # choice, and a dry run runs no tests.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.warn_since_paired_tests_default(config)
      return if !config.since || config.dry_run || config.explicit?(:since_paired_tests)
      return if config.threshold.to_f.positive? || config.baseline
      return if config.explicit?(:tests) || config.test_command || JobPlan.coverage_from_reused?(config)

      warn "[mutineer] in Mutineer 2.0, a --since run with no --threshold above 0 and no --baseline uses only the tests " \
           "paired with the changed sources (since_paired_tests becomes the default). Pass --no-since-paired-tests " \
           "(or since_paired_tests: false) to keep this run as it is, or --since-paired-tests to get the 2.0 run now."
    end

    # `--dry-run` prints a candidate list; `--format html` never renders one,
    # and `--output` only writes when `--format json` builds that list (#362).
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.warn_unused_dry_run_settings(config)
      return unless config.dry_run

      if config.explicit?(:format) && config.format == "html"
        warn "[mutineer] --format html has no effect with --dry-run " \
             "(it applies to a completed run; use --format json for candidates); ignoring it."
      end
      return unless config.explicit?(:output) && config.format != "json"

      warn "[mutineer] #{config.origin(:output)} has no effect with --dry-run " \
           "(it applies to --format json dry runs); ignoring it."
    end

    # A backend that never reads a setting the user set would silently do
    # nothing with it, so say so. `--test-command` builds no coverage map and
    # has its own runtime, so it reads none of {UNUSED_SETTING_SCOPE}; the
    # daemon reads the capture limit and the cache directory but keeps its own
    # per-mutant limit.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @param backend [String] the backend's flag.
    # @param keys [Array<Symbol>] the settings that backend ignores.
    # @return [void]
    def self.warn_unused_settings(config, backend, keys)
      keys.each do |key|
        next unless config.explicit?(key)

        applies = UNUSED_SETTING_SCOPE.fetch(key)
        warn "[mutineer] #{config.origin(key)} has no effect with #{backend} (it applies to #{applies}); ignoring it."
      end
    end

    # --matrix runs on the in-process backend and needs every mutant's whole
    # covering run, so a backend that cannot name the failing test, or a run that
    # stops early, is a usage error (exit 2), never a quietly partial matrix.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate_matrix!(config)
      conflict, reason =
        if config.dry_run
          [:dry_run, "a dry run runs no tests, so it has no matrix"]
        elsif config.daemon
          [:daemon, "the kill matrix runs on the in-process backend only"]
        elsif config.test_command
          [:test_command, "the external suite reports pass or fail, not which test failed"]
        elsif config.fail_fast
          [:fail_fast, "a fail-fast run is partial, so blind and redundant tests would be wrong"]
        end
      return unless conflict

      # Say how to turn off whichever side came from the file, for this run.
      hint =
        if config.origin(:matrix) != "--matrix"
          "; pass --no-matrix to run without it"
        elsif conflict == :fail_fast && config.origin(:fail_fast) != "--fail-fast"
          "; pass --no-fail-fast to run without it"
        else
          ""
        end
      warn "mutineer: #{config.origin(:matrix)} cannot be combined with #{config.origin(conflict)} (#{reason}#{hint})"
      exit 2
    end

    # --since needs a real git repo and a resolvable ref; either failure is a
    # usage error (exit 2) so CI sees "bad invocation," not "tests too weak."
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate_since!(config)
      _out, _err, status = Open3.capture3(
        "git", "-C", config.project_root, "rev-parse", "--verify", "--quiet",
        "#{config.since}^{commit}"
      )
      return if status.success?

      inside, = Open3.capture3(
        "git", "-C", config.project_root, "rev-parse", "--is-inside-work-tree"
      )
      msg = inside.strip == "true" ? "unknown git ref: #{config.since}" : "--since requires a git repository"
      warn "mutineer: #{msg}"
      exit 2
    rescue Errno::ENOENT
      warn "mutineer: --since requires git on PATH"
      exit 2
    end

    # Validate path existence up front so a typo is a clean usage error (exit 2),
    # not an Errno::ENOENT backtrace from deep in the run. Flag checks run first
    # so a bad flag still reports the flag, not the missing file. A `load_path`
    # entry must be a directory (#491). Under --test-command an entry must
    # also have no path separator, as it goes in RUBYLIB; there an entry that
    # fails either check only warns and is skipped, until 2.0 (#535).
    # Config.parse has already checked the value's shape in every mode.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.validate_paths!(config)
      missing = (config.sources + config.tests)
                .reject { |p| File.exist?(File.expand_path(p, config.project_root)) }
      unless missing.empty?
        warn "mutineer: no such file: #{missing.join(', ')}"
        exit 2
      end
      if config.test_command
        _usable, skipped = ExternalBackend.split_load_dirs(config)
        unless skipped.empty?
          warn "[mutineer] --test-command skips these load_path entries: #{skipped.join(', ')} " \
               "(#{config.origin(:extra_load_paths)}). Each must be a directory with no \"#{File::PATH_SEPARATOR}\" " \
               "in its path: fix a mistyped path, and pass -I inside the test command for a path RUBYLIB cannot hold. " \
               "Mutineer 2.0 exits 2 here."
        end
        return
      end

      not_dirs = JobPlan.extra_load_dirs(config).reject { |dir| File.directory?(dir) }
      return if not_dirs.empty?

      warn "mutineer: not a directory: #{not_dirs.join(', ')} (#{config.origin(:extra_load_paths)})"
      exit 2
    end

    # Pairs each source with its conventional tests and any matching
    # `tests:` map entries. A source with neither is unpaired. Source
    # order is kept. This does not change `config`.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @param resolved [Hash, nil] output of {Pairing.resolve_test_map}, or nil.
    # @return [Array(Array<Array(String, Array<String>)>, Array<String>)]
    #   paired rows of [source, tests], then unpaired paths.
    def self.convention_pairs(config, resolved: nil)
      resolved ||= @resolved_test_map
      paired = []
      unpaired = []
      config.sources.each do |source|
        convention = Pairing.infer_tests(source, project_root: config.project_root, prefer: config.framework)
        mapped = resolved ? Pairing.mapped_tests_for(source, resolved) : []
        tests = (convention + mapped).uniq
        if tests.empty?
          unpaired << source
        else
          paired << [source, tests]
        end
      end
      [paired, unpaired]
    end

    # Expand each typed --test value before a run. A blank value exits 2.
    # With --test-command, a directory stays as typed. A glob still expands.
    # A directory or glob with no test file exits 2. Each expanded value
    # prints one count on stderr. Duplicate files keep the first spelling.
    # The framework is detected again from the expanded list, unless the
    # user set it.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.expand_tests!(config)
      root = config.project_root
      seen = {}
      tests = []
      counts = []
      errors = []

      Array(config.tests).each do |value|
        kind = Pairing.classify_test_value(value, project_root: root)
        if kind == :blank
          errors << %(mutineer: --test must name a file, a directory or a glob, not blank (got: "#{value}"))
          next
        end
        if kind == :directory && config.test_command
          store_test_path(tests, seen, root, value)
          next
        end

        paths = Pairing.expand_test(value, project_root: root)
        if paths.empty?
          errors << no_test_match_message(value, kind)
          next
        end
        if kind == :directory || kind == :glob
          noun = paths.size == 1 ? "file" : "files"
          counts << "[mutineer] --test #{value}: #{paths.size} test #{noun}"
        end
        paths.each { |path| store_test_path(tests, seen, root, path) }
      end

      unless errors.empty?
        errors.each { |msg| warn msg }
        exit 2
      end

      counts.each { |line| warn line }
      config.tests = tests
      config.framework = Config.detect_framework(config.tests) unless config.explicit?(:framework)
    end

    # Usage text when a directory or glob matched no test file.
    #
    # @api private
    # @param value [String] the --test value, as typed.
    # @param kind [Symbol] :directory or :glob.
    # @return [String]
    def self.no_test_match_message(value, kind)
      message = "mutineer: --test #{value} matched no test files"
      return message unless kind == :directory

      "#{message}. A directory gives the files under it named *_test.rb, *_spec.rb or test_*.rb."
    end

    # Keep the first spelling of one absolute test path.
    #
    # @api private
    # @param tests [Array<String>] paths kept so far.
    # @param seen [Hash{String => true}] absolute paths already kept.
    # @param root [String] project root.
    # @param path [String] path as it should be stored.
    # @return [void]
    def self.store_test_path(tests, seen, root, path)
      key = File.expand_path(path, root)
      return if seen[key]

      seen[key] = true
      tests << path
    end

    # Warn or resolve the optional `tests:` map before pairing. With `--test`
    # and a non-empty map, print one line that the map has no effect (R9) and
    # resolve nothing. Otherwise expand every pattern; an unmatched pattern is
    # exit 2 (R5). The resolved map is stashed for {autopair!} and
    # {convention_pairs}. Dry-run still runs this check (R12) even though it
    # skips autopair.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.prepare_test_map!(config)
      @resolved_test_map = nil
      return if config.test_map.empty?

      if config.explicit?(:tests)
        warn "[mutineer] #{config.origin(:test_map)} has no effect when --test is given"
        return
      end

      resolved = Pairing.resolve_test_map(config.test_map, project_root: config.project_root)
      unless resolved[:unmatched].empty?
        miss = resolved[:unmatched].first
        # Prefer the loaded path: find_file can pick a home or parent config,
        # and basename-only text hides which file failed the map check.
        label = Config.find_file || CONFIG_FILE
        warn "mutineer: #{label}: tests entry #{miss[:entry]}: " \
             "#{miss[:key]} pattern #{miss[:pattern].inspect} matched no file"
        exit 2
      end
      @resolved_test_map = resolved
    end

    # Auto-pair sources to tests by path convention when no --test was given
    # (explicit --test wins). Each source keeps its paired tests, then any
    # mapped tests from the resolved `tests:` map (R6, R10). A source with
    # neither is dropped with a one-line stderr warning and stored on
    # `config.unpaired_sources`. The run continues with the rest. Split files
    # for one source are all kept (#87). If every source is dropped: in boot
    # mode the dedicated --boot/--rails-requires-test check reports it;
    # otherwise exit 2 with a usage message. The framework is re-detected from
    # the inferred set unless it was set explicitly (a spec-only project
    # loads/reports as rspec). The paired rows are kept on
    # `config.tests_by_source`, for `since_paired_tests` (#496). An explicit
    # test list leaves `unpaired_sources` and `tests_by_source` empty and does
    # not drop sources.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.autopair!(config)
      return unless config.tests.empty?

      resolved = @resolved_test_map
      @resolved_test_map = nil
      if resolved.nil? && !config.test_map.empty? && !config.explicit?(:tests)
        resolved = Pairing.resolve_test_map(config.test_map, project_root: config.project_root)
      end

      paired, unpaired = convention_pairs(config, resolved: resolved)
      unpaired.each do |source|
        warn "[mutineer] no test found by convention for #{source}; skipping"
      end
      config.unpaired_sources = unpaired
      config.sources = paired.map(&:first)
      config.tests_by_source = paired.to_h
      config.tests   = paired.flat_map(&:last).uniq
      config.framework = Config.detect_framework(config.tests) unless config.explicit?(:framework)

      return unless config.sources.empty?
      return if config.boot # let the --boot/--rails-requires-test check report it

      warn "mutineer: no test files found by convention; pass --test or add tests"
      exit 2
    end

    # A missing/unreadable/unparseable baseline is a usage error (exit 2),
    # mirroring --output/--since preflight, so CI sees "bad invocation," not a
    # backtrace mid-run. Validating up front = attempting the load (it raises
    # ConfigError/SystemCallError; the actual diff reloads in execute).
    #
    # @api private
    # @param path [String] baseline file path.
    # @return [void]
    def self.preflight_baseline!(path)
      Baseline.load(path)
    rescue Mutineer::ConfigError, SystemCallError => e
      warn "mutineer: #{e.message}"
      exit 2
    end

    # #281: a report written over its own baseline turns a failed gate into the
    # next baseline. Same check as the Action's guard (action.yml); the message
    # is that guard's text adapted for the CLI, so keep the two in step. The
    # output is expanded the way Reporter#report writes it, so `x/../b.json`
    # with a missing `x/` still matches `b.json`. File.identical? is false when
    # either file is missing, so a new output path never matches.
    # Unlike the Action's guard, a human dry run skips this check: it writes no
    # report. JSON dry runs write `--output`, so they call this guard (#362).
    #
    # @api private
    # @param config [Mutineer::Config] run configuration (output and baseline set).
    # @return [void]
    def self.preflight_same_file!(config)
      output = File.expand_path(config.output)
      return unless File.identical?(output, config.baseline)

      warn "mutineer: --output and #{config.origin(:baseline)} are the same file ('#{File.realpath(output)}'). " \
           "A failing run would replace the baseline. Write the report to a separate path. " \
           "Copy that file onto the baseline only when the run exits 0."
      exit 2
    end

    # Preflights an output path. A missing parent is a usage error (exit 2),
    # except the cache directory: the documented `--output .mutineer/run.json`
    # must work on a fresh checkout. It is created here, before the run, so a
    # failure to create it exits 2 up front. A later failed check can leave the
    # empty cache directory behind (a real run creates it anyway). A human dry
    # run writes no report, so it creates nothing; `--dry-run --format json`
    # writes the candidate list and may create the cache dir (#362).
    #
    # @api private
    # @param path [String] output file path.
    # @param config [Mutineer::Config] run configuration (for the cache directory).
    # @return [void]
    def self.preflight_output!(path, config)
      dir = File.dirname(File.expand_path(path))
      if !File.exist?(dir) && dir == File.expand_path(config.cache_dir, config.project_root)
        return if config.dry_run && config.format != "json"

        begin
          FileUtils.mkdir_p(dir)
        rescue SystemCallError => e
          warn "mutineer: cannot write to #{path}: #{e.message}"
          exit 2
        end
      end
      return if File.directory?(dir) && File.writable?(dir)

      reason = File.directory?(dir) ? "directory is not writable" : "no such directory"
      warn "mutineer: cannot write to #{path}: #{reason}"
      exit 2
    end

    # The settings a capture-only run ignores, because it runs no mutant (#739).
    # --format is left out: the GitHub Action always passes it.
    CAPTURE_ONLY_IGNORED = %i[since since_paired_tests baseline baseline_epsilon threshold only fail_fast matrix
                              output timeout operators allow_empty].freeze

    # Checks --capture-only (#739): exits 2 for a setting that cannot go with
    # it, warns once for each typed flag it ignores, and clears the ignored
    # settings that a later step reads.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.apply_capture_only!(config)
      conflict = if config.dry_run
                   "--dry-run (a dry run captures no coverage)"
                 elsif config.test_command
                   "#{config.origin(:test_command)} (that backend builds no coverage map)"
                 elsif JobPlan.coverage_from_reused?(config)
                   "--coverage-from (the run would reuse that map, not capture one)"
                 end
      if conflict
        warn "mutineer: --capture-only cannot be combined with #{conflict}"
        exit 2
      end
      CAPTURE_ONLY_IGNORED.each do |key|
        next unless config.explicit?(key) && config.origin(key).start_with?("--") && config[key]

        warn "[mutineer] #{config.origin(key)} has no effect with --capture-only (no mutant runs); ignoring it."
      end
      # Only these are read later in the run; only, threshold and format are not.
      # baseline and output stay set: the run writes neither, but the coverage
      # cache must still count them as own files (JobPlan.own_paths), or the
      # next run does not reuse the map. validate! skips their checks.
      config.since = nil
      config.operators = nil # Runner resolves it before the capture-only branch.
      config.matrix = false
      config.fail_fast = false
    end

    # Runs a capture-only run: builds and saves the coverage map, runs no
    # mutant, writes no report, and exits 0. A failed capture raises, and so
    # does a test file whose capture failed (a load error, a timeout or a
    # crash): the saved map lacks its lines, so the run deletes a map it saved.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    # @raise [Mutineer::SmokeCheckError] when no complete map was built or
    #   the map could not be saved.
    def self.capture_only(config)
      cache = File.expand_path(config.cache_dir, config.project_root)
      map = File.join(cache, "coverage.json")
      before = map_signature(map)
      begin
        FileUtils.mkdir_p(cache) # so a later error that names the map is the save itself
        _, _, extras = Runner.execute(config)
        raise SmokeCheckError, "--capture-only built no coverage map" unless extras[:capture_only]

        failed = extras.fetch(:failed_test_files, [])
        if failed.any?
          raise SmokeCheckError, "--capture-only: the capture failed for #{failed.join(', ')}, so the map would " \
                                 "lack the lines they cover; the run deleted it. Fix the cause (a load error, a timeout or a crash) and run again."
        end
      rescue SystemCallError => e
        # Only the cache folder or the map save is a failed capture (#766); a
        # missing boot or require file stays a usage error (exit 2).
        raise unless !File.directory?(cache) || e.message.include?(map)

        File.delete(map) if map_signature(map) != before && File.file?(map)
        raise SmokeCheckError, "--capture-only could not read or save the coverage map: #{Redaction.text(e.message)}"
      rescue SmokeCheckError
        # A map this run saved is incomplete; a later --coverage-from must not reuse it (#766).
        File.delete(map) if map_signature(map) != before && File.file?(map)
        raise
      end
      warn "[mutineer] coverage map saved to #{config.cache_dir}/coverage.json. No mutant ran."
      exit 0
    end

    # The identity of a saved coverage map: its inode, size and mtime, or nil
    # when there is none. The cache writes through a rename, so a new save
    # always changes it.
    #
    # @api private
    # @param path [String] absolute path of coverage.json.
    # @return [Array, nil]
    def self.map_signature(path)
      st = File.stat(path)
      [st.ino, st.size, st.mtime]
    rescue SystemCallError
      nil
    end

    # Executes the run command.
    #
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.execute(config)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC) # #495: timing.total_seconds
      if config.tests.empty?
        # A capture-only run cannot use --dry-run, so the hint leaves it out.
        warn "mutineer: run requires at least one --test file#{' (or use --dry-run)' unless config.capture_only}"
        exit 2
      end
      # Here, not in CLI.run as --dry-run: it needs the test check above and the autopair before it.
      return capture_only(config) if config.capture_only

      operator_classes = MutatorRegistry.resolve(config.operators || MutatorRegistry::DEFAULT_NAMES)
      unpaired, failures, unpaired_extras = JobPlan.unpaired_counts(config, operator_classes)
      warn_unpaired_count_failures(failures)

      aggregate, source_map, extras = Runner.execute(config)
      # Pairing drops unpaired sources before collect_jobs. Their ids still
      # count, so a real run agrees with a dry run of the same files. The
      # baseline keeps the paired id map: an unpaired mutant is not a survivor.
      legacy_matches = merged_legacy_matches(extras[:legacy_ignore_matches], unpaired_extras[:legacy_ignore_matches])
      warn_legacy_ignore_matches(legacy_matches)
      # Matched before --since narrows the jobs, so an entry for a mutant
      # outside the diff is not listed. --only returns an empty list.
      known = { id_map: extras[:id_map].merge(unpaired_extras[:id_map]),
                dropped_id_map: extras[:dropped_id_map].merge(unpaired_extras[:dropped_id_map]) }
      unmatched_ignores = unmatched_ignore_ids(config, known)
      warn_unmatched_ignores(unmatched_ignores)
      matrix = KillMatrix.new(aggregate.results) if config.matrix
      reporter = Reporter.new(aggregate, source_map, matrix: matrix, unpaired: unpaired,
                              fail_fast: config.fail_fast)

      # Diff the current run against the baseline (preflighted above) by the
      # stable survivor id. The delta is rendered inline (human section / additive
      # json block) and gates exit independently of --threshold. A --since run is
      # scoped: its score covers a different denominator than a full-run baseline,
      # so only the new-survivor half of the gate applies (see Baseline#diff).
      delta = if config.baseline
                Baseline.load(config.baseline).diff(aggregate, epsilon: config.baseline_epsilon,
                                                               scoped: !config.since.nil?,
                                                               id_map: extras[:id_map],
                                                               project_root: config.project_root)
              end
      warn_legacy_baseline if delta&.legacy_matches&.positive?

      # ignore counts old-format entries (one warning each), not the ids they matched.
      legacy_id_matches = { ignore: legacy_matches.size,
                            baseline: delta ? delta.legacy_matches : 0 }
      phases = extras.fetch(:timing, {})
      growth_rows = extras.fetch(:callback_growth, [])
      timing = { total_seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started,
                 boot_seconds: phases[:boot_seconds], coverage_seconds: phases[:coverage_seconds],
                 clean_check_seconds: phases[:clean_check_seconds], mutants_seconds: phases[:mutants_seconds] }
      reporter.report(out: $stdout, err: $stderr, threshold: config.threshold,
                      format: config.format, output: config.output, baseline: delta,
                      scoped: !config.since.nil?, legacy_id_matches: legacy_id_matches,
                      unmatched_ignores: unmatched_ignores,
                      declined: extras.fetch(:declined, {}), subjects: extras.fetch(:subjects, 0),
                      unmutated_subjects: extras.fetch(:unmutated_subjects, []),
                      copies: extras.fetch(:copies, {}), timing: timing,
                      callback_growth: growth_rows, verbose: config.verbose,
                      tests_narrowed: extras.fetch(:tests_narrowed, false),
                      narrowed_clean_failed: extras[:narrowed_clean_failed])
      if aggregate.total.zero?
        # Only the empty-run message needs the count before --since across all sources.
        unscoped = extras[:unscoped_mutants].to_i + unpaired_extras[:unscoped_mutants]
        warn_empty_run(config, extras.merge(unscoped_mutants: unscoped), unpaired)
      end
      # nil: the run could not create its log, and a stderr line said so.
      warn_callback_growth(growth_rows || [])

      # Warn (stderr, so it never pollutes json/html) that an external run's score
      # is not comparable to an in-process run: no coverage narrowing (uncovered
      # mutants count as survivors), and an infra failure that exits 1 can still
      # score as a kill (#292): with the summary check on, when its output names a
      # failing test; with it off (the clean run printed no Minitest or RSpec
      # summary line), on any exit 1, a load crash included. Daemon coverage
      # fallback warnings are emitted from the runner only when the map is
      # unavailable, not on every --daemon run.
      if config.test_command
        warn "[mutineer] --test-command score is an upper bound, not comparable to an " \
             "in-process run: no coverage narrowing (uncovered mutants count as survivors). " \
             "Only exit 1 counts as a kill, or a SimpleCov gate exit whose summary shows a failing " \
             "test (an RSpec --failure-exit-code other than 1 makes every kill an error). When the clean run printed a Minitest or RSpec summary line, " \
             "Mutineer also reads it to tell a crash from a kill. See https://github.com/davidteren/mutineer/blob/main/docs/rails-setup.md#apps-on-ruby--34"
      end

      # Nudge toward the opt-in tier-2 operators (human report only: never
      # pollute JSON output).
      if !%w[json html].include?(config.format) && (hint = tier2_hint(config.operators))
        puts hint
      end

      # --baseline and --threshold are independent gates OR'd together.
      # `max` of two 0/1 codes is the OR; usage (2) is handled earlier and wins.
      baseline_exit = delta&.regressed ? 1 : 0
      exit [reporter.exit_code(threshold: config.threshold), baseline_exit].max
    end

    # Explains an empty run on stderr for every format. A positive or unknown
    # unpaired count takes precedence. Otherwise, a --since run has nothing to
    # test if any source had mutants before filtering, including a source
    # with no paired test (#788).
    #
    # @param config [Mutineer::Config] run configuration.
    # @param extras [Hash] the run extras; `:unscoped_mutants` counts the mutants (run and
    #   suppressed) before --since, `:declined` the candidates each operator did not mutate,
    #   and `:subjects` the methods found (#386).
    # @param unpaired [Hash{String => Integer, nil}] file => mutant count for sources
    #   pairing skipped. nil means the count failed.
    # @return [void]
    def self.warn_empty_run(config, extras, unpaired = {})
      known = unpaired.each_value.sum { |count| count.is_a?(Integer) ? count : 0 }
      unless config.allow_empty
        in_2_0 = " Without --allow-empty (or allow_empty: true), #{BECOMES_ERROR_IN_2_0} (exit 3). " \
                 "Pass it only if you expect this empty run."
      end
      if known.positive?
        body = if known == 1
                 "1 mutant is in a source with no paired test"
               else
                 "#{known} mutants are in sources with no paired test"
               end
        warn "mutineer: no mutant ran. #{body} (unpaired_sources[] in --format json). #{UNPAIRED_RUN_HINT}#{in_2_0}"
        return
      end

      # No positive unpaired count, and at least one count failed: mutants may
      # still exist, so do not call the run empty. Name every unpaired source;
      # say how many of those counts are unavailable.
      unknown = unpaired.count { |_file, count| count.nil? }
      if unknown.positive?
        total = unpaired.size
        sources = total == 1 ? "1 source has" : "#{total} sources have"
        unavailable = unknown == 1 ? "1 of them" : "#{unknown} of them"
        warn "mutineer: no mutant ran. #{sources} no paired test; the mutant count is unavailable for " \
             "#{unavailable} (unpaired_sources[] in --format json). #{UNPAIRED_RUN_HINT}#{in_2_0}"
        return
      end

      # Mutants existed before --since narrowed them: the changes held none.
      if config.since && extras[:unscoped_mutants].to_i.positive?
        warn "mutineer: nothing to test in the changes since #{config.since}"
      elsif !config.allow_empty
        declined = extras.fetch(:declined, {}).values.sum
        methods = extras.fetch(:subjects, 0)
        causes = []
        if declined.positive?
          causes << "#{declined} #{declined == 1 ? 'candidate was' : 'candidates were'} declined " \
                    "(--dry-run shows the count per operator)."
        end
        # Name the methods the operators passed over (#386), so an empty run on
        # real code points at the operator set, not at the paths.
        if methods.positive?
          found = if methods == 1
                    "1 method was found, and the selected operators made no mutant in it"
                  else
                    "#{methods} methods were found, and the selected operators made no mutant in any of them"
                  end
          causes << "#{found} (--list-operators shows the others)."
        end
        causes << "Check that the sources contain code the operators mutate." if causes.empty?
        cause = causes.join(" ")
        warn "mutineer: no mutants were generated. #{cause} The run exits 0, and #{BECOMES_ERROR_IN_2_0}. " \
             "Pass --allow-empty (or allow_empty: true) if an empty run is expected."
      end
    end

    # The tier-2 operators not in the active set, as a one-line hint (or nil when
    # they are all already enabled). `active` nil means the default (Tier-1) set.
    #
    # @param active [Array<String>, nil] active operator names.
    # @return [String, nil] hint text or nil.
    def self.tier2_hint(active)
      active ||= MutatorRegistry::DEFAULT_NAMES
      unused = MutatorRegistry::TIER2_NAMES - active
      return if unused.empty?

      "#{unused.size} tier-2 operators available (#{unused.join(', ')}) — " \
        "enable with --operators <list>."
    end

    # Warns once when the loaded .mutineer.yml sits outside the run directory
    # (#126). Mutant ids hash each file's path relative to the run directory,
    # but the config is found by walking up, so a run from a subdirectory loads
    # the same ignore list while its ids no longer match. A config in the home
    # directory is a personal default, not a project root, so it never warns.
    #
    # @param file_path [String] the .mutineer.yml that was loaded.
    # @param project_root [String] the run directory ids are relative to.
    # @return [void]
    def self.warn_config_root_mismatch(file_path, project_root)
      config_dir = ProjectPath.root_real(File.dirname(file_path))
      return if config_dir == ProjectPath.root_real(project_root)
      return if config_dir == ProjectPath.root_real(Dir.home)

      warn "[mutineer] loaded #{file_path}, but mutant ids are relative to the run directory " \
           "#{project_root}, not to #{config_dir}. Ignore ids and baselines written from " \
           "#{config_dir} will not match this run. Run mutineer from #{config_dir}."
    end

    # `ignore:` ids that match no mutant in this run's sources and operators.
    # The set is the new ids and old-format ids from {JobPlan.collect_jobs}
    # (`id_map` and `dropped_id_map`), including sources pairing skipped
    # ({JobPlan.unpaired_counts}), so a dropped repeat of an edit counts as
    # matched (#275) and an old-format id that still matches is not listed
    # (the legacy warning names it). Matching happens before `--since` narrows
    # the jobs, so an entry for a mutant outside the diff is not listed.
    # `--only` returns an empty list: methods are narrowed before matching, so
    # a miss there would not mean the entry is stale. File order, each id once.
    #
    # @param config [Mutineer::Config] run configuration.
    # @param extras [Hash] the {JobPlan.collect_jobs} extras (`:id_map`,
    #   `:dropped_id_map`).
    # @return [Array<String>] unmatched ids.
    def self.unmatched_ignore_ids(config, extras)
      return [] if config.only

      known = {}
      [extras[:id_map], extras[:dropped_id_map]].each do |map|
        map&.each do |new_id, old_id|
          known[new_id] = true
          known[old_id] = true
        end
      end
      seen = {}
      Array(config.ignore).each_with_object([]) do |id, out|
        next if known[id] || seen[id]

        seen[id] = true
        out << id
      end
    end

    # Old-format ignore matches from the paired run plus sources pairing
    # skipped. Arrays are copied, so the paired extras stay unchanged.
    #
    # @param paired [Hash{String => Array}] old id => hits from the paired run.
    # @param unpaired [Hash{String => Array}] the same from unpaired sources.
    # @return [Hash{String => Array}]
    def self.merged_legacy_matches(paired, unpaired)
      merged = paired.to_h { |old, hits| [old, hits.dup] }
      unpaired.each do |old, hits|
        (merged[old] ||= []).concat(hits)
      end
      merged
    end

    # Warns when a reload left a class with more callbacks than it had (#479):
    # one header that counts each class once, then one line for each class and
    # file, so a class logged from two files has two lines. Reload keeps both copies of a
    # callback when it cannot tell which old one a new one repeats, so the
    # class runs it twice and a test that counts runs can kill falsely. Report
    # only: no verdict, score or exit code changes, and `--format json` lists
    # the same rows in `summary.callback_growth` (#505). Names and paths are
    # escaped, so a control character cannot reach the terminal.
    #
    # @param rows [Array<Array(String, String)>] each class name and its file,
    #   from {JobPlan.callback_growth_rows}.
    # @return [void]
    def self.warn_callback_growth(rows)
      return if rows.empty?

      count = rows.map(&:first).uniq.size # one class can be logged from two files
      noun = count == 1 ? "class runs" : "classes run"
      warn "[mutineer] after a reload, #{count} #{noun} a callback more than once (#479). " \
           "A test that counts callback runs or errors can then kill mutants falsely. " \
           "This warning does not change the score or the exit code. To check those kills, " \
           "run the file with --no-daemon --strategy redefine, or with --test-command."
      rows.each { |name, file| warn "[mutineer]   #{name.inspect[1...-1]} (#{file.inspect[1...-1]})" }
    end

    # Warns once per `ignore:` entry that matched no mutant (#377). The text
    # says the list covers only this run, so a run of some files does not
    # claim an entry is stale in the rest of the project. The exit code does
    # not change. `--only` passes an empty list ({unmatched_ignore_ids}).
    #
    # @param ids [Array<String>] unmatched ids, in file order.
    # @return [void]
    def self.warn_unmatched_ignores(ids)
      ids.each do |id|
        warn "[mutineer] ignore entry #{id} matched no mutant in this run's sources and operators. " \
             "If those cover its code, the entry is stale: remove it."
      end
    end

    # Warns once per old-format `ignore:` entry (#126), naming each new id it
    # matched with that mutant's file and subject. mutineer cannot tell a full
    # run from a narrowed one, so the text always says the list covers only this
    # run's mutants. An entry that matched more than one distinct mutant (in
    # other files, or same-named methods in one file) over-matched: the old id
    # could not tell them apart, so replacing it with every new id would keep
    # suppressing the mutants it hid by accident.
    #
    # @param matches [Hash{String => Array<Hash{Symbol => String}>}] old-format
    #   entry => one `{id:, file:, subject:}` hash per matched mutant.
    # @return [void]
    def self.warn_legacy_ignore_matches(matches)
      matches.each do |old, hits|
        listed = hits.map { |h| "#{h[:id]} (#{h[:file]}, #{h[:subject]})" }.join(", ")
        advice = if hits.map { |h| h[:id] }.uniq.size > 1
                   "#{old} over-matched: the old format could not tell these mutants apart. " \
                     "Replace #{old} and keep only the ids for the mutant you meant to ignore, not all of them."
                 else
                   "Replace #{old} with the new ids in your ignore list."
                 end
        warn "[mutineer] ignore entry #{old} uses the old id format, which did not include the " \
             "file path. It matched these new ids: #{listed}. This list covers only mutants in " \
             "this run's sources and operators; a run over every source gives the complete " \
             "replacement. #{advice} To update the file, run `mutineer migrate`. " \
             "#{BECOMES_ERROR_IN_2_0}."
      end
    end

    # Warns once that the --baseline file stores old-format ids (#126), so the
    # diff fell back to matching on them. Called only when a survivor matched
    # through an old id alone.
    #
    # @return [void]
    def self.warn_legacy_baseline
      warn "[mutineer] the baseline uses the old id format, which did not include the file " \
           "path, so survivors were matched on their old ids and files. Please generate a new " \
           "baseline with `--format json`, but only after every gate that reads it runs this " \
           "mutineer version or later. #{BECOMES_ERROR_IN_2_0}."
    end

    # Runs dry-run mode. Reuses JobPlan.collect_jobs (+ scope_since) so the
    # candidate list cannot drift from a real run's job selection. `--format
    # json` emits the lean candidate list (#362); other formats keep the human
    # listing.
    #
    # @param config [Mutineer::Config] run configuration.
    # @return [void]
    def self.dry_run(config)
      operator_classes = MutatorRegistry.resolve(config.operators || MutatorRegistry::DEFAULT_NAMES)
      jobs, ignored_results, source_map, extras = JobPlan.collect_jobs(config, operator_classes)
      warn_legacy_ignore_matches(extras[:legacy_ignore_matches])
      unmatched_ignores = unmatched_ignore_ids(config, extras)
      warn_unmatched_ignores(unmatched_ignores)
      # Narrow jobs and ignored the same way a real run does, so the summary
      # matches the printed list.
      jobs, ignored_results, = JobPlan.scope_since(jobs, ignored_results, source_map, config, extras: extras)
      ignored = ignored_results.size
      # One valid? pass for both formats: Mutation#valid? re-parses the whole file.
      valid, invalid = jobs.partition do |subject, mutation, _id|
        mutation.valid?(source_map[subject.file])
      end
      skipped = invalid.size

      # Copies of the mutants this dry run accounts for: the valid candidates
      # it lists, and the ignored mutants a finished run lists. A candidate
      # that does not re-parse is skipped and has no row, so its repeats are
      # left out, as in a finished report (#374).
      copies = Reporter.copies_for(extras[:copies], valid.map(&:last) + ignored_results.map(&:id))
      dropped = Reporter.dropped_count_for(copies)
      if config.format == "json"
        rendered = Reporter.dry_run_json(valid, source_map, declined: extras[:declined] || {},
                                         skipped_invalid: skipped, ignored: ignored,
                                         unmatched_ignores: unmatched_ignores, copies: copies)
        if config.output
          abs = File.expand_path(config.output)
          File.write(abs, rendered)
          warn "Report written to #{abs}"
        else
          print rendered
        end
        exit 0
      end

      per_operator = Hash.new(0)
      valid.each do |subject, mutation, _id|
        source = source_map[subject.file]
        line = Parser.line_at(source, mutation.start_offset)
        per_operator[mutation.operator] += 1
        original = source.byteslice(mutation.start_offset...mutation.end_offset)
        puts "[#{mutation.operator}] #{subject.qualified_name}  " \
             "#{subject.file}:#{line}  `#{original}` -> `#{mutation.replacement}`"
      end

      # One line per method with no mutants, only with --verbose: on a Rails app
      # they can be most methods (#386). No brackets, so `^\[` still counts mutations.
      unmutated = extras[:unmutated_subjects]
      if config.verbose
        unmutated.each { |entry| puts "no mutants: #{entry[:subject]}  #{entry[:file]}:#{entry[:line]}" }
      end

      total = per_operator.values.sum
      breakdown = per_operator.map { |op, n| "#{op}: #{n}" }.join(", ")
      summary = breakdown.empty? ? "" : "#{breakdown} — "
      puts "#{summary}#{total} mutations (dry run, not executed); " \
           "#{skipped} skipped (invalid); #{ignored} ignored (suppressed); " \
           "#{dropped} dropped (repeats of a kept mutant); " \
           "#{declined_summary(extras[:declined], since: config.since)}; " \
           "#{dry_run_unpaired_clause(config, jobs)}; " \
           "#{unmutated_summary(unmutated.size, extras[:subjects], since: config.since)}"
      exit 0
    end

    # The dry-run unpaired clause. A run with tests, or with no unpaired
    # source, prints `0 unpaired`. A run with no tests counts jobs in the
    # unpaired sources. It does not drop those sources from the list above.
    #
    # @api private
    # @param config [Mutineer::Config] run configuration.
    # @param jobs [Array] scheduled jobs after `--since`.
    # @return [String] the clause, without a leading semicolon.
    def self.dry_run_unpaired_clause(config, jobs)
      return "0 unpaired" unless config.tests.empty?

      _paired, unpaired = convention_pairs(config)
      return "0 unpaired" if unpaired.empty?

      root = config.project_root
      unpaired_abs = unpaired.map { |file| File.expand_path(file, root) }
      count = jobs.count do |subject,|
        unpaired_abs.include?(File.expand_path(subject.file, root))
      end
      noun = unpaired.size == 1 ? "source has" : "sources have"
      "#{count} unpaired (#{unpaired.size} #{noun} no paired test; a run without --test skips them)"
    end

    # Prints one stderr line per source whose mutant count failed.
    # The report still lists that source with no count. The run continues.
    #
    # @api private
    # @param failures [Array<Hash>] `{file:, error:}` rows from {JobPlan.unpaired_counts}.
    # @return [void]
    def self.warn_unpaired_count_failures(failures)
      failures.each do |failure|
        warn Redaction.text(
          "[mutineer] could not count the mutants in #{failure[:file]} (#{failure[:error]}). " \
          "The report lists it with no count.",
          env: ENV
        )
      end
    end

    # Formats the dry run's count of methods with no mutants (#386). Under
    # `--since` the count is already narrowed to methods whose def intersects
    # the diff (#420).
    #
    # @param unmutated [Integer] methods the selected operators did not mutate.
    # @param subjects [Integer] methods discovered (in scope).
    # @param since [String, nil] unused; kept for call-site symmetry with {declined_summary}.
    # @return [String] e.g. `no mutants in 1 of 2 methods`.
    def self.unmutated_summary(unmutated, subjects, since:) # rubocop:disable Lint/UnusedMethodArgument
      "no mutants in #{unmutated} of #{subjects} methods"
    end

    # Formats the dry run's declined count: the total, then each operator's
    # count when the total is above zero. `--since` does not narrow the count,
    # so under `--since` the text says so.
    #
    # @param declined [Hash{String => Integer}] operator name => declined count.
    # @param since [String, nil] the `--since` ref, when set.
    # @return [String] e.g. `2 declined (range: 2)`.
    def self.declined_summary(declined, since:)
      total = declined.values.sum
      text = "#{total} declined"
      text += " in the scanned files (not narrowed by --since)" if since
      return text if total.zero?

      "#{text} (#{declined.map { |op, n| "#{op}: #{n}" }.join(', ')})"
    end
  end
end
