# frozen_string_literal: true

require "did_you_mean"
require "etc"
require "yaml"
require_relative "fs_path"

module Mutineer
  # A "did you mean" hint for a misspelled name, using the stdlib spell
  # checker that Ruby itself uses for NameError.
  #
  # @param word [String] the name the user wrote.
  # @param candidates [Array<String>] the names that are valid here.
  # @return [String] ` (did you mean "x"?)` for the closest candidate, or "" when none is close.
  def self.did_you_mean(word, candidates)
    match = DidYouMean::SpellChecker.new(dictionary: candidates).correct(word.to_s).first
    match ? " (did you mean #{match.inspect}?)" : ""
  end

  # Raised by the config layer instead of calling exit/abort. A data class must
  # never kill the host process. The CLI rescues this and maps it to exit 2.
  class ConfigError < StandardError; end

  # One row of the option schema: how a Config field is parsed and where the
  # user can set it. `yaml_key` is nil for CLI-only options; `flag` is nil for
  # YAML-only ones. `values`/`aliases` apply to the :enum type.
  #
  # @api private
  ConfigOption = Struct.new(:field, :type, :yaml_key, :flag, :values, :aliases, keyword_init: true)

  # Deprecated internal strategy names, mapped to their canonical equivalents.
  STRATEGY_ALIASES = { "7a" => "reload", "7b" => "redefine" }.freeze

  # The option schema. Config.parse is the only place that turns a raw value
  # (a CLI string or a YAML scalar) into a typed one, so a value is checked once,
  # at the boundary, whichever layer wrote it. Row order fixes the order of
  # KNOWN_KEYS in warnings.
  #
  # @api private
  CONFIG_OPTIONS = [
    ConfigOption.new(field: :operators, type: :string_list, yaml_key: "operators", flag: "--operators"),
    ConfigOption.new(field: :jobs, type: :positive_int, yaml_key: "jobs", flag: "--jobs"),
    ConfigOption.new(field: :threshold, type: :percent, yaml_key: "threshold", flag: "--threshold"),
    ConfigOption.new(field: :only, type: :string, yaml_key: "only", flag: "--only"),
    ConfigOption.new(field: :require_paths, type: :string_list, yaml_key: "require"),
    ConfigOption.new(field: :boot, type: :string, yaml_key: "boot", flag: "--boot"),
    ConfigOption.new(field: :rails, type: :bool, yaml_key: "rails", flag: "--rails"),
    ConfigOption.new(field: :since, type: :since, yaml_key: "since", flag: "--since"),
    ConfigOption.new(field: :framework, type: :enum, yaml_key: "framework", flag: "--framework",
                     values: %w[minitest rspec]),
    ConfigOption.new(field: :verbose, type: :bool, yaml_key: "verbose", flag: "--verbose"),
    ConfigOption.new(field: :ignore, type: :ignore_list, yaml_key: "ignore"),
    ConfigOption.new(field: :baseline, type: :string, yaml_key: "baseline", flag: "--baseline"),
    ConfigOption.new(field: :fail_fast, type: :bool, yaml_key: "fail_fast", flag: "--fail-fast"),
    ConfigOption.new(field: :matrix, type: :bool, yaml_key: "matrix", flag: "--matrix"),
    ConfigOption.new(field: :test_command, type: :string, yaml_key: "test_command", flag: "--test-command"),
    ConfigOption.new(field: :daemon, type: :bool, yaml_key: "daemon", flag: "--daemon"),
    ConfigOption.new(field: :timeout, type: :positive_int, yaml_key: "timeout", flag: "--timeout"),
    ConfigOption.new(field: :capture_timeout, type: :positive_int, yaml_key: "capture_timeout",
                     flag: "--capture-timeout"),
    ConfigOption.new(field: :cache_dir, type: :string, yaml_key: "cache_dir", flag: "--cache-dir"),
    # Directories put on $LOAD_PATH before the boot file, the sources and the
    # tests, in-process and in the daemon (#491). `-I` is its short flag.
    ConfigOption.new(field: :extra_load_paths, type: :string_list, yaml_key: "load_path", flag: "--load-path"),
    ConfigOption.new(field: :allow_empty, type: :bool, yaml_key: "allow_empty", flag: "--allow-empty"),
    ConfigOption.new(field: :since_paired_tests, type: :bool, yaml_key: "since_paired_tests",
                     flag: "--since-paired-tests"),
    ConfigOption.new(field: :shared_databases, type: :string_list, yaml_key: "shared_databases"),
    # YAML-only: pairs source patterns with extra test patterns for pairing (#382).
    ConfigOption.new(field: :test_map, type: :test_map, yaml_key: "tests"),
    ConfigOption.new(field: :coverage_from, type: :string, flag: "--coverage-from"),
    ConfigOption.new(field: :format, type: :enum, flag: "--format", values: %w[human json html]),
    ConfigOption.new(field: :strategy, type: :enum, flag: "--strategy", values: %w[reload redefine full_reload],
                     aliases: STRATEGY_ALIASES),
    ConfigOption.new(field: :output, type: :string, flag: "--output"),
    ConfigOption.new(field: :baseline_epsilon, type: :nonneg_float, flag: "--baseline-epsilon"),
    ConfigOption.new(field: :dry_run, type: :bool, flag: "--dry-run"),
    # Flag only: build and save the coverage map, run no mutant (#739).
    ConfigOption.new(field: :capture_only, type: :bool, flag: "--capture-only")
  ].freeze

  # Plain run configuration, populated by the CLI (or directly by the
  # integration test). `operators` nil means "all default operators";
  # `threshold` 0.0 means the CI gate is off (spec §10).
  #
  # Also holds: jobs (parallel workers), format (human|json), output (report
  # file), strategy (reload|redefine), require_paths (extra files to load).
  # Config loading and the CLI > file > default precedence merge live here; each
  # layer holds only the keys the user wrote, and Config#explicit? reports them.
  #
  # `matrix` (--matrix) runs every covering test for each mutant and reports
  # which tests kill it (see KillMatrix); it never changes a verdict.
  #
  # `shared_databases` (file only) names test database configs that parallel
  # `--daemon` workers may share; see DaemonBackend.worker_count_for.
  #
  # `test_map` (file key `tests`, no flag) holds checked source→test pattern
  # entries that pairing adds to a source's paired tests (#382). Distinct from
  # `:tests`, the CLI `--test` file list.
  #
  # Boot mode adds: boot (a file to require ONCE in the parent so the app env,
  # e.g. Rails, is booted before forking; sources are then NOT manually required)
  # and rails (sugar: defaults boot to config/environment, and turns the daemon
  # on for Minitest unless the run must stay in-process; see
  # {Config.apply_rails_defaults!}).
  #
  # `extra_load_paths` (file key `load_path`, flag `--load-path` or `-I`) holds
  # the directories the user puts on $LOAD_PATH (#491); see
  # JobPlan.extra_load_dirs. Distinct from `load_paths`, which is code only:
  # the `lib` a run without a boot file puts first, as `rake test` does.
  #
  # `unpaired_sources` is code only. Pairing stores each source it skips
  # because no conventional test exists. An explicit test list leaves it empty.
  # There is no flag and no config-file key.
  #
  # `tests_by_source` is code only, as `unpaired_sources` is. Pairing stores
  # each paired source with its tests (convention tests, then `tests:` map
  # tests). An explicit test list leaves it empty.
  #
  # `since_paired_tests` narrows the test list of an in-process or `--daemon`
  # run under `--since` to the tests paired with the sources that have a
  # mutant on a changed line ({JobPlan.since_tests}, #496). `nil` means not
  # set: the run then narrows unless `--threshold` is set
  # ({JobPlan.since_paired_tests?}, #553).
  Config = Struct.new(
    :sources, :tests, :operators, :threshold, :only, :dry_run, :capture_only,
    :cache_dir, :project_root, :load_paths,
    :jobs, :format, :output, :strategy, :require_paths,
    :boot, :rails, :since, :framework, :verbose, :ignore, :ignore_reasons,
    # :daemon is user-facing (--daemon flag + KNOWN_KEYS + boolean coerce).
    # :daemon_timeout stays programmatic (set by tests/Runner; no flag yet).
    # :unpaired_sources stays programmatic (set by pairing; no flag yet).
    :baseline, :baseline_epsilon, :fail_fast, :test_command,
    :daemon, :daemon_timeout, :timeout, :capture_timeout, :matrix, :allow_empty, :coverage_from,
    :shared_databases, :unpaired_sources, :tests_by_source, :test_map, :since_paired_tests, :extra_load_paths,
    keyword_init: true
  ) do
    # Config file name.
    CONFIG_FILE = ".mutineer.yml"
    # Keys accepted in .mutineer.yml, derived from the schema. `require` maps to
    # :require_paths; `tests` maps to :test_map (not the CLI :tests field).
    KNOWN_KEYS = CONFIG_OPTIONS.filter_map(&:yaml_key).freeze

    # @param explicit [Array<Symbol>] fields the user wrote (CLI or file). Derived
    #   values fill only the others; a programmatic Config.new writes none.
    # @param from_file [Array<Symbol>] the explicit fields whose value came from
    #   the config file (the command line did not override them).
    def initialize(explicit: [], from_file: [], **kwargs)
      super(**kwargs)
      @explicit = explicit.to_a.dup.freeze
      @from_file = from_file.to_a.dup.freeze
      self.sources       ||= []
      self.tests         ||= []
      self.threshold     ||= 0.0
      self.dry_run       ||= false
      self.capture_only  ||= false
      self.cache_dir     ||= ".mutineer"
      self.project_root = FsPath.read(project_root || Dir.pwd)
      self.load_paths    ||= ["lib"]
      self.jobs          ||= Etc.nprocessors
      self.format        ||= "human"
      self.strategy      ||= "reload"
      self.require_paths ||= []
      self.rails         = false if rails.nil?
      self.verbose       = false if verbose.nil?
      self.ignore        ||= []
      self.ignore_reasons ||= {}
      self.baseline_epsilon ||= 0.0
      self.fail_fast     = false if fail_fast.nil?
      self.daemon        = false if daemon.nil?
      self.matrix        = false if matrix.nil?
      self.allow_empty   = false if allow_empty.nil?
      self.shared_databases ||= []
      self.unpaired_sources ||= []
      self.tests_by_source ||= {}
      self.test_map      ||= []
      self.extra_load_paths ||= []
    end

    # True when {Config.apply_rails_defaults!} turned the daemon on for a
    # `--rails` run whose user wrote no `daemon` value. A written `--daemon`
    # or `daemon: true`, and a programmatic `Config.new(daemon: true)`, stay
    # false. This mark is the one value tracked by hand (see {.resolve}): a
    # programmatic config writes no explicit keys, so `!explicit?(:daemon)`
    # cannot tell "the default" from a daemon set in code. `dup` copies it.
    #
    # @return [Boolean]
    def daemon_by_default?
      @daemon_by_default == true
    end

    # True when this run reloads the Rails app for each mutant.
    #
    # @return [Boolean]
    def full_reload?
      strategy == "full_reload"
    end

    # Refuse `full_reload` outside the daemon, and for a framework other than
    # Minitest. The CLI and {Runner.execute} both call this: a dry run
    # does not reach the runner, and a library call does not reach the CLI.
    #
    # @return [void]
    # @raise [Mutineer::ConfigError] when `full_reload` has no daemon, or the
    #   framework is not Minitest.
    def check_full_reload!
      return unless full_reload?
      # Framework before daemon: an RSpec run has no daemon by default, and
      # naming --daemon would not make it valid.
      unless framework.nil? || framework == "minitest"
        raise ConfigError, "--strategy full_reload supports only --framework minitest; use --strategy reload for RSpec"
      end
      return if daemon

      raise ConfigError, "--strategy full_reload needs --daemon (it reloads the app in each daemon fork)"
    end

    # Turn the default daemon on: the `reload` strategy unless the user wrote
    # one, and the jobs value that {#use_in_process!} set aside, if any.
    #
    # @return [void]
    def use_default_daemon!
      @daemon_by_default = true
      self.daemon = true
      self.strategy = "reload" unless explicit?(:strategy)
      return unless @jobs_before_in_process

      self.jobs = @jobs_before_in_process
      @jobs_before_in_process = nil
    end

    # Keep a `--rails` run in-process: no daemon, `redefine` unless the user
    # wrote a strategy, and one worker (the workers would share the app's one
    # test database). The jobs value is kept for {#jobs_before_in_process}.
    #
    # @return [void]
    def use_in_process!
      @daemon_by_default = false
      self.daemon = false
      self.strategy = "redefine" unless explicit?(:strategy)
      @jobs_before_in_process ||= jobs
      self.jobs = 1
    end

    # The jobs value before {#use_in_process!} set it to 1, for the warning
    # that a written `--jobs N` has no effect. nil when the run was never set
    # in-process.
    #
    # @return [Integer, nil]
    def jobs_before_in_process
      @jobs_before_in_process
    end

    # True when the user wrote `key`, on the command line or in the config
    # file, whatever the value (`false` and `nil` count). The answer comes from
    # which keys the layers held, so a new option needs no bookkeeping to be
    # covered.
    #
    # @param key [Symbol] Config field name.
    # @return [Boolean]
    def explicit?(key)
      @explicit.include?(key)
    end

    # Where the user set `key`, for messages: the config-file key (as
    # `name in .mutineer.yml`) when its value came from the file, else the
    # command-line flag.
    #
    # @param key [Symbol] Config field name (a row of the option schema).
    # @return [String] e.g. `"--fail-fast"` or `"fail_fast in .mutineer.yml"`.
    def origin(key)
      opt = CONFIG_OPTIONS.find { |o| o.field == key } or raise ArgumentError, "unknown option #{key.inspect}"
      @from_file.include?(key) && opt.yaml_key ? "#{opt.yaml_key} in #{CONFIG_FILE}" : (opt.flag || opt.yaml_key)
    end

    # Refuse the class-body macro operators on a backend that cannot place a
    # class-body edit (#397). `--test-command` and `--daemon --strategy
    # full_reload` each load the edited file in a process that builds the class
    # once. This passes on {#full_reload?} alone, so {#check_full_reload!} still
    # gives its own message when that strategy has no daemon. No flag turns a
    # file's `rails:` off for one run, so the text says to drop that key (#660).
    # `strategy` has no config-file key.
    #
    # @return [void]
    # @raise [Mutineer::ConfigError] when `operators` names a macro operator
    #   and neither `test_command` nor `full_reload` is set.
    def check_macro_operators!
      return if test_command || full_reload?
      return unless (operators || MutatorRegistry::DEFAULT_NAMES).any? { |name| MutatorRegistry.macro?(name) }

      raise ConfigError,
            "the operators macro_removal and macro_option_removal need --test-command, " \
            "or --daemon with --strategy full_reload. They change a class body. " \
            "--strategy reload loads the file again over the class that exists, so a removed macro stays in effect. " \
            "--strategy redefine loads one method only, so it cannot load a class-body edit. " \
            "For the daemon, add --daemon --strategy full_reload on the command line " \
            "(Minitest only; strategy has no #{CONFIG_FILE} key). " \
            "Or use --test-command \"bin/rails test %{files}\" or \"bundle exec rspec %{files}\" " \
            "(without --rails, --boot or --daemon, and with no rails: or boot: key in #{CONFIG_FILE}). " \
            "Or remove both names from #{origin(:operators)}. " \
            "See docs/rails-setup.md, \"Class-body macros\"."
    end

    # Walk from `start` toward `home`, returning the first .mutineer.yml path found
    # or nil. Checks `home` itself, then stops; if `start` is above `home`
    # (e.g. /tmp), the walk continues to the filesystem root. Pure discovery;
    # reads no file content.
    def self.find_file(start = Dir.pwd, home = File.expand_path("~"))
      dir = File.expand_path(start)
      loop do
        candidate = File.join(dir, CONFIG_FILE)
        return candidate if File.file?(candidate)
        break if dir == home

        parent = File.dirname(dir)
        break if parent == dir # filesystem root

        dir = parent
      end
      nil
    end

    # Parse a .mutineer.yml into a symbol-keyed hash of recognized keys. In
    # 2.0 the file is strict: an unknown key, an unknown operator name, a bad
    # `ignore:` value or entry, and a file that is not a YAML mapping each
    # raise ConfigError (exit 2). An empty file is `{}`. Pass
    # +defer_operators: true+ only when the command line replaces that list:
    # an unknown or blank file list then warns and does not block
    # +--operators+. Any YAML error (a syntax error, an unquoted date, an
    # alias) and a file that cannot be read raise ConfigError: never a silent
    # fallback to defaults, and never an exit from the lib layer.
    #
    # @param path [String] config file path.
    # @param defer_operators [Boolean] keep an empty operator list for a CLI override.
    # @return [Hash{Symbol => Object}]
    # @raise [Mutineer::ConfigError] for any of the mistakes above.
    def self.from_file(path, defer_operators: false)
      raw = YAML.safe_load(File.read(path))
      raw = {} if raw.nil? # an empty file
      name = File.basename(path)
      raise ConfigError, "#{name}: expected a YAML mapping of keys to values" unless raw.is_a?(Hash)

      out = {}
      raw.each do |key, value|
        ks = key.to_s
        unless KNOWN_KEYS.include?(ks)
          raise ConfigError, "#{name}: unknown config key #{ks.inspect}#{Mutineer.did_you_mean(ks, KNOWN_KEYS)} " \
                             "(known: #{KNOWN_KEYS.join(', ')})"
        end
        field = field_for(ks)
        parsed = parse(field, value, file: name, defer_operators: defer_operators)
        if field == :ignore
          out[:ignore] = parsed.fetch(:ids)
          out[:ignore_reasons] = parsed.fetch(:reasons)
          next
        end
        if field == :operators
          # Strict mode raises on an unknown name, and parse rejects a blank list.
          parsed = filter_operators(parsed, name, strict: !defer_operators)
        end
        out[field] = parsed
      end
      out
    rescue Psych::Exception => e
      # Any YAML error (syntax, an unquoted date, an alias) is a config
      # mistake: exit 2, never the last-resort exit 3.
      raise ConfigError, "#{File.basename(path)} parse error: #{e.message}"
    rescue SystemCallError => e
      raise ConfigError, "#{File.basename(path)} cannot be read: #{e.message}"
    end

    # Merges the two user layers, CLI over file, then derives what neither wrote.
    # A layer is a Hash of only the keys the user set, so precedence is `merge`
    # and "did the user write this" is whether the key exists. Nothing tracks
    # provenance by hand, and `false`/`nil` are ordinary values. The one
    # exception is {#daemon_by_default?}: a programmatic config writes no keys,
    # so only a mark can say that {.apply_rails_defaults!} chose the daemon.
    #
    # @param cli_opts [Hash{Symbol => Object}] parsed command-line fields.
    # @param file_hash [Hash{Symbol => Object}] parsed .mutineer.yml fields.
    # @return [Mutineer::Config]
    def self.resolve(cli_opts, file_hash)
      user = file_hash.merge(cli_opts)
      config = new(**user, explicit: user.keys, from_file: file_hash.keys - cli_opts.keys)

      # Auto-detect the framework only when the user wrote none: a value from
      # either layer is already on config.framework and always wins. Default
      # minitest unless the test files clearly look RSpec.
      config.framework ||= detect_framework(config.tests)
      apply_rails_defaults!(config)
      config
    end

    # `--rails` sugar: boot `config/environment`, and pick the path. A Minitest
    # run uses the daemon, `reload`, and the jobs value (one worker per
    # processor by default). A run that {.rails_in_process_field} names stays
    # in-process: `redefine` unless a strategy is written, and one worker,
    # because the workers would share the app's one test database. A written
    # `--daemon` derives nothing.
    #
    # It prints nothing; the CLI warns once, after its last call. {.resolve}
    # calls it, and CLI.validate! calls it again after test pairing, which can
    # change the framework. The second call can change the path both ways.
    #
    # @param config [Mutineer::Config] the resolved config.
    # @return [void]
    def self.apply_rails_defaults!(config)
      return unless config.rails

      config.boot ||= "config/environment"
      return if config.explicit?(:daemon) && config.daemon # a written --daemon: nothing is derived

      rails_in_process_field(config) ? config.use_in_process! : config.use_default_daemon!
    end

    # The setting that keeps a `--rails` run in-process, or nil when the
    # default daemon applies. In this order: a written `daemon: false`
    # (`--no-daemon`), RSpec tests (a written `--daemon` runs them on the
    # daemon), `--matrix` and `--coverage-from` (both work
    # in-process only), a written `--strategy redefine` (the daemon runs
    # `reload` or `full_reload`), and `--dry-run` (it runs no tests). A dry
    # run with `--strategy full_reload` still takes the default daemon so
    # {#check_full_reload!} matches a real run. `--fail-fast` is not here:
    # the daemon runs it with one worker. A written `--daemon` or
    # `daemon: true` returns before this method runs ({.apply_rails_defaults!}),
    # so it wins over a written `--strategy redefine`.
    #
    # @param config [Mutineer::Config]
    # @return [Symbol, nil] :daemon, :framework, :matrix, :coverage_from, :strategy, :dry_run or nil.
    def self.rails_in_process_field(config)
      return :daemon if config.explicit?(:daemon) && !config.daemon
      return :framework unless config.framework == "minitest"
      return :matrix if config.matrix
      return :coverage_from if config.coverage_from
      return :strategy if config.explicit?(:strategy) && config.strategy == "redefine"
      # A dry run with full_reload must keep the default daemon path: otherwise
      # check_full_reload! exits 2 while the same command without --dry-run is valid.
      return :dry_run if config.dry_run && !config.full_reload?

      nil
    end

    # Pick rspec when a MAJORITY of the given test files end with _spec.rb;
    # otherwise minitest. Empty/ambiguous -> minitest (the safe default).
    #
    # @param tests [Array<String>] test file paths.
    # @return [String] `"rspec"` or `"minitest"`.
    def self.detect_framework(tests)
      tests = Array(tests)
      specs = tests.count { |t| t.to_s.end_with?("_spec.rb") }
      specs > tests.length / 2.0 ? "rspec" : "minitest"
    end

    # Maps a config key to its Struct field. Reads the schema row so YAML keys
    # that differ from the field (`require` → :require_paths, `tests` →
    # :test_map) stay correct without a hand-maintained alias list.
    #
    # @param known_key [String] config key.
    # @return [Symbol] struct field name.
    def self.field_for(known_key)
      CONFIG_OPTIONS.find { |o| o.yaml_key == known_key }&.field || known_key.to_sym
    end

    # Parses one raw value into the typed value for `field`. A value that does
    # not fit its type raises ConfigError naming where it came from, so the CLI
    # and .mutineer.yml report the same mistake in the same way. `nil` and
    # `false` are valid results for some fields (`since: false` means "no scoping").
    #
    # @param field [Symbol] Config field name (a row of the option schema).
    # @param value [Object] raw CLI string or YAML value.
    # @param file [String, nil] config file name when the value came from it;
    #   nil when it came from the command line.
    # @param defer_operators [Boolean] when true, a blank operator list is
    #   returned instead of raising, so +--operators+ can replace it. The flag
    #   itself still rejects a blank list.
    # @return [Object] the typed value.
    # @raise [Mutineer::ConfigError] when the value does not fit the field's type.
    def self.parse(field, value, file: nil, defer_operators: false)
      opt = CONFIG_OPTIONS.find { |o| o.field == field } or raise ArgumentError, "unknown option #{field.inspect}"
      origin = file ? "#{file}: #{opt.yaml_key}" : opt.flag
      got = "(got: #{value.inspect})"
      case opt.type
      when :positive_int
        n = value.is_a?(Integer) ? value : (value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/))
        raise ConfigError, "#{origin} must be a positive integer, digits only #{got}" if n.nil? || n < 1

        n
      when :percent
        f = finite_float(value)
        raise ConfigError, "#{origin} must be a number between 0 and 100 #{got}" unless f && (0.0..100.0).cover?(f)

        f
      when :nonneg_float
        f = finite_float(value)
        raise ConfigError, "#{origin} must be a finite number, 0 or greater #{got}" unless f && f >= 0.0

        f
      when :bool
        return value if [true, false].include?(value)
        return value == "true" if %w[true false].include?(value)

        raise ConfigError, "#{origin} must be true or false #{got}"
      when :enum
        name = opt.aliases&.fetch(value, nil) || value
        return name if opt.values.include?(name)

        prefix = file ? "#{file}: " : ""
        raise ConfigError, "#{prefix}unknown #{field} #{value.to_s.inspect}. Expected: #{opt.values.join(', ')}"
      when :ignore_list
        parse_ignore_list(value, file)
      when :test_map
        parse_test_map(value, file)
      when :string_list
        check_load_path_shape!(value, origin) if field == :extra_load_paths
        items = Array(value).map(&:to_s)
        # Only `operators` treats [] as "run these" rather than "use the
        # default". A blank key then makes no mutants (an empty run, exit 3). An empty
        # `require` or `ignore` matches the default, so those stay valid.
        if field == :operators && !defer_operators && ([nil, true, false].include?(value) || items.empty? || items.all? { |item| item.strip.empty? })
          raise ConfigError, "#{origin} must name at least one operator, not blank #{got}"
        end

        items
      when :string
        # A key written with no value (`baseline:`) parses as nil. Keeping nil
        # would switch the feature off without a word; main failed here, so the
        # typo stays loud. An absent key never reaches parse, so it stays unset.
        # `only: false` must not become the subject name "false" either: it
        # matches nothing, so the run has no mutants (an empty run, exit 3).
        raise ConfigError, "#{origin} must be a string #{got}" if [nil, true, false].include?(value)
        # A blank cache directory (an unset CI variable) would put coverage.json
        # in the project root, so it is an error, not the default.
        raise ConfigError, "#{origin} must be a directory, not blank #{got}" if field == :cache_dir && value.to_s.strip.empty?
        raise ConfigError, "#{origin} must be a file, not blank #{got}" if field == :coverage_from && value.to_s.strip.empty?

        value.to_s
      when :since
        # `false` is the one way to say "no scoping" in the file. It becomes nil
        # so every consumer's nil-check (runner scoping, the report's scoped
        # marker) agrees; a false left raw would skip scoping but still mark
        # the report scoped. A blank value is an error, not "no scoping": a
        # `since: "$REF"` whose variable is unset must not turn scoping off.
        return nil if value == false
        raise ConfigError, "#{origin} must be a git ref, not blank #{got}" if value.to_s.strip.empty?

        value.to_s
      end
    end

    # A `load_path` value is a directory or a list of directories. Without this
    # check `Array(value).map(&:to_s)` would turn `{a: b}` into the entries
    # `a` and `b`, and `true` into the directory "true".
    #
    # @api private
    # @param value [Object] raw value from the flag or the file.
    # @param origin [String] the flag, or "<file>: load_path".
    # @return [void]
    # @raise [ConfigError] for a blank entry or a value of another shape.
    def self.check_load_path_shape!(value, origin)
      entries = value.is_a?(Array) ? value : [value]
      if entries.any? { |entry| entry.nil? || (entry.is_a?(String) && entry.strip.empty?) }
        raise ConfigError, "#{origin} must name a directory, not blank (got: #{value.inspect})"
      end
      return if entries.all?(String)

      raise ConfigError, "#{origin} must be a directory or a list of directories (got: #{value.inspect})"
    end

    # Reads a finite Float from a number or a plain decimal string. Rejects booleans,
    # NaN and Infinity: `Float(true)` is an error, but a YAML `.nan` is a Float.
    # A string must be digits with an optional fraction, the same digits-only rule
    # as `jobs`: `Float()` alone would also read `0x10`, `1_0`, `+2` and `1e2`.
    #
    # @api private
    # @param value [Object] raw value.
    # @return [Float, nil] the number, or nil when it is not a finite number.
    def self.finite_float(value)
      f = case value
          when Integer, Float then value.to_f
          when String then Float(value) if value.match?(/\A\d+(\.\d+)?\z/)
          end
      f if f&.finite?
    end

    # Reads a `tests:` map into checked entries. Each entry is a Hash with
    # `:sources` and `:tests` arrays of relative pattern strings. A single
    # string pattern becomes a one-element list. `[]` is valid (no map).
    # Absolute paths, blank patterns, unknown keys, and non-mapping entries
    # raise ConfigError naming the file and `tests entry N`.
    #
    # @api private
    # @param value [Object] the raw YAML value.
    # @param file [String, nil] config file name.
    # @return [Array<Hash{Symbol => Array<String>}>]
    # @raise [Mutineer::ConfigError] when the value or an entry is malformed.
    def self.parse_test_map(value, file)
      label = file || CONFIG_FILE
      origin = "#{label}: tests"
      got = "(got: #{value.inspect})"
      unless value.is_a?(Array)
        raise ConfigError, "#{origin} must be a list of mappings with sources and tests #{got}"
      end

      value.each_with_index.map do |entry, index|
        number = index + 1
        entry_origin = "#{origin} entry #{number}"
        unless entry.is_a?(Hash)
          raise ConfigError, "#{entry_origin} must be a mapping with sources and tests " \
                             "(got: #{entry.inspect})"
        end

        keys = entry.keys.map(&:to_s)
        unknown = keys - %w[sources tests]
        unless unknown.empty?
          names = unknown.map(&:inspect).join(", ")
          raise ConfigError, "#{entry_origin} has unknown key #{names}"
        end
        raise ConfigError, "#{entry_origin} is missing sources" unless keys.include?("sources")
        raise ConfigError, "#{entry_origin} is missing tests" unless keys.include?("tests")

        sources = entry.key?("sources") ? entry["sources"] : entry[:sources]
        tests = entry.key?("tests") ? entry["tests"] : entry[:tests]
        {
          sources: parse_test_map_patterns(sources, entry_origin, "sources"),
          tests: parse_test_map_patterns(tests, entry_origin, "tests")
        }
      end
    end

    # Turns one `sources` or `tests` value into a non-empty list of relative
    # pattern strings. A bare string becomes a one-element list.
    #
    # @api private
    # @param value [Object] raw YAML value for the key.
    # @param entry_origin [String] `file: tests entry N` prefix for errors.
    # @param key [String] `"sources"` or `"tests"`.
    # @return [Array<String>]
    # @raise [Mutineer::ConfigError] when the list or a pattern is invalid.
    def self.parse_test_map_patterns(value, entry_origin, key)
      patterns = case value
                 when String then [value]
                 when Array then value
                 else
                   raise ConfigError, "#{entry_origin} #{key} must be a pattern or a list of " \
                                      "patterns (got: #{value.inspect})"
                 end
      raise ConfigError, "#{entry_origin} #{key} must not be empty" if patterns.empty?

      patterns.map do |pattern|
        unless pattern.is_a?(String)
          raise ConfigError, "#{entry_origin} #{key} pattern must be a string " \
                             "(got: #{pattern.inspect})"
        end
        if pattern.strip.empty?
          raise ConfigError, "#{entry_origin} #{key} pattern must not be blank " \
                             "(got: #{pattern.inspect})"
        end
        if File.absolute_path?(pattern)
          raise ConfigError, "#{entry_origin} #{key} pattern must be relative, not absolute " \
                             "(got: #{pattern.inspect})"
        end
        # Patterns resolve against the run directory. A `..` segment can leave
        # that root, so reject it here the same way absolute paths are rejected.
        if pattern.split(%r{[/\\]}).include?("..")
          raise ConfigError, "#{entry_origin} #{key} pattern must stay under the run directory " \
                             "(got: #{pattern.inspect})"
        end

        pattern
      end
    end

    # Reads an `ignore:` value into ids plus a reason for each mapping.
    # A bare string or integer is an id with no reason. YAML reads an unquoted
    # all-digit id as an integer, and the id text is those decimal digits.
    # A mapping may hold `id` and `reason` only. A value that is not a list, an
    # entry that is not an id or a mapping, and a mapping with no id, another
    # key, or a reason that is not text raise ConfigError (2.0). Callers that
    # match ids keep the id list.
    #
    # @api private
    # @param value [Object] the raw YAML value.
    # @param file [String, nil] config file name.
    # @return [Hash] `:ids` is an array of id strings. `:reasons` maps an id to its text.
    # @raise [Mutineer::ConfigError] for a bad value or entry.
    def self.parse_ignore_list(value, file)
      label = file || CONFIG_FILE
      case value
      when nil then return { ids: [], reasons: {} }
      when String, Integer then return { ids: [ignore_id_text(value)], reasons: {} }
      when Array then items = value
      when Hash then items = [value]
      else
        raise ConfigError, "ignore in #{label} must be a list"
      end

      ids = []
      reasons = {}
      items.each_with_index do |item, index|
        number = index + 1
        id = ignore_id_text(item)
        if id
          ids << id unless id.empty? || ids.include?(id)
        elsif item.is_a?(Hash)
          mapped, reason = ignore_mapping(item, number, label)
          ids << mapped unless ids.include?(mapped)
          reasons[mapped] = reason if reason
        else
          raise ConfigError, "ignore entry #{number} in #{label} is not an id or a mapping"
        end
      end
      { ids: ids, reasons: reasons }
    end

    # Text of one ignore id. An integer is the decimal digits YAML kept.
    # A leading zero is already gone by then, so quote an id that needs one.
    # Any other type is not an id.
    #
    # @api private
    # @param value [Object] a list item, a scalar ignore value, or a mapping id.
    # @return [String, nil] the id text, or nil when the value cannot be an id.
    def self.ignore_id_text(value)
      case value
      when String then value
      when Integer then value.to_s
      end
    end

    # One `ignore:` mapping: its id and reason.
    #
    # @api private
    # @param item [Hash] the mapping.
    # @param number [Integer] 1-based index in the list.
    # @param label [String] config file name.
    # @return [Array(String, String), Array(String, nil)] the id, and the reason or nil.
    # @raise [Mutineer::ConfigError] for another key, no id, or a reason that is not text.
    def self.ignore_mapping(item, number, label)
      unknown = item.keys.map(&:to_s) - %w[id reason]
      unless unknown.empty?
        names = unknown.map(&:inspect).join(", ")
        hint = Mutineer.did_you_mean(unknown.first, %w[id reason])
        raise ConfigError, "ignore entry #{number} in #{label} has unknown key #{names}#{hint}"
      end

      id = ignore_id_text(item["id"] || item[:id])
      unless id.is_a?(String) && !id.strip.empty?
        raise ConfigError, "ignore entry #{number} in #{label} has no id"
      end

      reason = item.key?("reason") ? item["reason"] : item[:reason]
      if !reason.nil? && !reason.is_a?(String)
        raise ConfigError, "ignore entry #{number} in #{label} reason must be text"
      end

      text = reason.to_s.strip
      [id, text.empty? ? nil : text]
    end

    # Checks the file's operator names against the registry. With +strict+,
    # an unknown name raises (2.0). Without it (the command line's --operators
    # replaces this list), the name is dropped with a warning. Referenced
    # lazily so config.rb carries no load-order dependency on the registry; by
    # the time a config is parsed at runtime, it is loaded.
    #
    # @api private
    # @param names [Array<String>] operator names.
    # @param file_name [String] config file name for messages.
    # @param strict [Boolean] raise on an unknown name instead of dropping it.
    # @return [Array<String>] known operator names.
    # @raise [Mutineer::ConfigError] for an unknown name when +strict+.
    def self.filter_operators(names, file_name, strict:)
      known = MutatorRegistry::ALL.keys
      names.select do |n|
        next true if known.include?(n)

        hint = "#{Mutineer.did_you_mean(n, known)} (known: #{known.join(', ')})"
        raise ConfigError, "#{file_name}: unknown operator #{n.inspect}#{hint}" if strict

        warn "mutineer: unknown operator #{n.inspect} in #{file_name}#{hint}; not used: --operators replaces this list"
        false
      end
    end
  end
end
