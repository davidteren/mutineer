# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class ConfigTest < Minitest::Test
  Config = Mutineer::Config

  # --- find_file (KTD4) ---

  # #303: `migrate` and every run parse .mutineer.yml here first, so a
  # non-ASCII reason must load under LANG unset (US-ASCII default external).
  def test_from_file_reads_a_non_ascii_config_under_an_ascii_locale
    Dir.mktmpdir do |dir|
      yml = File.join(dir, ".mutineer.yml")
      File.write(yml, "ignore:\n  - id: abc\n    reason: caf\u00e9\n")
      raw = with_ascii_default_external { Mutineer::Config.from_file(yml) }
      assert_equal "caf\u00e9", raw[:ignore_reasons]["abc"], "Psych reads YAML as UTF-8 whatever the locale"
    end
  end

  def test_find_file_walks_up_to_two_dirs
    Dir.mktmpdir do |root|
      deep = File.join(root, "a", "b", "c")
      FileUtils.mkdir_p(deep)
      cfg = File.join(root, "a", ".mutineer.yml")
      File.write(cfg, "jobs: 2\n")
      # home is unrelated so the walk does not stop early
      assert_equal cfg, Config.find_file(deep, File.join(root, "nowhere"))
    end
  end

  def test_find_file_returns_nil_when_absent
    Dir.mktmpdir do |root|
      assert_nil Config.find_file(root, File.join(root, "nowhere"))
    end
  end

  def test_find_file_stops_after_home
    Dir.mktmpdir do |root|
      home = File.join(root, "home")
      child = File.join(home, "proj")
      FileUtils.mkdir_p(child)
      File.write(File.join(root, ".mutineer.yml"), "jobs: 9\n") # above home -> not seen
      assert_nil Config.find_file(child, home)
    end
  end

  # --- from_file (R7/R7a) ---

  def test_from_file_symbolizes_known_keys
    with_config("operators: [arithmetic]\njobs: 4\nthreshold: 80\nrequire: [a.rb, b.rb]\n") do |path|
      out, = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_equal({ operators: ["arithmetic"], jobs: 4, threshold: 80.0,
                     require_paths: ["a.rb", "b.rb"] }, @hash)
    end
  end

  def test_from_file_rejects_an_unknown_key
    with_config("operatros: [arithmetic]\n") do |path| # typo
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\A\.mutineer\.yml: unknown config key "operatros"/, err.message)
    end
  end

  def test_unknown_key_error_suggests_a_close_key
    with_config("threshhold: 80\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_includes err.message, 'did you mean "threshold"?'
      assert_includes err.message, "(known: operators,"
    end
  end

  def test_unknown_operator_error_suggests_a_close_name
    with_config("operators: [comparsion, arithmetic]\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_includes err.message, '.mutineer.yml: unknown operator "comparsion" (did you mean "comparison"?)'
    end
  end

  def test_unknown_operator_with_no_close_name_gets_no_hint
    with_config("operators: [zzzzzz, arithmetic]\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_includes err.message, "unknown operator"
      refute_includes err.message, "did you mean"
    end
  end

  # 1.x warned and ignored the whole file. 2.0 refuses it: the run would use none of it.
  def test_from_file_rejects_a_file_that_is_not_a_mapping
    ["- arithmetic\n", "just text\n"].each do |yaml|
      with_config(yaml) do |path|
        err = assert_raises(Mutineer::ConfigError, yaml) { Config.from_file(path) }
        assert_equal ".mutineer.yml: expected a YAML mapping of keys to values", err.message
      end
    end
    with_config("") { |path| assert_equal({}, Config.from_file(path)) }
    with_config("false\n") do |path|
      assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
    end
  end

  def test_from_file_rejects_non_numeric_threshold
    with_config("threshold: abc\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\.mutineer\.yml: threshold must be a number/, err.message)
    end
  end

  # --- Config.parse: one strict parse at the boundary (#105) ---

  def parse_error(field, value, file: nil)
    assert_raises(Mutineer::ConfigError) { Config.parse(field, value, file: file) }.message
  end

  def test_parse_positive_int_accepts_integers_and_integer_strings
    assert_equal 1, Config.parse(:jobs, 1)
    assert_equal 1, Config.parse(:jobs, "1")
    assert_equal 4, Config.parse(:jobs, 4)
    assert_equal 4, Config.parse(:jobs, "4")
  end

  # PR #184 review: a blank cache_dir (an unset CI variable) would write the
  # cache into the project root, so it is an error from the file and the flag.
  def test_parse_rejects_a_blank_cache_dir
    assert_equal "tmp/run-a", Config.parse(:cache_dir, "tmp/run-a")
    ["", "  "].each do |blank|
      err = assert_raises(Mutineer::ConfigError) { Config.parse(:cache_dir, blank) }
      assert_includes err.message, "--cache-dir must be a directory, not blank"
    end
    err = assert_raises(Mutineer::ConfigError) { Config.parse(:cache_dir, "", file: ".mutineer.yml") }
    assert_includes err.message, ".mutineer.yml: cache_dir must be a directory, not blank"
  end

  # #491: load_path is a directory or a list of directories. A blank entry
  # and a value of any other shape are usage errors, never a guessed path.
  def test_parse_load_path_shapes
    assert_equal %w[test/support], Config.parse(:extra_load_paths, "test/support", file: ".mutineer.yml")
    assert_equal %w[a /abs/b], Config.parse(:extra_load_paths, %w[a /abs/b], file: ".mutineer.yml")
    assert_equal [], Config.parse(:extra_load_paths, [], file: ".mutineer.yml"), "load_path: [] means no directory"
    assert_equal %w[x], Config.parse(:extra_load_paths, "x")

    err = assert_raises(Mutineer::ConfigError) { Config.parse(:extra_load_paths, "") }
    assert_equal '--load-path must name a directory, not blank (got: "")', err.message
    { nil => "nil", [""] => '[""]', ["a", nil] => '["a", nil]', " " => '" "' }.each do |value, shown|
      err = assert_raises(Mutineer::ConfigError) { Config.parse(:extra_load_paths, value, file: ".mutineer.yml") }
      assert_equal ".mutineer.yml: load_path must name a directory, not blank (got: #{shown})", err.message
    end
    [true, false, 1, { "a" => "b" }, [%w[a b]], [1]].each do |value|
      err = assert_raises(Mutineer::ConfigError, value.inspect) do
        Config.parse(:extra_load_paths, value, file: ".mutineer.yml")
      end
      assert_equal ".mutineer.yml: load_path must be a directory or a list of directories (got: #{value.inspect})",
                   err.message
    end
  end

  def test_load_path_file_key_command_line_replaces_and_origin
    Dir.mktmpdir do |dir|
      path = File.join(dir, ".mutineer.yml")
      File.write(path, "load_path:\n  - test/support\n  - shared\n")
      file_hash = Config.from_file(path)
      assert_equal({ extra_load_paths: %w[test/support shared] }, file_hash)

      from_file = Config.resolve({}, file_hash)
      assert_equal %w[test/support shared], from_file.extra_load_paths
      assert_equal "load_path in .mutineer.yml", from_file.origin(:extra_load_paths)

      typed = Config.resolve({ extra_load_paths: %w[other] }, file_hash)
      assert_equal %w[other], typed.extra_load_paths, "the command line replaces the file's list"
      assert_equal "--load-path", typed.origin(:extra_load_paths)
      assert_equal %w[lib], typed.load_paths, "the code-only lib default is a separate field"
    end
    assert_equal [], Config.new.extra_load_paths
    assert_includes Mutineer::KNOWN_KEYS, "load_path"
  end

  def test_parse_rejects_a_blank_coverage_from
    assert_equal "capture/coverage.json", Config.parse(:coverage_from, "capture/coverage.json")
    err = assert_raises(Mutineer::ConfigError) { Config.parse(:coverage_from, " ") }
    assert_includes err.message, "--coverage-from must be a file, not blank"
  end

  def test_parse_timeouts_take_whole_seconds
    assert_equal 300, Config.parse(:timeout, "300")
    assert_equal 600, Config.parse(:capture_timeout, 600, file: ".mutineer.yml")
    assert_match(/\A--timeout must be a positive integer/, parse_error(:timeout, "0"))
    assert_match(/\A\.mutineer\.yml: capture_timeout must be a positive integer/,
                 parse_error(:capture_timeout, 1.5, file: ".mutineer.yml"))
  end

  def test_parse_positive_int_rejects_everything_else_naming_the_origin
    ["1.9", 1.9, true, 0, "0", -1, "abc", "", nil, "1e3"].each do |bad|
      assert_match(/\A--jobs must be a positive integer, digits only \(got: /, parse_error(:jobs, bad), bad.inspect)
      assert_match(/\A\.mutineer\.yml: jobs must be a positive integer, digits only/, parse_error(:jobs, bad, file: ".mutineer.yml"))
    end
  end

  def test_parse_percent_bounds
    assert_equal 0.0, Config.parse(:threshold, "0")
    assert_equal 100.0, Config.parse(:threshold, 100)
    ["101", -1, "abc", true, Float::NAN, Float::INFINITY, "NaN"].each do |bad|
      assert_match(/\A--threshold must be a number between 0 and 100/, parse_error(:threshold, bad), bad.inspect)
    end
  end

  def test_parse_nonneg_float_rejects_negative_and_non_finite
    assert_equal 0.0, Config.parse(:baseline_epsilon, "0")
    assert_equal 0.5, Config.parse(:baseline_epsilon, "0.5")
    ["abc", "-1", -0.1, Float::NAN, Float::INFINITY, "Infinity", true, nil].each do |bad|
      assert_match(/\A--baseline-epsilon must be a finite number, 0 or greater/,
                   parse_error(:baseline_epsilon, bad), bad.inspect)
    end
  end

  # A string takes the same digits-only rule as `jobs`. `Float()` alone read
  # "0x10" as 16.0, "1_0" as 10.0, "+2" as 2.0 and "1e2" as 100.0.
  def test_parse_float_strings_take_plain_decimals_only
    %i[threshold baseline_epsilon].each do |field|
      assert_equal 2.0, Config.parse(field, "2")
      assert_equal 2.5, Config.parse(field, "2.5")
      ["0x10", "1_0", "+2", "1e2", ".5", "5.", " 2"].each do |bad|
        assert_match(/\A--#{field.to_s.tr('_', '-')} must be a /, parse_error(field, bad), "#{field} #{bad.inspect}")
      end
    end
  end

  def test_parse_float_still_accepts_yaml_numbers
    assert_equal 5.0, Config.parse(:threshold, 5)
    assert_equal 62.5, Config.parse(:threshold, 62.5)
    assert_equal 0.25, Config.parse(:baseline_epsilon, 0.25)
    assert_equal 1.0, Config.parse(:baseline_epsilon, 1)
  end

  def test_parse_bool_accepts_only_true_and_false
    assert_equal true, Config.parse(:rails, true)
    assert_equal false, Config.parse(:rails, false)
    assert_equal false, Config.parse(:rails, "false")
    assert_equal true, Config.parse(:rails, "true")
    ["yes", "1", 1, nil, "TRUE"].each do |bad|
      assert_match(/\.mutineer\.yml: rails must be true or false/, parse_error(:rails, bad, file: ".mutineer.yml"))
    end
  end

  def test_parse_enum_rejects_the_old_strategy_names_and_unknown_values
    assert_equal "reload", Config.parse(:strategy, "reload")
    assert_equal "redefine", Config.parse(:strategy, "redefine")
    assert_equal "full_reload", Config.parse(:strategy, "full_reload")
    %w[7a 7b].each do |old|
      assert_includes parse_error(:strategy, old),
                      %(unknown strategy "#{old}". Expected: reload, redefine, full_reload)
    end
    assert_equal "json", Config.parse(:format, "json")
    assert_includes parse_error(:format, "csv"), %(unknown format "csv". Expected: human, json, html)
    assert_includes parse_error(:framework, "junit", file: ".mutineer.yml"),
                    %(.mutineer.yml: unknown framework "junit")
  end

  def test_parse_since_maps_false_to_nil_and_keeps_a_ref
    assert_nil Config.parse(:since, false)
    assert_equal "main", Config.parse(:since, "main")
  end

  # A blank ref is an error on every path: a shell variable that expands to
  # nothing must not silently turn diff scoping off.
  def test_parse_since_rejects_a_blank_value_naming_the_origin
    [nil, "", "  ", "\t"].each do |bad|
      assert_equal "--since must be a git ref, not blank (got: #{bad.inspect})", parse_error(:since, bad)
      assert_equal ".mutineer.yml: since must be a git ref, not blank (got: #{bad.inspect})",
                   parse_error(:since, bad, file: ".mutineer.yml")
    end
  end

  def test_parse_string_converts_numbers
    assert_equal "5", Config.parse(:only, 5)
  end

  # A key with no value is nil in YAML. Keeping nil would turn `baseline:` off
  # without a word, so it is an error; a key that is absent is simply not set.
  def test_from_file_rejects_a_string_key_with_no_value
    %w[only boot baseline test_command].each do |key|
      with_config("#{key}:\n") do |path|
        err = assert_raises(Mutineer::ConfigError, key) { Config.from_file(path) }
        assert_equal ".mutineer.yml: #{key} must be a string (got: nil)", err.message
      end
    end
  end

  def test_from_file_leaves_an_absent_string_key_unset
    with_config("jobs: 2\n") do |path|
      assert_equal({ jobs: 2 }, Config.from_file(path))
    end
  end

  # A boolean is not a string: `only: false` once became the subject name "false",
  # so the run had no mutants and still exited 0.
  def test_parse_string_rejects_booleans_naming_the_origin
    [true, false].each do |bad|
      assert_equal "--only must be a string (got: #{bad})", parse_error(:only, bad)
      assert_equal ".mutineer.yml: only must be a string (got: #{bad})",
                   parse_error(:only, bad, file: ".mutineer.yml")
    end
  end

  def test_from_file_rejects_a_boolean_for_a_string_key
    with_config("only: false\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\.mutineer\.yml: only must be a string \(got: false\)/, err.message)
    end
  end

  def test_from_file_rejects_bad_jobs_and_bad_booleans
    with_config("jobs: 1.9\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\.mutineer\.yml: jobs must be a positive integer, digits only \(got: 1\.9\)/, err.message)
    end
    with_config("jobs: true\n") do |path|
      assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
    end
    with_config("rails: \"yes\"\n") do |path|
      assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
    end
  end

  def test_matrix_is_a_boolean_config_key_off_by_default
    refute Config.new.matrix
    with_config("matrix: true\n") do |path|
      assert_equal({ matrix: true }, Config.from_file(path))
    end
    with_config("matrix: \"yes\"\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\.mutineer\.yml: matrix must be true or false/, err.message)
    end
  end

  def test_origin_names_the_file_key_or_the_flag
    cfg = Config.resolve({ fail_fast: true }, { matrix: true, fail_fast: false })
    assert_equal "matrix in .mutineer.yml", cfg.origin(:matrix)
    assert_equal "--fail-fast", cfg.origin(:fail_fast)
    assert_equal "--daemon", cfg.origin(:daemon)
  end

  # KTD8 (#397): the macro operators need --test-command or the full-reload daemon.
  def test_check_macro_operators_raises_without_test_command
    error = assert_raises(Mutineer::ConfigError) do
      Config.new(operators: %w[arithmetic macro_removal]).check_macro_operators!
    end
    assert_includes error.message, "need --test-command, or --daemon with --strategy full_reload"
    refute error.message.start_with?("mutineer:"), "CLI.run adds the prefix"
  end

  def test_check_macro_operators_passes_on_the_full_reload_daemon
    assert_nil Config.new(operators: %w[macro_removal], daemon: true, strategy: "full_reload").check_macro_operators!
    assert_nil Config.new(operators: %w[macro_option_removal], strategy: "full_reload").check_macro_operators!
  end

  # The message names both backends that can place a class-body edit. RSpec on
  # the daemon is refused later, by the daemon check, when the strategy is
  # full_reload (see cli_daemon_test).
  def test_check_macro_operators_names_both_backends_for_each_refused_run
    [{ strategy: "reload" },
     { strategy: "redefine" },
     { daemon: true, strategy: "reload" },
     { daemon: true, framework: "rspec", strategy: "reload" }].each do |extra|
      error = assert_raises(Mutineer::ConfigError, extra.inspect) do
        Config.new(operators: %w[macro_removal macro_option_removal], **extra).check_macro_operators!
      end
      assert_includes error.message, "--strategy full_reload", extra.inspect
      assert_includes error.message, "--test-command", extra.inspect
    end
  end

  def test_check_macro_operators_passes_with_test_command_or_without_macro_names
    assert_nil Config.new(operators: %w[macro_option_removal], test_command: "bin/rails test %{files}").check_macro_operators!
    assert_nil Config.new(operators: %w[arithmetic]).check_macro_operators!
    assert_nil Config.new.check_macro_operators!
  end

  def test_the_macro_message_names_where_the_operators_came_from
    {
      "--operators" => Config.resolve({ operators: %w[macro_removal] }, {}),
      "operators in .mutineer.yml" => Config.resolve({}, { operators: %w[macro_removal] })
    }.each do |where, cfg|
      error = assert_raises(Mutineer::ConfigError) { cfg.check_macro_operators! }
      assert_includes error.message, "remove both names from #{where}."
      assert_includes error.message, "rails:"
      assert_includes error.message, "boot:"
    end
  end

  def test_known_keys_come_from_the_schema
    assert_equal Mutineer::CONFIG_OPTIONS.filter_map(&:yaml_key), Mutineer::KNOWN_KEYS
    assert_includes Mutineer::KNOWN_KEYS, "tests"
  end

  # --- tests: map (issue #382) ---

  def test_tests_key_parses_entries
    yaml = <<~YAML
      tests:
        - sources: app/controllers/concerns/**/*.rb
          tests:
            - test/controllers/**/*_test.rb
            - test/integration/**/*_test.rb
    YAML
    with_config(yaml) do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal(
        [{ sources: ["app/controllers/concerns/**/*.rb"],
           tests: ["test/controllers/**/*_test.rb", "test/integration/**/*_test.rb"] }],
        @hash[:test_map]
      )
      refute @hash.key?(:tests), "YAML tests: must not fill the CLI :tests field"
    end
  end

  def test_tests_key_leaves_the_test_flag_field_alone
    yaml = <<~YAML
      tests:
        - sources: lib/shared.rb
          tests: test/shared_test.rb
    YAML
    with_config(yaml) do |path|
      capture_io { @hash = Config.from_file(path) }
      cfg = Config.resolve({}, @hash)
      assert_equal [], cfg.tests
      refute cfg.explicit?(:tests)
      assert_equal(
        [{ sources: ["lib/shared.rb"], tests: ["test/shared_test.rb"] }],
        cfg.test_map
      )
      assert_equal "tests in .mutineer.yml", cfg.origin(:test_map)
    end
  end

  def test_empty_tests_list_means_no_map
    with_config("tests: []\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ test_map: [] }, @hash)
    end
  end

  def test_config_new_defaults_test_map_to_empty
    assert_equal [], Config.new.test_map
  end

  def test_malformed_tests_key_raises
    [
      "tests:\n",
      "tests: plain\n",
      "tests: [test/a_test.rb]\n",
      "tests:\n  - sources: a.rb\n",
      "tests:\n  - tests: a_test.rb\n",
      "tests:\n  - sources: a.rb\n    tests: a_test.rb\n    test: typo\n",
      "tests:\n  - sources: \"\"\n    tests: a_test.rb\n",
      "tests:\n  - sources: []\n    tests: a_test.rb\n",
      "tests:\n  - sources: 42\n    tests: a_test.rb\n",
      "tests:\n  - sources: /abs/a_test.rb\n    tests: a_test.rb\n",
      "tests:\n  - sources: ../outside.rb\n    tests: a_test.rb\n",
      "tests:\n  - sources: a.rb\n    tests: ../outside_test.rb\n"
    ].each do |yaml|
      with_config(yaml) do |path|
        err = assert_raises(Mutineer::ConfigError, yaml) { Config.from_file(path) }
        assert_match(/\.mutineer\.yml: tests/, err.message, yaml)
      end
    end
  end

  def test_quoted_glob_patterns_parse
    yaml = <<~YAML
      tests:
        - sources: lib/**/*.rb
          tests: "**/*_test.rb"
        - sources: app/**/*.rb
          tests: ["test/{a,b}/**/*_test.rb"]
    YAML
    with_config(yaml) do |path|
      capture_io { @hash = Config.from_file(path) }
      assert_equal(
        [
          { sources: ["lib/**/*.rb"], tests: ["**/*_test.rb"] },
          { sources: ["app/**/*.rb"], tests: ["test/{a,b}/**/*_test.rb"] }
        ],
        @hash[:test_map]
      )
    end

    with_config("tests:\n  - sources: lib/a.rb\n    tests: *\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\.mutineer\.yml parse error:/, err.message)
    end
  end

  def test_from_file_rejects_an_unknown_operator_among_known_ones
    with_config("operators: [arithmetic, bogus]\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\A\.mutineer\.yml: unknown operator "bogus"/, err.message)
    end
  end

  # A blank operator list is not "use the defaults". `operators:` became []
  # and the run exited 0 with no mutants. An empty require or ignore matches
  # the default, so those stay valid.
  def test_from_file_rejects_a_blank_operators_key
    ["operators:\n", "operators: ~\n", "operators: []\n", "operators: \"\"\n"].each do |yaml|
      with_config(yaml) do |path|
        err = assert_raises(Mutineer::ConfigError, yaml) { Config.from_file(path) }
        assert_match(/\.mutineer\.yml: operators must name at least one operator, not blank \(got: /, err.message)
      end
    end
  end

  def test_from_file_keeps_an_empty_require_or_ignore
    with_config("require: []\nignore:\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ require_paths: [], ignore: [], ignore_reasons: {} }, @hash)
    end
  end

  def test_parse_string_list_rejects_a_blank_operator_list
    [nil, true, false, [], ""].each do |bad|
      assert_equal "--operators must name at least one operator, not blank (got: #{bad.inspect})",
                   parse_error(:operators, bad)
    end
    assert_equal ["arithmetic"], Config.parse(:operators, ["arithmetic"])
    assert_equal({ ids: [], reasons: {} }, Config.parse(:ignore, nil))
    assert_equal [], Config.parse(:require_paths, [])
    assert_equal ["a.rb"], Config.parse(:require_paths, "a.rb")
  end

  # Every name unknown: the first unknown name is the error.
  def test_from_file_rejects_operators_that_are_all_unknown
    with_config("operators: [bogus]\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_match(/\A\.mutineer\.yml: unknown operator "bogus"/, err.message)
    end
  end

  # --operators replaces the file list. A blank or unknown file list must not
  # raise before that replacement; an unknown name warns that it is not used.
  # Called alone, the file still raises.
  def test_deferred_operators_drop_unknown_names
    with_config("operators: []\n") do |path|
      hash = Config.from_file(path, defer_operators: true)
      cfg = Config.resolve({ operators: ["arithmetic"] }, hash)
      assert_equal ["arithmetic"], cfg.operators
    end
    with_config("operators: [bogus]\n") do |path|
      hash = nil
      _, stderr = capture_io { hash = Config.from_file(path, defer_operators: true) }
      assert_includes stderr, 'unknown operator "bogus" in .mutineer.yml'
      assert_includes stderr, "not used: --operators replaces this list"
      cfg = Config.resolve({ operators: ["arithmetic"] }, hash)
      assert_equal ["arithmetic"], cfg.operators
    end
  end

  # Boot mode keys are accepted (not warned/ignored) and resolve onto the Config.
  def test_from_file_accepts_boot_and_rails
    with_config("boot: config/environment\nrails: true\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ boot: "config/environment", rails: true }, @hash)

      cfg = Config.resolve({}, @hash)
      assert_equal "config/environment", cfg.boot
      assert_equal true, cfg.rails
      assert_equal true, cfg.daemon
      assert_equal true, cfg.daemon_by_default?
      assert_equal "reload", cfg.strategy # Minitest --rails sugar, no explicit --strategy
    end
  end

  # --since is accepted from the config file and resolves onto the Config.
  def test_from_file_accepts_since
    with_config("since: origin/main\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ since: "origin/main" }, @hash)

      cfg = Config.resolve({}, @hash)
      assert_equal "origin/main", cfg.since
    end
  end

  # #10: an ignore: list of stable mutant ids is parsed (not warned/ignored) and
  # coerced to strings, resolving onto the Config.
  def test_from_file_accepts_ignore_list
    with_config("ignore:\n  - a1b2c3d4e5f6\n  - 0011223344ff\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ ignore: %w[a1b2c3d4e5f6 0011223344ff], ignore_reasons: {} }, @hash)
      cfg = Config.resolve({}, @hash)
      assert_equal %w[a1b2c3d4e5f6 0011223344ff], cfg.ignore
      assert_equal({}, cfg.ignore_reasons)
    end
  end

  def test_ignore_defaults_to_empty_array
    assert_equal [], Config.new.ignore
    assert_equal({}, Config.new.ignore_reasons)
    assert_equal [], Config.resolve({}, {}).ignore
    assert_equal({}, Config.resolve({}, {}).ignore_reasons)
  end

  def test_unpaired_sources_defaults_to_empty
    assert_equal [], Config.new.unpaired_sources
    assert_equal [], Config.resolve({}, {}).unpaired_sources
  end

  # A mapping entry keeps its reason. A bare id in the same list does not.
  def test_ignore_mapping_keeps_the_reason_and_a_bare_id
    yaml = <<~YAML
      ignore:
        - a1b2c3d4e5f6
        - id: abc123def456
          reason: same value
    YAML
    with_config(yaml) do |path|
      _out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty err
      assert_equal %w[a1b2c3d4e5f6 abc123def456], @hash[:ignore]
      assert_equal({ "abc123def456" => "same value" }, @hash[:ignore_reasons])
    end
  end

  # YAML reads an unquoted all-digit id as an integer. The id must still match.
  def test_from_file_keeps_an_unquoted_numeric_ignore_id
    yaml = <<~YAML
      ignore:
        - 123456789012
        - id: 210987654321
          reason: same value
    YAML
    with_config(yaml) do |path|
      _out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty err
      assert_equal %w[123456789012 210987654321], @hash[:ignore]
      assert_equal({ "210987654321" => "same value" }, @hash[:ignore_reasons])
    end

    with_config("ignore: 123456789012\n") do |path|
      _out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty err
      assert_equal ["123456789012"], @hash[:ignore]
      assert_equal({}, @hash[:ignore_reasons])
    end
  end

  # Each bad ignore: form is a config error (2.0), one test per raise site.
  def test_ignore_mapping_without_an_id_is_an_error
    with_config("ignore:\n  - reason: missing\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal "ignore entry 1 in .mutineer.yml has no id", err.message
    end
  end

  def test_ignore_mapping_unknown_key_is_an_error
    with_config("ignore:\n  - id: abc123def456\n    reasn: typo\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal 'ignore entry 1 in .mutineer.yml has unknown key "reasn" (did you mean "reason"?)', err.message
    end
  end

  def test_ignore_that_is_not_a_list_is_an_error
    with_config("ignore: 1.5\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal "ignore in .mutineer.yml must be a list", err.message
    end
  end

  def test_ignore_entry_that_is_not_an_id_or_a_mapping_is_an_error
    with_config("ignore:\n  - abc123def456\n  - [nested]\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal "ignore entry 2 in .mutineer.yml is not an id or a mapping", err.message
    end
  end

  def test_ignore_mapping_reason_that_is_not_text_is_an_error
    with_config("ignore:\n  - id: abc123def456\n    reason: 42\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal "ignore entry 1 in .mutineer.yml reason must be text", err.message
    end
  end

  # #27: test_command is accepted from the config file (snake_case key) and
  # resolves onto the Config; an explicit CLI value wins over the file.
  def test_from_file_accepts_test_command
    with_config("test_command: bundle exec rails test %{files}\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ test_command: "bundle exec rails test %{files}" }, @hash)
      assert_equal "bundle exec rails test %{files}", Config.resolve({}, @hash).test_command
    end
  end

  def test_cli_test_command_overrides_file
    with_config("test_command: from_file %{files}\n") do |path|
      capture_io { @hash = Config.from_file(path) }
      cfg = Config.resolve({ test_command: "from_cli %{files}" }, @hash)
      assert_equal "from_cli %{files}", cfg.test_command
    end
  end

  # --no-since marks :since explicit with a nil value, so a .mutineer.yml
  # `since:` key must NOT refill it (a typed no beats the file).
  def test_no_since_beats_file_since
    with_config("since: origin/main\n") do |path|
      capture_io { @hash = Config.from_file(path) }
      assert_nil Config.resolve({ since: nil }, @hash).since
      assert_equal "origin/main", Config.resolve({}, @hash).since, "without the flag the file still wins"
    end
  end

  # `since: false` normalizes to nil: a raw false would skip scoping in the
  # runner but still mark the JSON report scoped, silently disabling the
  # baseline score-drop gate on a full run.
  def test_since_false_normalizes_to_nil
    with_config("since: false\n") do |path|
      capture_io { @hash = Config.from_file(path) }
      assert_nil Config.resolve({}, @hash).since
    end
  end

  def test_from_file_rejects_a_blank_since
    ["since: \"\"\n", "since:\n", "since: \"  \"\n"].each do |yaml|
      with_config(yaml) do |path|
        err = assert_raises(Mutineer::ConfigError, yaml) { Config.from_file(path) }
        assert_match(/\A\.mutineer\.yml: since must be a git ref, not blank/, err.message)
      end
    end
  end

  # --- framework: explicit value, config file, and auto-detect ---

  def test_from_file_accepts_framework
    with_config("framework: rspec\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ framework: "rspec" }, @hash)
      cfg = Config.resolve({}, @hash)
      assert_equal "rspec", cfg.framework
    end
  end

  # #8: --verbose is a plain boolean field, parsed from YAML and defaulting false.
  def test_from_file_accepts_verbose
    with_config("verbose: true\n") do |path|
      out, err = capture_io { @hash = Config.from_file(path) }
      assert_empty out
      assert_empty err
      assert_equal({ verbose: true }, @hash)
      assert_equal true, Config.resolve({}, @hash).verbose
    end
  end

  def test_verbose_defaults_to_false
    assert_equal false, Config.new.verbose
    assert_equal false, Config.resolve({}, {}).verbose
  end

  # #553: unset means "on for a --since run with no gate", so the default is
  # nil, not false. A written false or true stays as written.
  def test_since_paired_tests_defaults_to_nil
    assert_nil Config.new.since_paired_tests
    assert_nil Config.resolve({}, {}).since_paired_tests
    assert_equal false, Config.resolve({}, { since_paired_tests: false }).since_paired_tests
  end

  def test_resolve_verbose_from_cli
    assert_equal true, Config.resolve({ verbose: true }, {}).verbose
  end

  # Minitest --rails uses the daemon and the processor count.
  def test_resolve_rails_defaults_to_the_daemon
    cfg = Config.resolve({ rails: true, tests: ["test/a_test.rb"] }, {})
    assert cfg.daemon
    assert cfg.daemon_by_default?
    assert_equal Etc.nprocessors, cfg.jobs
    assert_equal "reload", cfg.strategy
    refute cfg.explicit?(:daemon)
  end

  def test_resolve_rails_jobs_one_stays_a_serial_daemon
    cfg = Config.resolve({ rails: true, jobs: 1, tests: ["test/a_test.rb"] }, {})
    assert cfg.daemon_by_default?
    assert_equal 1, cfg.jobs
    assert_equal "reload", cfg.strategy
  end

  def test_resolve_rails_keeps_an_explicit_job_count_on_the_default_daemon
    cfg = Config.resolve({ rails: true, jobs: 4, tests: ["test/a_test.rb"] }, {})
    assert cfg.daemon
    assert_equal 4, cfg.jobs
  end

  # A no-daemon --rails run shares one test database, so it runs one worker.
  def test_resolve_no_daemon_rails_forces_serial_even_when_jobs_explicit
    cfg = Config.resolve({ rails: true, daemon: false, jobs: 4 }, {})
    assert_equal 1, cfg.jobs
    assert_equal 4, cfg.jobs_before_in_process
  end

  def test_resolve_rails_daemon_keeps_explicit_jobs
    cfg = Config.resolve({ rails: true, daemon: true, jobs: 4 }, {})
    assert_equal 4, cfg.jobs
  end

  def test_resolve_auto_detects_rspec_from_spec_test_names
    cfg = Config.resolve({ tests: ["foo_spec.rb", "bar_spec.rb"] }, {})
    assert_equal "rspec", cfg.framework
  end

  def test_resolve_defaults_minitest_for_test_names
    cfg = Config.resolve({ tests: ["foo_test.rb", "bar_test.rb"] }, {})
    assert_equal "minitest", cfg.framework
  end

  def test_resolve_defaults_minitest_when_ambiguous_or_empty
    assert_equal "minitest", Config.resolve({}, {}).framework
    # tie (1 spec, 1 test) is not a majority -> minitest
    assert_equal "minitest", Config.resolve({ tests: ["a_spec.rb", "b_test.rb"] }, {}).framework
  end

  def test_explicit_framework_wins_over_autodetect
    cfg = Config.resolve({ framework: "minitest", tests: ["a_spec.rb", "b_spec.rb"] }, {})
    assert_equal "minitest", cfg.framework
  end

  # R8: the lib layer raises a typed error rather than calling exit (which would
  # kill an embedding host). The CLI maps it to exit 2.
  def test_from_file_malformed_yaml_raises_config_error
    with_config("operators: [\n") do |path|
      assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
    end
  end

  # --- provenance is derived from the layers, not tracked by hand (#103) ---

  def test_explicit_reports_keys_from_either_layer_including_false_and_nil
    cfg = Config.resolve({ since: nil }, { rails: false, jobs: 2 })
    %i[since rails jobs].each { |k| assert cfg.explicit?(k), k }
    refute cfg.explicit?(:framework)
    refute cfg.explicit?(:strategy)
  end

  def test_programmatic_config_new_has_no_explicit_keys
    refute Config.new(jobs: 2).explicit?(:jobs)
  end

  def test_rails_sugar_keeps_a_strategy_the_file_wrote
    cfg = Config.resolve({ rails: true }, { strategy: "reload" })
    assert_equal "reload", cfg.strategy
  end

  def test_rails_sugar_reloads_when_nobody_wrote_a_strategy
    cfg = Config.resolve({ rails: true, tests: ["test/a_test.rb"] }, {})
    assert_equal "reload", cfg.strategy
  end

  def test_no_daemon_keeps_redefine_and_one_job
    cfg = Config.resolve({ rails: true, daemon: false, tests: ["test/a_test.rb"] }, {})
    refute cfg.daemon
    refute cfg.daemon_by_default?
    assert_equal "redefine", cfg.strategy
    assert_equal 1, cfg.jobs
  end

  def test_rspec_rails_stays_in_process_with_no_warning
    cfg = nil
    _, err = capture_io { cfg = Config.resolve({ rails: true, tests: ["spec/a_spec.rb"] }, {}) }
    assert_equal "rspec", cfg.framework
    refute cfg.daemon
    assert_equal 1, cfg.jobs
    assert_equal "redefine", cfg.strategy
    assert_empty err
  end

  # Each of these works only in-process, or runs no tests. Config.resolve
  # prints nothing: the CLI warns once, after its last call.
  def test_matrix_coverage_from_and_dry_run_keep_the_daemon_off
    base = { rails: true, tests: ["test/a_test.rb"] }
    [{ matrix: true }, { coverage_from: "coverage.json" }, { dry_run: true }].each do |extra|
      cfg = nil
      _, err = capture_io { cfg = Config.resolve(base.merge(extra), {}) }
      refute cfg.daemon, extra.inspect
      refute cfg.daemon_by_default?, extra.inspect
      assert_equal "redefine", cfg.strategy, extra.inspect
      assert_equal 1, cfg.jobs, extra.inspect
      assert_empty err
    end
  end

  # The daemon runs --fail-fast with one worker (DaemonBackend.execute), so
  # the flag only stops the run early. It does not change the path.
  def test_fail_fast_keeps_the_default_daemon
    cfg = Config.resolve({ rails: true, fail_fast: true, tests: ["test/a_test.rb"] }, {})
    assert cfg.daemon_by_default?
    assert_equal "reload", cfg.strategy
  end

  # A default must not overrule a written choice (D11): no daemon, and no
  # "--daemon uses --strategy reload" warning about a flag nobody wrote.
  def test_a_written_redefine_keeps_the_run_in_process_with_no_daemon_warning
    cfg = nil
    _, err = capture_io do
      cfg = Config.resolve({ rails: true, strategy: "redefine", tests: ["test/order_test.rb"], jobs: 4 }, {})
    end
    refute cfg.daemon
    refute cfg.daemon_by_default?
    assert_equal "redefine", cfg.strategy
    assert_equal 1, cfg.jobs
    assert_empty err
  end

  # The in-process fallback keeps a written strategy.
  def test_in_process_fallback_keeps_reload_when_that_is_what_the_user_wrote
    cfg = Config.resolve({ rails: true, strategy: "reload", tests: ["test/order_test.rb"], jobs: 3 }, {})
    assert cfg.daemon_by_default?
    cfg.use_in_process!
    assert_equal "reload", cfg.strategy
    assert_equal 1, cfg.jobs
    refute cfg.daemon
    refute cfg.daemon_by_default?
  end

  def test_in_process_fallback_uses_redefine_when_nobody_wrote_a_strategy
    cfg = Config.resolve({ rails: true, tests: ["test/a_test.rb"] }, {})
    refute cfg.explicit?(:strategy)
    assert_equal "reload", cfg.strategy
    cfg.use_in_process!
    assert_equal "redefine", cfg.strategy
  end

  # CLI.validate! calls it again after pairing. A second call on the same
  # facts changes nothing.
  def test_apply_rails_defaults_two_times_gives_the_same_config
    [{ rails: true, tests: ["test/a_test.rb"], jobs: 4 }, { rails: true, daemon: false, jobs: 4 },
     { rails: true, tests: ["spec/a_spec.rb"], jobs: 4 }].each do |cli|
      cfg = Config.resolve(cli, {})
      before = [cfg.to_h, cfg.daemon_by_default?, cfg.jobs_before_in_process]
      Config.apply_rails_defaults!(cfg)
      assert_equal before, [cfg.to_h, cfg.daemon_by_default?, cfg.jobs_before_in_process], cli.inspect
    end
  end

  # Pairing found specs: the second call turns the default daemon off.
  def test_a_framework_change_to_rspec_turns_the_default_daemon_off
    cfg = Config.resolve({ rails: true, tests: ["test/a_test.rb"], jobs: 4 }, {})
    assert cfg.daemon_by_default?
    cfg.tests = %w[spec/a_spec.rb spec/b_spec.rb]
    cfg.framework = Config.detect_framework(cfg.tests)
    Config.apply_rails_defaults!(cfg)
    refute cfg.daemon
    refute cfg.daemon_by_default?
    assert_equal "redefine", cfg.strategy
    assert_equal 1, cfg.jobs
  end

  # --test expansion found Minitest files: the second call turns the default
  # daemon on, with the written jobs value back.
  def test_a_framework_change_to_minitest_turns_the_default_daemon_on_with_the_written_jobs
    cfg = Config.resolve({ rails: true, tests: %w[a_spec.rb b_spec.rb test], jobs: 4 }, {})
    refute cfg.daemon
    assert_equal 1, cfg.jobs
    cfg.tests = %w[test/a_test.rb test/b_test.rb test/c_test.rb a_spec.rb b_spec.rb]
    cfg.framework = Config.detect_framework(cfg.tests)
    assert_equal "minitest", cfg.framework
    Config.apply_rails_defaults!(cfg)
    assert cfg.daemon
    assert cfg.daemon_by_default?
    assert_equal 4, cfg.jobs
    assert_equal "reload", cfg.strategy
  end

  # A config built in code keeps the path it was given: CLI.validate! does
  # not derive a default daemon for it (a refusal must exit 3, not fall back).
  def test_validate_keeps_the_path_of_a_programmatic_config
    [true, false].each do |daemon|
      cfg = Config.new(rails: true, daemon: daemon, jobs: 2, framework: "minitest", strategy: "reload",
                       sources: ["app/models/order.rb"], tests: ["test/models/order_test.rb"])
      refute cfg.explicit?(:rails)
      Mutineer::CLI.stub(:validate_paths!, nil) do
        capture_io { Mutineer::CLI.validate!(cfg) }
      end
      assert_equal daemon, cfg.daemon
      refute cfg.daemon_by_default?
      assert_equal 2, cfg.jobs
    end
  end

  # A config built in code writes no keys, so a daemon set there is not the default.
  def test_a_programmatic_daemon_config_is_not_the_default
    cfg = Config.new(rails: true, daemon: true)
    refute cfg.daemon_by_default?
    refute cfg.explicit?(:daemon)
  end

  def test_daemon_from_the_file_is_not_the_default
    cfg = Config.resolve({ rails: true, tests: ["test/a_test.rb"] }, { daemon: true })
    assert cfg.daemon
    refute cfg.daemon_by_default?
    assert cfg.explicit?(:daemon)
  end

  # #745: a daemon written in the file also keeps an RSpec run on the daemon.
  def test_daemon_from_the_file_keeps_an_rspec_run_on_the_daemon
    cfg = Config.resolve({ rails: true, tests: ["spec/a_spec.rb"] }, { daemon: true })
    assert_equal "rspec", cfg.framework
    assert cfg.daemon
  end

  # JobPlan.narrow_tests_for_since narrows a dup of the config. The copy
  # keeps the mark, so the in-process fallback still applies to it.
  def test_dup_keeps_the_default_daemon_mark
    assert Config.resolve({ rails: true, tests: ["test/a_test.rb"] }, {}).dup.daemon_by_default?
  end

  # Every option that has a YAML key: a value typed on the command line beats
  # the file's value. A new option without a row here fails the coverage check,
  # so a forgotten precedence rule shows up as a red test instead of a bug report.
  LAYER_SAMPLES = {
    operators: [%w[arithmetic], %w[comparison]],
    jobs: [3, 5],
    threshold: [70.0, 80.0],
    only: ["a", "b"],
    require_paths: [%w[a.rb], %w[b.rb]],
    boot: ["a", "b"],
    rails: [false, true],
    since: ["main", nil],
    framework: %w[minitest rspec],
    verbose: [false, true],
    ignore: [%w[aaaaaaaaaaaa], %w[bbbbbbbbbbbb]],
    baseline: ["a.json", "b.json"],
    fail_fast: [false, true],
    matrix: [false, true],
    allow_empty: [false, true],
    since_paired_tests: [false, true],
    test_command: ["a %{files}", "b %{files}"],
    daemon: [false, true],
    timeout: [30, 60],
    capture_timeout: [300, 600],
    cache_dir: ["a", "b"],
    shared_databases: [%w[cable], %w[queue]],
    extra_load_paths: [%w[test/support], %w[shared]],
    test_map: [[{ sources: ["a.rb"], tests: ["a_test.rb"] }],
               [{ sources: ["b.rb"], tests: ["b_test.rb"] }]]
  }.freeze

  def test_every_option_with_a_yaml_key_has_a_layer_sample
    fields = Mutineer::CONFIG_OPTIONS.select(&:yaml_key).map(&:field)
    assert_equal fields.sort, LAYER_SAMPLES.keys.sort
  end

  def test_cli_value_beats_file_value_for_every_yaml_option
    LAYER_SAMPLES.each do |field, (file_value, cli_value)|
      cfg = Config.resolve({ field => cli_value }, { field => file_value })
      got = cfg.public_send(field)
      if cli_value.nil?
        assert_nil got, "CLI nil lost for #{field}"
      else
        assert_equal cli_value, got, "CLI value lost for #{field}"
      end
      assert cfg.explicit?(field), "#{field} not reported as explicit"
    end
  end

  def test_file_value_applies_when_the_cli_is_silent_for_every_yaml_option
    LAYER_SAMPLES.each do |field, (file_value, _)|
      cfg = Config.resolve({}, { field => file_value })
      assert_equal file_value, cfg.public_send(field), "file value lost for #{field}"
      assert cfg.explicit?(field), "#{field} not reported as explicit"
    end
  end

  # --- resolve precedence (KTD3) ---

  def test_resolve_cli_wins_over_file
    cfg = Config.resolve({ operators: ["comparison"] }, { operators: ["arithmetic"], jobs: 8 })
    assert_equal ["comparison"], cfg.operators # CLI typed
    assert_equal 8, cfg.jobs                    # filled from file
  end

  def test_resolve_file_fills_gaps
    cfg = Config.resolve({}, { operators: ["arithmetic"], threshold: 70.0 })
    assert_equal ["arithmetic"], cfg.operators
    assert_equal 70.0, cfg.threshold
  end

  def test_resolve_defaults_when_neither
    cfg = Config.resolve({}, {})
    assert_nil cfg.operators            # nil => Runner uses DEFAULT_NAMES
    assert_equal "reload", cfg.strategy
    assert_equal "human", cfg.format
    assert_operator cfg.jobs, :>=, 1    # Etc.nprocessors
  end


  # The jobs warning moved to the CLI (CLI.warn_in_process_rails_jobs).
  def test_resolve_prints_nothing_for_an_in_process_rails_run
    _, err = capture_io { Config.resolve({ rails: true, daemon: false, jobs: 4 }, {}) }
    assert_empty err
  end

  def test_strategy_accepts_full_reload
    config = Mutineer::Config.new(strategy: "full_reload", daemon: true)
    assert_equal "full_reload", config.strategy
    assert_predicate config, :full_reload?
  end

  def test_full_reload_predicate
    assert_predicate Mutineer::Config.new(strategy: "full_reload"), :full_reload?
    refute_predicate Mutineer::Config.new(strategy: "reload"), :full_reload?
    refute_predicate Mutineer::Config.new(strategy: "redefine"), :full_reload?
  end

  def test_check_full_reload_raises_without_the_daemon
    config = Mutineer::Config.new(strategy: "full_reload", daemon: false)
    error = assert_raises(Mutineer::ConfigError) { config.check_full_reload! }
    assert_equal "--strategy full_reload needs --daemon (it reloads the app in each daemon fork)", error.message
    refute_includes error.message, "mutineer:"
    assert_nil Mutineer::Config.new(strategy: "full_reload", daemon: true).check_full_reload!
  end

  def test_check_full_reload_rejects_rspec_on_a_daemon_config
    config = Mutineer::Config.new(strategy: "full_reload", daemon: true, framework: "rspec")
    error = assert_raises(Mutineer::ConfigError) { config.check_full_reload! }
    assert_equal "--strategy full_reload supports only --framework minitest; use --strategy reload for RSpec", error.message
  end

  # An RSpec run with no written daemon has no daemon: name the framework,
  # not a missing --daemon that cannot fix the run.
  def test_check_full_reload_rejects_rspec_before_naming_a_missing_daemon
    config = Mutineer::Config.new(strategy: "full_reload", daemon: false, framework: "rspec")
    error = assert_raises(Mutineer::ConfigError) { config.check_full_reload! }
    assert_equal "--strategy full_reload supports only --framework minitest; use --strategy reload for RSpec", error.message
  end

  def test_config_new_sets_documented_defaults
    cfg = Config.new
    assert_equal [], cfg.sources
    assert_equal [], cfg.tests
    assert_equal 0.0, cfg.threshold
    assert_equal false, cfg.dry_run
    assert_equal false, cfg.capture_only
    assert_equal ".mutineer", cfg.cache_dir
    assert_equal Mutineer::FsPath.read(Dir.pwd), cfg.project_root
    assert_equal ["lib"], cfg.load_paths
    assert_equal Etc.nprocessors, cfg.jobs
    assert_equal "human", cfg.format
    assert_equal "reload", cfg.strategy
    assert_equal [], cfg.require_paths
    assert_equal false, cfg.rails
    assert_equal false, cfg.verbose
    assert_equal [], cfg.ignore
    assert_equal({}, cfg.ignore_reasons)
    assert_equal 0.0, cfg.baseline_epsilon
    assert_equal false, cfg.fail_fast
    assert_equal false, cfg.daemon
    assert_equal false, cfg.matrix
    assert_equal false, cfg.allow_empty
    assert_equal [], cfg.shared_databases
    assert_equal [], cfg.unpaired_sources
    assert_equal({}, cfg.tests_by_source)
    assert_equal [], cfg.test_map
    assert_nil cfg.since_paired_tests # unset: the run decides (#553)
    assert_equal [], cfg.extra_load_paths
    assert_equal "/tmp/custom-root", Config.new(project_root: "/tmp/custom-root").project_root
  end

  def test_origin_and_parse_reject_unknown_options
    assert_equal "ignore", Config.new.origin(:ignore)
    assert_raises(ArgumentError) { Config.new.origin(:nonexistent_option) }
    assert_raises(ArgumentError) { Config.parse(:nonexistent_option, 1) }
  end

  def test_resolve_rails_defaults_boot_and_stays_quiet_when_jobs_is_one
    cfg = nil
    _, err = capture_io { cfg = Config.resolve({ rails: true, jobs: 1 }, {}) }
    assert_equal "config/environment", cfg.boot
    assert_equal "reload", cfg.strategy
    assert_equal 1, cfg.jobs
    assert_empty err

    custom = nil
    capture_io { custom = Config.resolve({ rails: true, boot: "config/custom" }, {}) }
    assert_equal "config/custom", custom.boot
  end

  def test_detect_framework_accepts_nil_or_a_single_path
    assert_equal "minitest", Config.detect_framework(nil)
    assert_equal "rspec", Config.detect_framework("spec/models/user_spec.rb")
    assert_equal "minitest", Config.detect_framework("test/models/user_test.rb")
  end

  def test_parse_test_map_reports_entry_numbers_missing_keys_and_non_string_patterns
    err = assert_raises(Mutineer::ConfigError) { Config.parse(:test_map, "plain") }
    assert_match(/\A\.mutineer\.yml: tests must be a list/, err.message)

    with_config("tests:\n  - tests: a_test.rb\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal ".mutineer.yml: tests entry 1 is missing sources", err.message
    end

    yaml = <<~YAML
      tests:
        - sources: lib/a.rb
          tests: test/a_test.rb
        - sources: lib/b.rb
    YAML
    with_config(yaml) do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_equal ".mutineer.yml: tests entry 2 is missing tests", err.message
    end

    with_config("tests:\n  - sources: [42]\n    tests: test/a_test.rb\n") do |path|
      err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
      assert_includes err.message, ".mutineer.yml: tests entry 1 sources pattern must be a string"
    end
  end

  def test_ignore_list_deduplicates_skips_blanks_accepts_single_mapping_and_rejects_invalid_entries
    err = assert_raises(Mutineer::ConfigError) { Config.parse(:ignore, true) }
    assert_equal "ignore in .mutineer.yml must be a list", err.message

    yaml = <<~YAML
      ignore:
        - ""
        - abc123def456
        - abc123def456
        - id: def456abc123
        - id: 112233445566
          reason: "   "
    YAML
    with_config(yaml) do |path|
      hash = nil
      _, err = capture_io { hash = Config.from_file(path) }
      assert_empty err
      assert_equal %w[abc123def456 def456abc123 112233445566], hash[:ignore]
      assert_equal({}, hash[:ignore_reasons])
    end

    with_config("ignore:\n  id: abc123def456\n  reason: equivalent\n") do |path|
      hash = nil
      _, err = capture_io { hash = Config.from_file(path) }
      assert_empty err
      assert_equal ["abc123def456"], hash[:ignore]
      assert_equal({ "abc123def456" => "equivalent" }, hash[:ignore_reasons])
    end

    { "- true" => "ignore entry 2 in .mutineer.yml is not an id or a mapping",
      "- {id: abc123def456, reason: 123}" => "ignore entry 2 in .mutineer.yml reason must be text" }.each do |entry, message|
      with_config("ignore:\n  - 998877665544\n  #{entry}\n") do |path|
        err = assert_raises(Mutineer::ConfigError) { Config.from_file(path) }
        assert_includes err.message, message
      end
    end
  end

  private

  def with_config(yaml)
    Dir.mktmpdir do |root|
      path = File.join(root, ".mutineer.yml")
      File.write(path, yaml)
      yield path
    end
  end
end
