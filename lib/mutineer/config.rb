# frozen_string_literal: true

require "did_you_mean"
require "etc"
require "yaml"
require_relative "fs_path"

module Mutineer
  # The phrase every 1.x warning uses for behaviour that 2.0 turns into an
  # error, so the 2.0 release can find each of those sites with one search.
  BECOMES_ERROR_IN_2_0 = "this becomes an error in Mutineer 2.0"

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
    ConfigOption.new(field: :strategy, type: :enum, flag: "--strategy", values: %w[reload redefine],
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
  # and rails (sugar: defaults boot to config/environment, prefers redefine without
  # a daemon, and reconnects ActiveRecord per fork).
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
  # `since_paired_tests` (off by default) narrows the test list of an
  # in-process or `--daemon` run under `--since` to the tests paired with the
  # sources that have a mutant on a changed line ({JobPlan.since_tests}, #496).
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
      self.since_paired_tests = false if since_paired_tests.nil?
      self.extra_load_paths ||= []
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

    # Parse a .mutineer.yml into a symbol-keyed hash of recognized keys. Unknown
    # keys emit a one-line stderr warning and are ignored. Unknown operator names
    # warn and are dropped. If that leaves no names, the file is an error: an
    # empty operator list would run nothing and exit 0. Pass
    # +defer_operators: true+ only when the command line replaces that list, so
    # a blank or all-unknown file list does not block +--operators+. A YAML
    # syntax error, and a value safe_load refuses (a date, a time, a symbol or
    # an alias), raise ConfigError: never a silent fallback to defaults, and
    # never an exit from the lib layer.
    #
    # @param path [String] config file path.
    # @param defer_operators [Boolean] keep an empty operator list for a CLI override.
    # @return [Hash{Symbol => Object}]
    def self.from_file(path, defer_operators: false)
      raw = parse_yaml(path)
      raw = {} if raw.nil? # an empty file
      name = File.basename(path)
      unless raw.is_a?(Hash)
        warn "mutineer: #{name} ignored: expected a YAML mapping of keys to values, and #{BECOMES_ERROR_IN_2_0}"
        return {}
      end

      out = {}
      raw.each do |key, value|
        ks = key.to_s
        unless KNOWN_KEYS.include?(ks)
          warn "mutineer: unknown config key #{ks.inspect} in #{name}#{Mutineer.did_you_mean(ks, KNOWN_KEYS)}; " \
               "ignored, and #{BECOMES_ERROR_IN_2_0} (known: #{KNOWN_KEYS.join(', ')})"
          next
        end
        field = field_for(ks)
        parsed = parse(field, value, file: name, defer_operators: defer_operators)
        if field == :ignore
          out[:ignore] = parsed.fetch(:ids)
          out[:ignore_reasons] = parsed.fetch(:reasons)
          next
        end
        if field == :operators
          parsed = filter_operators(parsed, name)
          if parsed.empty? && !defer_operators
            raise ConfigError, "#{name}: operators must name at least one known operator"
          end
        end
        out[field] = parsed
      end
      out
    end

    # Reads the YAML of a config file.
    #
    # @param path [String] config file path.
    # @return [Object] the parsed document.
    # @raise [ConfigError] on a syntax error, a value safe_load refuses, or a
    #   tag that does not fit its value (`!!float abc`, an ArgumentError).
    def self.parse_yaml(path)
      YAML.safe_load(File.read(path))
    rescue Psych::Exception, ArgumentError => e
      problem = case e
                # Psych's own text tells the reader to pass an option to Psych.
                when Psych::BadAlias then "aliases are not read; write the value out, or quote it if it starts with `*`"
                when Psych::DisallowedClass then "#{e.message} (quote a date, a time or a symbol)"
                else e.message
                end
      raise ConfigError, "#{File.basename(path)} parse error: #{problem}"
    end

    # Merges the two user layers, CLI over file, then derives what neither wrote.
    # A layer is a Hash of only the keys the user set, so precedence is `merge`
    # and "did the user write this" is whether the key exists. Nothing tracks
    # provenance by hand, and `false`/`nil` are ordinary values.
    #
    # @param cli_opts [Hash{Symbol => Object}] parsed command-line fields.
    # @param file_hash [Hash{Symbol => Object}] parsed .mutineer.yml fields.
    # @return [Mutineer::Config]
    def self.resolve(cli_opts, file_hash)
      user = file_hash.merge(cli_opts)
      config = new(**user, explicit: user.keys, from_file: file_hash.keys - cli_opts.keys)

      # --rails sugar: boot config/environment. Prefer redefine only for the
      # in-process path (daemon is whole-file reload only). In-process --rails
      # shares one test database, so force serial unless --daemon.
      if config.rails
        config.boot ||= "config/environment"
        unless config.daemon || config.explicit?(:strategy)
          config.strategy = "redefine"
        end
        unless config.daemon
          # A typed --no-daemon already chose the serial run; only an explicit
          # --jobs N still needs telling that --daemon is the way to get N.
          if config.jobs.to_i > 1 && (!config.explicit?(:daemon) || config.explicit?(:jobs))
            warn "[mutineer] --rails without --daemon runs serially (shared test DB); " \
                 "forcing --jobs 1. Use --daemon for safe --jobs N."
          end
          config.jobs = 1
        end
      end

      # Auto-detect the framework only when the user wrote none: a value from
      # either layer is already on config.framework and always wins. Default
      # minitest unless the test files clearly look RSpec.
      config.framework ||= detect_framework(config.tests)
      config
    end

    # Mutineer 2.0 makes the daemon the default under --rails for Minitest, so a
    # run that would change says so now. The CLI calls this after test pairing,
    # which can still switch the framework to rspec. The runs that 2.0 keeps on this path
    # stay quiet: RSpec keeps the daemon opt-in, --test-command, --matrix and
    # --coverage-from cannot use the daemon, a written `redefine` strategy stays
    # in-process, a --dry-run runs no tests, and a written `daemon` value (true or
    # false) is the user's choice. --fail-fast gets the notice: 2.0 runs it in the
    # daemon with one worker. A written `timeout` adds one sentence: the
    # daemon times each mutant itself.
    #
    # @api private
    # @param config [Mutineer::Config] the resolved config.
    # @return [void]
    def self.warn_rails_default_change(config)
      return unless config.rails && !config.explicit?(:daemon) && config.framework == "minitest"
      return if config.test_command || config.matrix || config.coverage_from || config.dry_run
      return if config.explicit?(:strategy) && config.strategy == "redefine"

      if config.explicit?(:timeout)
        timeout = " This run sets #{config.origin(:timeout)}: the daemon times each mutant itself. For what 2.0 does " \
                  "with that value, read \"2.0 changes\" in https://github.com/davidteren/mutineer/blob/main/STABILITY.md"
      end
      warn "[mutineer] in Mutineer 2.0, --rails uses --daemon by default: parallel workers (unless " \
           "--jobs 1 or --fail-fast) and the reload strategy. Pass --no-daemon (or daemon: false) to keep this run as it is.#{timeout}"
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
        # default". A blank key then makes no mutants and exits 0. An empty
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
        # matches nothing, so the run has no mutants and still exits 0.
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
    # A mapping may hold `id` and `reason` only. A mapping with no id, or with
    # any other key, is dropped and warned: 2.0 will reject it. Callers that
    # match ids keep the id list.
    #
    # @api private
    # @param value [Object] the raw YAML value.
    # @param file [String, nil] config file name.
    # @return [Hash] `:ids` is an array of id strings. `:reasons` maps an id to its text.
    def self.parse_ignore_list(value, file)
      label = file || CONFIG_FILE
      case value
      when nil then return { ids: [], reasons: {} }
      when String, Integer then return { ids: [ignore_id_text(value)], reasons: {} }
      when Array then items = value
      when Hash then items = [value]
      else
        warn "mutineer: ignore in #{label} must be a list; ignored, and #{BECOMES_ERROR_IN_2_0}"
        return { ids: [], reasons: {} }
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
          next if mapped.nil?

          ids << mapped unless ids.include?(mapped)
          reasons[mapped] = reason if reason
        else
          warn "mutineer: ignore entry #{number} in #{label} is not an id or a mapping; " \
               "ignored, and #{BECOMES_ERROR_IN_2_0}"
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

    # One `ignore:` mapping. Returns the id and reason, or nil when the entry
    # is not usable.
    #
    # @api private
    # @param item [Hash] the mapping.
    # @param number [Integer] 1-based index in the list.
    # @param label [String] config file name.
    # @return [Array(String, String), Array(nil, nil)]
    def self.ignore_mapping(item, number, label)
      unknown = item.keys.map(&:to_s) - %w[id reason]
      unless unknown.empty?
        names = unknown.map(&:inspect).join(", ")
        warn "mutineer: ignore entry #{number} in #{label} has unknown key #{names}; " \
             "ignored, and #{BECOMES_ERROR_IN_2_0}"
        return [nil, nil]
      end

      id = ignore_id_text(item["id"] || item[:id])
      unless id.is_a?(String) && !id.strip.empty?
        warn "mutineer: ignore entry #{number} in #{label} has no id; ignored, and #{BECOMES_ERROR_IN_2_0}"
        return [nil, nil]
      end

      reason = item.key?("reason") ? item["reason"] : item[:reason]
      if !reason.nil? && !reason.is_a?(String)
        warn "mutineer: ignore entry #{number} in #{label} reason must be text; " \
             "ignored, and #{BECOMES_ERROR_IN_2_0}"
        return [nil, nil]
      end

      text = reason.to_s.strip
      [id, text.empty? ? nil : text]
    end

    # Drop (with a warning) operator names the registry does not know.
    # Referenced lazily so config.rb carries no load-order dependency on the
    # registry; by the time a config is parsed at runtime, it is loaded.
    #
    # @api private
    # @param names [Array<String>] operator names.
    # @param file_name [String] config file name for warnings.
    # @return [Array<String>] known operator names.
    def self.filter_operators(names, file_name)
      known = MutatorRegistry::ALL.keys
      names.select do |n|
        next true if known.include?(n)

        warn "mutineer: unknown operator #{n.inspect} in #{file_name}#{Mutineer.did_you_mean(n, known)}; " \
             "ignored, and #{BECOMES_ERROR_IN_2_0} (known: #{known.join(', ')})"
        false
      end
    end
  end
end
