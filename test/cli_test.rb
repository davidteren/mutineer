# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "open3"
require "tmpdir"
require "fileutils"
require "json"

# Drives bin/mutineer as a real subprocess so flag parsing, validation exit codes,
# and --list-operators are exercised end to end.
class CliTest < Minitest::Test
  ROOT     = File.expand_path("..", __dir__)
  BIN      = File.join(ROOT, "bin", "mutineer")
  FIXTURES = File.expand_path("fixtures", __dir__)
  # One frame of a Ruby backtrace.
  BACKTRACE_LINE = /\.rb:\d+:in /

  def mutineer(*args, chdir: Dir.tmpdir, env: {})
    Open3.capture3(env, RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN, *args, chdir: chdir)
  end

  # An isolated project dir with the calculator fixtures copied in, so the run is
  # real but the .mutineer cache lands in the temp dir, never the repo.
  # The [mutineer] old-format ignore warnings in a stderr capture (2.0: an
  # old id matches nothing, and the warning names `mutineer migrate`).
  # The unmatched-entry warning starts the same way and is not one of these.
  def legacy_warnings(err)
    err.lines.grep(/\A\[mutineer\] \d+ ignore entr/)
  end

  # The one stderr line for every 1.x ignore id in a run (#508).
  def old_id_line(ids)
    list = Array(ids)
    noun = list.size == 1 ? "1 ignore entry is a Mutineer 1.x id" : "#{list.size} ignore entries are Mutineer 1.x ids"
    "[mutineer] #{noun}: #{list.join(', ')}. Mutineer 2.0 does not match them, " \
      "so the mutants they ignored now run. Run `mutineer migrate` with the sources and --operators " \
      "of this run to rewrite them.\n"
  end

  # The [mutineer] warning for an ignore entry that matched no mutant (#377).
  def unmatched_warnings(err)
    err.lines.grep(/\A\[mutineer\] ignore entry .* matched no mutant/)
  end

  # The [mutineer] run-root mismatch warning in a stderr capture.
  def root_warnings(err)
    err.lines.grep(/\A\[mutineer\] loaded .*\.mutineer\.yml/)
  end

  # Ids are relative to the run directory (#126). A run from a subdirectory
  # still finds the parent's .mutineer.yml by walking up, so its ignore ids
  # would silently stop matching; the CLI must say so once.
  def test_run_from_a_subdirectory_of_the_config_warns_once
    Dir.mktmpdir("mutineer-root") do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      sub = File.join(proj, "sub")
      FileUtils.mkdir_p(sub)
      _out, err, = mutineer("run", "--dry-run", "nothing.rb", chdir: sub)
      assert_equal 1, root_warnings(err).size, "expected one run-root warning, got: #{err}"
      assert_includes err, File.realpath(proj)
    end
  end

  # A ~/.mutineer.yml is a personal default, not a project root: running from
  # any project below home must not warn to "run from home".
  def test_home_level_config_does_not_warn
    Dir.mktmpdir("mutineer-home") do |home|
      File.write(File.join(home, ".mutineer.yml"), "threshold: 0\n")
      proj = File.join(home, "proj")
      FileUtils.mkdir_p(proj)
      _out, err, = Open3.capture3({ "HOME" => home }, RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN,
                                  "run", "--dry-run", "nothing.rb", chdir: proj)
      assert_empty root_warnings(err), "a home-level config must not warn, got: #{err}"
    end
  end

  def test_run_from_the_config_directory_does_not_warn
    Dir.mktmpdir("mutineer-root") do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      _out, err, = mutineer("run", "--dry-run", "nothing.rb", chdir: proj)
      assert_empty root_warnings(err), "no run-root warning expected, got: #{err}"
    end
  end

  # [old-format id, new id] of the first arithmetic mutant in proj/calculator.rb.
  def calculator_ids(proj)
    path = File.join(proj, "calculator.rb")
    source = File.read(path)
    subject = Mutineer::Project.discover([path]).find { |s| Mutineer::Mutators::Arithmetic.new.mutations_for(s, source).any? }
    mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
    [Mutineer::MutantId.legacy_for(subject, mutation, source, path: "calculator.rb"),
     Mutineer::MutantId.for(subject, mutation, source, path: "calculator.rb")]
  end

  # [old id, new id] for the first arithmetic mutant of each calculator method.
  def arithmetic_id_pairs(proj)
    path = File.join(proj, "calculator.rb")
    source = File.read(path)
    Mutineer::Project.discover([path]).filter_map do |subject|
      mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
      next unless mutation

      [Mutineer::MutantId.legacy_for(subject, mutation, source, path: "calculator.rb"),
       Mutineer::MutantId.for(subject, mutation, source, path: "calculator.rb")]
    end
  end

  # A parsed JSON report without its wall-clock values (#495): the top-level
  # `timing` and each entry's `seconds`. Two runs with the same results then
  # compare equal.
  def without_wall_clock(json)
    doc = JSON.parse(json)
    doc.delete("timing")
    doc.each_value { |v| v.each { |row| row.delete("seconds") if row.is_a?(Hash) } if v.is_a?(Array) }
    doc
  end

  def with_project
    Dir.mktmpdir("mutineer-proj") do |proj|
      %w[calculator.rb calculator_strong_test.rb calculator_weak_test.rb].each do |f|
        FileUtils.cp(File.join(FIXTURES, f), File.join(proj, f))
      end
      yield proj
    end
  end

  def init_git_project(proj)
    [%w[init -q], %w[config user.email t@t], %w[config user.name t],
     %w[add .], %w[commit -qm base]].each do |args|
      assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
    end
  end

  # #303: with LC_ALL=C Ruby reads files as US-ASCII. A source line with a
  # non-ASCII character must still run, report, and gate on a baseline.
  def test_non_ascii_source_runs_and_gates_under_an_ascii_locale
    with_project do |proj|
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub("    a + b\n", "    a + b # caf\u00e9\n"))
      env = { "LC_ALL" => "C", "LANG" => nil }
      run = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--operators", "arithmetic", "--jobs", "1"]
      ruby = [RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN]

      # binmode: this test process may run under an ASCII locale too.
      out, err, status = Open3.capture3(env, *ruby, *run, "--format", "json", chdir: proj, binmode: true)
      assert_equal 0, status.exitstatus, err
      File.write(File.join(proj, "base.json"), out)
      assert_includes JSON.parse(out)["survivors"].map { |s| s["diff"] }.join, "caf\u00e9"

      _, err, status = Open3.capture3(env, *ruby, *run, "--baseline", "base.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
    end
  end

  def test_triage_without_a_reason_is_usage_not_an_unknown_command
    _, err, status = mutineer("triage", "report.json", "--all")
    assert_equal 2, status.exitstatus
    assert_includes err, "--reason"
    refute_includes err, "unknown command"
  end

  def test_list_operators_shows_default_and_disabled
    out, _, status = mutineer("--list-operators")
    assert_equal 0, status.exitstatus
    assert_match(/arithmetic\s+tier 1\s+default/, out)
    assert_match(/return_nil\s+tier 2\s+disabled/, out)
    assert_match(/literal_mutation\s+tier 2\s+disabled/, out)
    assert_match(/condition_negation\s+tier 2\s+disabled/, out)
  end

  # init --rails writes rails: true. That line sets a boot file and strategy redefine.
  # The class-body sample then exits 2 until that line is commented out.
  def test_test_command_with_rails_true_in_the_config_exits_two
    Dir.mktmpdir("mutineer-rails-cmd") do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "rails: true\n")
      _, err, status = mutineer("run", "x.rb", "--test", "t.rb",
                                "--test-command", "bundle exec rails test %{files}", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "cannot be combined with --boot/--rails"
    end
  end

  # AE4 (#397): a macro operator without --test-command exits 2 before anything runs.
  def test_macro_operator_without_test_command_is_a_usage_error
    Dir.mktmpdir("mutineer-macro-cli") do |dir|
      File.write(File.join(dir, "card.rb"), "class Card\n  validates :name, presence: true\nend\n")
      _, err, status = mutineer("run", "card.rb", "--operators", "macro_removal", chdir: dir)
      assert_equal 2, status.exitstatus, err
      err.each_line { |line| assert_match(/\Amutineer:/, line, line) }
      assert_includes err, "--test-command"
      assert_includes err, "--strategy full_reload"
      assert_includes err, "remove both names from --operators."
      refute Dir.exist?(File.join(dir, ".mutineer")), "nothing ran"
    end
  end

  def test_a_dry_run_applies_the_macro_check
    Dir.mktmpdir("mutineer-macro-dry") do |dir|
      File.write(File.join(dir, "widget.rb"), <<~RUBY)
        class Widget
          validates :name, presence: true
          has_many :parts, dependent: :destroy
        end
      RUBY
      _, err, status = mutineer("run", "widget.rb", "--dry-run", "--operators", "macro_removal", chdir: dir)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "need --test-command"
      out, err, status = mutineer("run", "widget.rb", "--dry-run", "--operators", "macro_removal",
                                  "--test-command", "bundle exec rspec %{files}", chdir: dir)
      assert_equal 0, status.exitstatus, err
      assert_equal 2, out.scan("[macro_removal]").size, out
    end
  end

  def test_a_daemon_dry_run_with_no_test_omits_the_macro_file_count
    Dir.mktmpdir("mutineer-macro-dry-daemon") do |dir|
      File.write(File.join(dir, "card.rb"), "class Card\n  validates :name, presence: true\nend\n")
      File.write(File.join(dir, "boot.rb"), "\n")
      _out, err, status = mutineer("run", "card.rb", "--dry-run", "--daemon", "--boot", "boot.rb",
                                   "--strategy", "full_reload", "--operators", "macro_removal", chdir: dir)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "1 macro mutant (macro_removal): it runs the test files of the run, except a failed capture"
      refute_includes err, "0 here"
      refute_includes err, ", 0"
      assert_equal 1, err.lines.grep(/\A\[mutineer\] \d+ macro mutant/).size, err
    end
  end

  # A dry run that already holds pairing rows names the same tests a real run
  # would boot, not the list from before `--since` (#397).
  def test_a_daemon_dry_run_notice_uses_the_narrowed_since_tests
    Dir.mktmpdir("mutineer-macro-dry-since") do |dir|
      source = File.join(dir, "card.rb")
      File.write(source, "class Card\n  validates :name, presence: true\nend\n")
      File.write(File.join(dir, "boot.rb"), "\n")
      kept = File.join(dir, "kept_test.rb")
      other = File.join(dir, "other_test.rb")
      File.write(kept, "class T; end\n")
      File.write(other, "class T; end\n")
      config = Mutineer::Config.new(
        sources: [source], tests: [kept, other], project_root: dir,
        operators: %w[macro_removal], daemon: true, boot: "boot.rb",
        strategy: "full_reload", framework: "minitest", since: "HEAD",
        since_paired_tests: true, dry_run: true
      )
      config.tests_by_source = { source => [kept] }
      pass = lambda { |jobs, ignored, *_rest, **_kwargs|
        [jobs, ignored, jobs.size]
      }
      _out, err = capture_io do
        status = nil
        Mutineer::JobPlan.stub(:scope_since, pass) do
          status = assert_raises(SystemExit) { Mutineer::CLI.dry_run(config) }
        end
        assert_equal 0, status.status
      end
      assert_includes err, "the one test file of the run"
      refute_includes err, "2 test files"
    end
  end

  def test_runs_without_macro_operators_are_unchanged
    Dir.mktmpdir("mutineer-macro-default") do |dir|
      File.write(File.join(dir, "plain.rb"), "class Card\n  def total(a, b)\n    a + b\n  end\nend\n")
      File.write(File.join(dir, "card.rb"),
                 "class Card\n  validates :name, presence: true\n  def total(a, b)\n    a + b\n  end\nend\n")
      plain_out, plain_err, plain_status = mutineer("run", "plain.rb", "--dry-run", chdir: dir)
      out, err, status = mutineer("run", "card.rb", "--dry-run", chdir: dir)
      assert_equal 0, plain_status.exitstatus, plain_err
      assert_equal 0, status.exitstatus, err
      assert_equal plain_err, err
      refute_includes out, "macro_"
      assert_equal plain_out.scan("[arithmetic]").size, out.scan("[arithmetic]").size
    end
  end

  def test_list_operators_marks_macro_operators
    out, _, status = mutineer("--list-operators")
    assert_equal 0, status.exitstatus
    assert_match(/macro_removal\s+tier 3\s+disabled.*needs --test-command, or --daemon --strategy full_reload on Minitest/, out)
    assert_match(/macro_option_removal\s+tier 3\s+disabled.*needs --test-command, or --daemon --strategy full_reload on Minitest/, out)
  end

  # An --only that names a macro matches nothing without a macro operator, so
  # the empty-run text says which operator to add (#397).
  def test_empty_run_with_a_macro_only_names_the_macro_operators
    Dir.mktmpdir("mutineer-macro-only") do |dir|
      File.write(File.join(dir, "card.rb"),
                 "class Card\n  has_many :parts\n  def total(a, b)\n    a + b\n  end\nend\n")
      File.write(File.join(dir, "card_test.rb"), "true\n")
      # A real run exits 3; a dry run says so and exits 0.
      [[[], 3], [["--dry-run"], 0]].each do |extra, code|
        _, err, status = mutineer("run", "card.rb", "--test", "card_test.rb", "--only", "Card.has_many(:parts)",
                                  "--test-command", "ruby %{files}", *extra, chdir: dir)
        assert_equal code, status.exitstatus, err
        assert_includes err, "add macro_removal or macro_option_removal to --operators"
      end
      assert_nil Mutineer::CLI.macro_only_hint(Mutineer::Config.new(only: "Card#total"))
      assert_nil Mutineer::CLI.macro_only_hint(Mutineer::Config.new(only: "Card.has_many(:parts)",
                                                                    operators: %w[macro_removal]))
    end
  end

  def test_tier2_hint_never_names_a_macro_operator
    refute_includes Mutineer::CLI.tier2_hint(nil), "macro_"
  end

  # C7: every flag/usage failure exits 2 (usage), distinct from exit 1 (tests too
  # weak) and exit 0 (success).
  def test_jobs_zero_exits_two
    _, err, status = mutineer("run", "x.rb", "--jobs", "0")
    assert_equal 2, status.exitstatus
    assert_includes err, "--jobs must be a positive integer, digits only"
  end

  # #105: a fractional or non-integer --jobs is a usage error, never rounded down.
  def test_fractional_jobs_exits_two
    _, err, status = mutineer("run", "x.rb", "--jobs", "1.9")
    assert_equal 2, status.exitstatus
    assert_includes err, %(--jobs must be a positive integer, digits only (got: "1.9"))
  end

  # #105: the same rule applies to a .mutineer.yml `jobs:` key, with the file named.
  def test_config_file_bad_jobs_exits_two_without_backtrace
    ["1.9", "true", "0"].each do |bad|
      with_project do |proj|
        File.write(File.join(proj, ".mutineer.yml"), "jobs: #{bad}\n")
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
        assert_equal 2, status.exitstatus, "jobs: #{bad}"
        assert_includes err, ".mutineer.yml: jobs must be a positive integer, digits only"
        refute_match(/\.rb:\d+:in /, err, "no backtrace for jobs: #{bad}")
      end
    end
  end

  def test_cache_dir_holds_the_coverage_cache
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--cache-dir", "tmp/run-a", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_path_exists File.join(proj, "tmp/run-a/coverage.json")
      refute_path_exists File.join(proj, ".mutineer")
    end
  end

  # #739: the three settings that cannot go with --capture-only exit 2, and
  # each message names where the setting was written.
  def test_capture_only_usage_errors_exit_two
    with_project do |proj|
      base = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only"]
      { ["--dry-run"] => "--dry-run (a dry run captures no coverage)",
        ["--test-command", "ruby %{files}"] => "--test-command (that backend builds no coverage map)",
        ["--boot", "calculator.rb", "--coverage-from", "x/coverage.json"] =>
          "--coverage-from (the run would reuse that map, not capture one)" }
        .each do |extra, tail|
          _, err, status = mutineer(*base, *extra, chdir: proj)
          assert_equal 2, status.exitstatus, "#{extra.first}: #{err}"
          assert_equal "mutineer: --capture-only cannot be combined with #{tail}\n", err
        end
      File.write(File.join(proj, ".mutineer.yml"), "test_command: \"ruby %{files}\"\n")
      _, err, status = mutineer(*base, chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "mutineer: --capture-only cannot be combined with test_command in .mutineer.yml " \
                           "(that backend builds no coverage map)"
      refute_path_exists File.join(proj, ".mutineer/coverage.json")
    end
  end

  # #739: each typed flag a capture-only run ignores gets one line, and the
  # checks of an ignored --baseline, --output or --since do not exit 2.
  def test_capture_only_warns_once_for_each_ignored_flag
    with_project do |proj|
      init_git_project(proj)
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only",
                                "--threshold", "80", "--baseline", "missing.json", "--since", "HEAD~1",
                                "--only", "x", "--fail-fast", "--matrix", "--output", "no_such_dir/r.json",
                                "--since-paired-tests", "--baseline-epsilon", "0.5", "--timeout", "5",
                                "--operators", "arithmetic", "--allow-empty", "--jobs", "2",
                                chdir: proj)
      assert_equal 0, status.exitstatus, err
      %w[--threshold --baseline --since --only --fail-fast --matrix --output --since-paired-tests
         --baseline-epsilon --timeout --operators --allow-empty --jobs].each do |flag|
        line = "[mutineer] #{flag} has no effect with --capture-only (no mutant runs); ignoring it."
        assert_equal 1, err.lines.count { |l| l.chomp == line }, "#{flag}: #{err}"
      end
      assert_path_exists File.join(proj, ".mutineer/coverage.json")
      refute_path_exists File.join(proj, "no_such_dir")
    end
  end

  # #739: a setting from .mutineer.yml is not a typed flag, so it gets no line.
  def test_capture_only_does_not_warn_for_config_file_keys
    with_project do |proj|
      init_git_project(proj)
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 80\nsince: HEAD\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only",
                                chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_match(/has no effect with --capture-only/, err)
    end
  end

  # #739: a capture-only run saves the map, prints one stderr line, and
  # leaves stdout empty.
  def test_capture_only_saves_the_map_and_prints_nothing_on_stdout
    with_project do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only",
                                  chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_empty out
      assert_path_exists File.join(proj, ".mutineer/coverage.json")
      assert_includes err, "[mutineer] coverage map saved to .mutineer/coverage.json. No mutant ran.\n"
      refute_match(/^mutineer: /, err)
    end
  end

  # #739: no mutant runs. The weak suite leaves survivors, so a normal run
  # exits 1; the capture-only run of the same command exits 0 and writes no report.
  def test_capture_only_runs_no_mutant_and_writes_no_report
    with_project do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--format", "json",
              "--output", "r.json", "--threshold", "100"]
      out, err, status = mutineer(*args, "--capture-only", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_empty out
      refute_path_exists File.join(proj, "r.json")
      refute_match(/--format has no effect/, err)
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 1, status.exitstatus, err
      assert_path_exists File.join(proj, "r.json")
    end
  end

  # #739: the recipe. A capture-only run saves the map that the next full run
  # with the same arguments reuses whole, with --jobs, --baseline and --output.
  # With `-I .` the cache digest hashes the project folder, so the baseline
  # and the report must stay own files under --capture-only (#766 review).
  def test_capture_only_map_is_a_full_cache_hit_for_the_next_run
    with_project do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--jobs", "2",
              "--baseline", "b.json", "--output", "r.json", "--format", "json", "-I", "."]
      init_git_project(proj)
      # Untracked report files, as in CI: a baseline from a run with another
      # cache (so that run leaves no map here) and an old report.
      _, err, = mutineer(*args.first(4), "--format", "json", "--output", "b.json", "--cache-dir", "other", chdir: proj)
      assert_path_exists File.join(proj, "b.json"), err
      FileUtils.rm_rf(File.join(proj, "other"))
      File.write(File.join(proj, "r.json"), "{}\n")
      _, err, status = mutineer(*args, "--capture-only", chdir: proj)
      assert_equal 0, status.exitstatus, err
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_match(/capturing every test/, err)
      refute_match(/coverage capture/, err)
    end
  end

  # #739: a red suite saves no map and exits 3.
  def test_capture_only_with_a_red_suite_exits_three_and_saves_no_map
    with_project do |proj|
      File.write(File.join(proj, "calculator_red_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calculator"
        class CalculatorRedTest < Minitest::Test
          def test_add = assert_equal(6, Calculator.new.add(2, 3))
        end
      RUBY
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_red_test.rb", "--capture-only",
                                "--cache-dir", "fresh", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_match(/^mutineer: the unmutated suite is not green/, err)
      refute_path_exists File.join(proj, "fresh/coverage.json")
      refute_match(/coverage map saved/, err)
    end
  end

  # #739: --since is ignored, so the map covers a source the commit range
  # does not touch.
  def test_capture_only_with_since_captures_every_source
    with_project do |proj|
      File.write(File.join(proj, "other.rb"), "class Other\n  def one = 1\nend\n")
      File.write(File.join(proj, "other_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "other"
        class OtherTest < Minitest::Test
          def test_one = assert_equal(1, Other.new.one)
        end
      RUBY
      init_git_project(proj)
      _, err, status = mutineer("run", "calculator.rb", "other.rb", "--test", "calculator_strong_test.rb",
                                "--test", "other_test.rb", "--capture-only", "--since", "HEAD", chdir: proj)
      assert_equal 0, status.exitstatus, err
      map = File.read(File.join(proj, ".mutineer/coverage.json"))
      assert_includes map, "calculator.rb"
      assert_includes map, "other.rb"
    end
  end

  # #739: the Action reads settings with `mutineer config` and the extra-args
  # value, so the flag must not break that command.
  def test_config_accepts_capture_only
    out, err, status = mutineer("config", "cache_dir", "--cache-dir", "tmp/c", "--capture-only")
    assert_equal 0, status.exitstatus, err
    assert_equal "tmp/c\n", out
  end

  # #739: a library caller gets an empty result and the capture_only extra.
  def test_runner_capture_only_returns_an_empty_result
    with_project do |proj|
      config = Mutineer::Config.new(sources: ["calculator.rb"], tests: ["calculator_strong_test.rb"],
                                    project_root: proj, jobs: 1, capture_only: true)
      aggregate, source_map, extras = Dir.chdir(proj) { Mutineer::Runner.execute(config) }
      assert_equal 0, aggregate.total
      assert_empty source_map
      assert_equal({ capture_only: true, failed_test_files: [] }, extras)
      assert_path_exists File.join(proj, ".mutineer/coverage.json")
    end
  end

  # #739 review: a library caller of CLI.run gets the same guard as the argv
  # path. With since set, the capture still runs and covers every source.
  def test_cli_run_capture_only_with_since_captures_the_map
    with_project do |proj|
      init_git_project(proj)
      config = Mutineer::Config.new(sources: ["calculator.rb"], tests: ["calculator_strong_test.rb"],
                                    project_root: proj, jobs: 1, capture_only: true, since: "HEAD")
      _, err = capture_io do
        error = assert_raises(SystemExit) { Dir.chdir(proj) { Mutineer::CLI.run(config) } }
        assert_equal 0, error.status
      end
      assert_includes err, "[mutineer] coverage map saved to .mutineer/coverage.json. No mutant ran."
      assert_includes File.read(File.join(proj, ".mutineer/coverage.json")), "calculator.rb"
    end
  end

  # #739 review: CLI.run with test_command and capture_only exits 2 before
  # any mutant runs, and Runner.execute refuses it too.
  def test_cli_run_capture_only_with_test_command_exits_two
    with_project do |proj|
      config = Mutineer::Config.new(sources: ["calculator.rb"], tests: ["calculator_strong_test.rb"],
                                    project_root: proj, jobs: 1, capture_only: true,
                                    test_command: "ruby %{files}")
      _, err = capture_io do
        error = assert_raises(SystemExit) { Dir.chdir(proj) { Mutineer::CLI.run(config) } }
        assert_equal 2, error.status
      end
      assert_includes err, "mutineer: --capture-only cannot be combined with --test-command"
      refute_match(/coverage map saved/, err)
      config.capture_only = true
      assert_raises(Mutineer::ConfigError) { Dir.chdir(proj) { Mutineer::Runner.execute(config) } }
      # The sibling: a --coverage-from that an in-process boot run would reuse.
      config.test_command = nil
      config.boot = "calculator.rb"
      config.coverage_from = "x/coverage.json"
      assert_raises(Mutineer::ConfigError) { Dir.chdir(proj) { Mutineer::Runner.execute(config) } }
    end
  end

  # #739 review: a test file that fails to load leaves a map that lacks its
  # lines, so the capture exits 3, names the file, and prints no saved line.
  def test_capture_only_with_a_test_file_that_fails_to_load_exits_three
    with_project do |proj|
      File.write(File.join(proj, "broken_test.rb"), "raise 'boom at load'\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--test", "broken_test.rb", "--capture-only", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_match(/--capture-only: the capture failed for broken_test\.rb/, err)
      refute_match(/coverage map saved/, err)
      # #766 review: the run deletes the incomplete map it saved, so a later
      # --coverage-from cannot reuse it as complete.
      refute_path_exists File.join(proj, ".mutineer/coverage.json")
    end
  end

  # #766 review: a missing require file stays a usage error, and an unknown
  # operator, which the run ignores, does not stop the capture.
  def test_capture_only_keeps_exit_two_for_a_missing_require_and_ignores_operators
    with_project do |proj|
      # A missing file inside the cache folder is not the map save either.
      %w[missing.rb .mutineer/missing.rb].each do |file|
        File.write(File.join(proj, ".mutineer.yml"), "require: [#{file}]\n")
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only", chdir: proj)
        assert_equal 2, status.exitstatus, err
        assert_includes err, file
        refute_match(/could not read or save the coverage map/, err)
      end
      FileUtils.rm(File.join(proj, ".mutineer.yml"))
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only",
                                "--operators", "no_such_operator", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] --operators has no effect with --capture-only (no mutant runs); ignoring it."
    end
  end

  # #766 review: a cache folder the run cannot write is a failed capture
  # (exit 3), not a usage error (exit 2).
  def test_capture_only_exits_three_when_the_map_cannot_be_saved
    skip "root can write a read-only folder" if Process.uid.zero?
    with_project do |proj|
      cache = File.join(proj, "ro_cache")
      FileUtils.mkdir_p(cache)
      File.chmod(0o555, cache)
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only",
                                "--cache-dir", "ro_cache", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_match(/^mutineer: --capture-only could not read or save the coverage map: /, err)
      refute_match(/coverage map saved/, err)
      # A cache folder whose parent cannot be written: the error names the parent.
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--capture-only",
                                "--cache-dir", "ro_cache/x/.mutineer", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_match(/^mutineer: --capture-only could not read or save the coverage map: /, err)
    ensure
      File.chmod(0o755, cache) if cache && File.directory?(cache)
    end
  end

  # #739 review: a capture-only run with no test file exits 2 at the CLI's
  # test check, and the hint leaves out --dry-run, which cannot go with
  # --capture-only. Argv input exits earlier (no test found), so call execute.
  def test_capture_only_without_a_test_exits_two_without_the_dry_run_hint
    with_project do |proj|
      config = Mutineer::Config.new(sources: ["calculator.rb"], tests: [], project_root: proj, capture_only: true)
      _, err = capture_io do
        error = assert_raises(SystemExit) { Mutineer::CLI.execute(config) }
        assert_equal 2, error.status
      end
      assert_equal "mutineer: run requires at least one --test file\n", err
      config.capture_only = false
      _, err = capture_io { assert_raises(SystemExit) { Mutineer::CLI.execute(config) } }
      assert_includes err, "(or use --dry-run)"
    end
  end

  def shared_capture_run(proj, *args)
    mutineer("run", *args, "--test", "alpha_test.rb", "--test", "beta_test.rb", "--strategy", "redefine",
             "--jobs", "1", "--format", "json", chdir: proj)
  end

  def with_shared_capture_project
    Dir.mktmpdir("mutineer-proj") do |proj|
      FileUtils.cp(Dir[File.join(FIXTURES, "shared_capture", "*.rb")], proj)
      yield proj
    end
  end

  def test_coverage_from_gives_the_verdicts_of_a_fresh_run
    with_shared_capture_project do |proj|
      _, err, status = shared_capture_run(proj, "alpha.rb", "beta.rb", "--boot", "boot.rb", "--cache-dir", "capture")
      assert_equal 0, status.exitstatus, err
      reused, err, status = shared_capture_run(proj, "alpha.rb", "--boot", "boot.rb", "--cache-dir", "shard",
                                               "--coverage-from", "capture/coverage.json")
      assert_equal 0, status.exitstatus, err
      fresh, = shared_capture_run(proj, "alpha.rb", "--boot", "boot.rb", "--cache-dir", "fresh")
      assert_equal without_wall_clock(fresh), without_wall_clock(reused)
      # The flag is read, not ignored: a capture that is no cache stops the run.
      File.write(File.join(proj, "capture", "coverage.json"), "{}")
      _, err, status = shared_capture_run(proj, "alpha.rb", "--boot", "boot.rb", "--cache-dir", "shard2",
                                          "--coverage-from", "capture/coverage.json")
      assert_equal 2, status.exitstatus, err
      assert_match(/is not a coverage cache/, err)
    end
  end

  def test_coverage_from_rejects_a_lazy_capture_whose_other_sources_ran_these_at_load
    with_shared_capture_project do |proj|
      shared_capture_run(proj, "alpha.rb", "beta.rb", "--boot", "lazy_boot.rb", "--cache-dir", "capture")
      _, err, status = shared_capture_run(proj, "alpha.rb", "--boot", "lazy_boot.rb", "--cache-dir", "shard",
                                          "--coverage-from", "capture/coverage.json")
      assert_equal 2, status.exitstatus, err
      assert_match(/lines of alpha\.rb ran at load in only one of the capture and this run.*eager-load/, err)
      refute_match(/\.rb:\d+:in /, err)
    end
  end

  def test_coverage_from_warns_that_it_has_no_effect_without_boot
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--coverage-from", "elsewhere/coverage.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] --coverage-from has no effect with a run without --rails/--boot"
    end
  end

  def test_a_test_file_given_as_a_source_after_test_exits_two
    with_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "test"))
      %w[calculator_strong_test.rb calculator_weak_test.rb].each do |f|
        FileUtils.mv(File.join(proj, f), File.join(proj, "test", f))
      end
      _, err, status = mutineer("run", "calculator.rb", "--test", "test/calculator_strong_test.rb",
                                "test/calculator_weak_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "test/calculator_weak_test.rb looks like a test file, not a source"
      assert_includes err, "Quote the glob"
    end
  end

  def test_a_test_prefixed_file_given_as_a_source_after_test_exits_two
    with_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "test"))
      %w[test_a.rb test_b.rb].each { |f| FileUtils.touch(File.join(proj, "test", f)) }
      _, err, status = mutineer("run", "--dry-run", "calculator.rb", "--test", "test/test_a.rb",
                                "test/test_b.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "test/test_b.rb looks like a test file, not a source"
    end
  end

  def test_a_root_level_test_file_given_as_a_source_after_test_exits_two
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "calculator_weak_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "calculator_weak_test.rb looks like a test file, not a source"
    end
  end

  def test_a_stray_test_file_with_json_format_exits_two_before_any_output
    with_project do |proj|
      out, err, status = mutineer("run", "--format", "json", "calculator.rb", "--test",
                                  "calculator_strong_test.rb", "calculator_weak_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_empty out
    end
  end

  def test_a_root_level_source_named_like_a_test_still_runs
    Dir.mktmpdir("mutineer-ab") do |proj|
      File.write(File.join(proj, "ab_test.rb"), "class AbTest\n  def n = 1 + 1\nend\n")
      File.write(File.join(proj, "ab_test_test.rb"), "")
      out, err, status = mutineer("run", "--dry-run", "ab_test.rb", "--test", "ab_test_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "AbTest#n"
    end
  end

  def test_a_source_named_like_a_test_outside_test_dirs_still_runs
    Dir.mktmpdir("mutineer-ab") do |proj|
      FileUtils.mkdir_p(File.join(proj, "app/models"))
      FileUtils.mkdir_p(File.join(proj, "test/models"))
      File.write(File.join(proj, "app/models/ab_test.rb"), "class AbTest\n  def n = 1 + 1\nend\n")
      File.write(File.join(proj, "test/models/ab_test_test.rb"), "")
      out, err, status = mutineer("run", "--dry-run", "app/models/ab_test.rb",
                                  "--test", "test/models/ab_test_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "AbTest#n"
    end
  end

  def test_config_file_integer_jobs_runs
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "jobs: 2\n")
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus
    end
  end

  # #105: a bad --baseline-epsilon fails at parse time, before any test runs.
  def test_bad_baseline_epsilon_exits_two_before_running
    ["abc", "-1", "NaN", "Infinity"].each do |bad|
      with_project do |proj|
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--baseline-epsilon", bad, chdir: proj)
        assert_equal 2, status.exitstatus, bad
        assert_includes err, "--baseline-epsilon must be a finite number, 0 or greater"
        refute_includes err, "[mutineer] 1/", "tests ran for #{bad}"
      end
    end
  end

  def test_valid_baseline_epsilon_runs
    %w[0 0.5].each do |ok|
      with_project do |proj|
        _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--baseline-epsilon", ok, chdir: proj)
        assert_equal 0, status.exitstatus, ok
      end
    end
  end

  def test_non_numeric_threshold_exits_two
    _, err, status = mutineer("run", "x.rb", "--threshold", "abc")
    assert_equal 2, status.exitstatus
    assert_includes err, "--threshold must be a number between 0 and 100"
  end

  def test_unknown_format_exits_two
    _, err, status = mutineer("run", "x.rb", "--format", "csv")
    assert_equal 2, status.exitstatus
    assert_includes err, %(unknown format "csv")
  end

  def test_unknown_strategy_exits_two
    _, err, status = mutineer("run", "x.rb", "--strategy", "bogus")
    assert_equal 2, status.exitstatus
    assert_includes err, %(unknown strategy "bogus". Expected: reload, redefine, full_reload)
  end

  def test_unknown_framework_exits_two
    _, err, status = mutineer("run", "x.rb", "--framework", "junit")
    assert_equal 2, status.exitstatus
    assert_includes err, %(unknown framework "junit")
  end

  def test_unwritable_output_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--output", "/no-such-dir/out.json")
    assert_equal 2, status.exitstatus
    assert_includes err, "cannot write to"
  end

  # #270: the documented --output .mutineer/run.json works on a fresh checkout.
  # The cache dir is the one missing parent the preflight creates.
  def test_output_in_missing_cache_dir_is_created
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--format", "json", "--output", ".mutineer/run.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert File.file?(File.join(proj, ".mutineer", "run.json"))
    end
  end

  # A dry run writes no report, so it does not create the cache dir.
  def test_dry_run_output_in_missing_cache_dir_creates_nothing
    with_project do |proj|
      _, err, status = mutineer("run", "--dry-run", "calculator.rb", "--output", ".mutineer/run.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute File.exist?(File.join(proj, ".mutineer"))
    end
  end

  # #270: only the cache dir itself is created. A missing child of it, or any
  # other missing relative parent, is still a usage error.
  def test_output_in_other_missing_dir_exits_two
    with_project do |proj|
      %w[reports/run.json .mutineer/sub/run.json].each do |output|
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--output", output, chdir: proj)
        assert_equal 2, status.exitstatus, output
        assert_includes err, "no such directory"
      end
    end
  end

  # #270: the created dir is the configured cache dir, not a literal `.mutineer`.
  def test_output_in_missing_custom_cache_dir_is_created
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--cache-dir", "mcache",
                                "--format", "json", "--output", "mcache/run.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert File.file?(File.join(proj, "mcache", "run.json"))

      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--cache-dir", "mcache",
                                "--output", ".mutineer/run.json", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "no such directory"
    end
  end

  # #270: a cache dir that cannot be created is a usage error before the run.
  def test_output_in_uncreatable_cache_dir_exits_two
    with_project do |proj|
      File.write(File.join(proj, "blocker"), "")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--cache-dir", "blocker/cache",
                                "--output", "blocker/cache/run.json", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "cannot write to blocker/cache/run.json"
      refute_includes err, "no such directory", "the mkdir_p failure must be reported, not the fallback check"
    end
  end

  # #27: --test-command usage errors — all exit 2 (usage), never a backtrace.
  def test_test_command_empty_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--test-command", "   ")
    assert_equal 2, status.exitstatus
    assert_includes err, "--test-command must not be empty"
  end

  def test_test_command_without_files_placeholder_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--test-command", "bundle exec rails test")
    assert_equal 2, status.exitstatus
    assert_includes err, "must contain %{files}"
  end

  # #600: only a whole %{files} word is replaced, so a longer word would reach the command unchanged.
  def test_test_command_with_files_inside_a_longer_word_exits_two
    ["ruby args.rb --files=%{files}", "ruby args.rb %{files}x", "ruby args.rb '--f=%{files}'"].each do |cmd|
      out, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--test-command", cmd)
      assert_equal 2, status.exitstatus, cmd
      assert_includes err, "inside a longer word", cmd
      assert_includes err, "word of its own", cmd
      assert_empty out, cmd
    end
  end

  def test_test_command_with_files_as_a_quoted_word_still_runs_and_gets_the_test_path
    with_test_expand_project do |proj|
      log = File.join(proj, "args.txt")
      File.write(File.join(proj, "record.rb"), "File.open(#{log.dump}, 'a') { |f| f.puts ARGV }\n")
      command = %(#{RbConfig.ruby} record.rb "%{files}")

      _, err, status = mutineer("run", "lib/calc.rb", "--test", "test", "--test-command", command, chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "inside a longer word"
      recorded = File.read(log).lines.map { |line| File.realpath(line.strip) }.uniq
      assert_equal [File.realpath(File.join(proj, "test"))], recorded
    end
  end

  def test_test_command_with_redefine_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb",
                              "--test-command", "rake test %{files}", "--strategy", "redefine")
    assert_equal 2, status.exitstatus
    assert_includes err, "supports only --strategy reload"
  end

  def test_test_command_with_boot_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb",
                              "--test-command", "rake test %{files}", "--boot", "config/environment")
    assert_equal 2, status.exitstatus
    assert_includes err, "cannot be combined with --boot/--rails"
  end

  # --matrix runs in-process and needs every covering test, so each conflict is
  # a usage error named before any other check runs.
  def test_matrix_with_daemon_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--matrix", "--daemon", "--rails")
    assert_equal 2, status.exitstatus
    assert_includes err, "--matrix cannot be combined with --daemon"
  end

  def test_matrix_with_test_command_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--matrix", "--test-command", "rake test %{files}")
    assert_equal 2, status.exitstatus
    assert_includes err, "--matrix cannot be combined with --test-command"
    refute_includes err, "forcing --jobs 1"
  end

  # #407 OCR: matrix conflicts beat early shape/expansion checks that now run
  # before validate!, so the user still sees the --no-matrix hint first.
  def test_matrix_beats_test_command_shape_error
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--matrix", "--test-command", "rake test")
    assert_equal 2, status.exitstatus
    assert_includes err, "--matrix cannot be combined with --test-command"
    refute_includes err, "%{files}"
  end

  def test_matrix_beats_unmatched_test_glob
    _, err, status = mutineer("run", "x.rb", "--matrix", "--daemon", "--test", "nowhere/*")
    assert_equal 2, status.exitstatus
    assert_includes err, "--matrix cannot be combined with --daemon"
    refute_includes err, "matched no test files"
  end

  def test_matrix_with_fail_fast_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--matrix", "--fail-fast")
    assert_equal 2, status.exitstatus
    assert_includes err, "--matrix cannot be combined with --fail-fast"
  end

  # #191 review: a dry run runs no tests, so --matrix with it is a usage error,
  # not a silently dropped request.
  def test_matrix_with_dry_run_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--matrix", "--dry-run")
    assert_equal 2, status.exitstatus
    assert_includes err, "--matrix cannot be combined with --dry-run"
  end

  # #191 review: a typed --no-matrix / --no-fail-fast beats the file key, so a
  # file that sets one can still run with a flag that conflicts with it.
  def test_no_matrix_and_no_fail_fast_beat_the_config_file
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "matrix: true\n")
      args = ["run", "calculator.rb", "--test", "calculator_weak_test.rb"]
      _, err, status = mutineer(*args, "--dry-run", chdir: proj)
      assert_equal 2, status.exitstatus, "without --no-matrix the file's matrix: applies"
      assert_includes err, "matrix in .mutineer.yml cannot be combined with --dry-run"
      assert_includes err, "pass --no-matrix to run without it"
      _, err, status = mutineer(*args, "--dry-run", "--no-matrix", chdir: proj)
      assert_equal 0, status.exitstatus, err

      File.write(File.join(proj, ".mutineer.yml"), "fail_fast: true\n")
      _, err, status = mutineer(*args, "--matrix", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--matrix cannot be combined with fail_fast in .mutineer.yml"
      assert_includes err, "pass --no-fail-fast to run without it"
      _, err, status = mutineer(*args, "--matrix", "--no-fail-fast", "--format", "json", chdir: proj)
      refute_includes err, "cannot be combined"
      assert_equal 0, status.exitstatus, err
    end
  end

  def test_matrix_from_the_config_file_is_checked_too
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "matrix: true\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb", "--fail-fast", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "matrix in .mutineer.yml cannot be combined with --fail-fast"
    end
  end

  def test_matrix_names_a_conflict_set_in_the_config_file
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "fail_fast: true\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb", "--matrix", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--matrix cannot be combined with fail_fast in .mutineer.yml"
    end
  end

  def test_matrix_adds_the_json_block_and_keeps_the_exit_code
    with_project do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--operators", "arithmetic",
              "--format", "json", "--threshold", "50"]
      plain_out, _, plain_status = mutineer(*args, chdir: proj)
      out, _, status = mutineer(*args, "--matrix", chdir: proj)

      assert_equal plain_status.exitstatus, status.exitstatus
      plain = JSON.parse(plain_out)
      doc = JSON.parse(out)
      refute plain.key?("matrix")
      assert_equal plain["summary"], doc["summary"]
      assert_equal(%w[test_add test_subtract].map do |m|
        { "file" => "calculator_weak_test.rb", "name" => "CalculatorWeakTest##{m}", "id" => "CalculatorWeakTest##{m}" }
      end, doc.dig("matrix", "blind"))
      assert_equal 6, doc.dig("matrix", "mutants").size
    end
  end

  # R5: a missing source/test path is a clean usage error, not an ENOENT backtrace.
  def test_missing_source_path_exits_two
    _, err, status = mutineer("run", "no_such_source.rb", "--test", "no_such_test.rb")
    assert_equal 2, status.exitstatus
    assert_includes err, "no such file"
    refute_includes err, "(Errno::ENOENT)"
  end

  # A real run in boot mode does no coverage selection, so it requires at least
  # one --test file. A dry run runs no tests, so it needs none (#410).
  def test_boot_flags_without_test_exit_two_on_a_real_run_only
    src = File.join(FIXTURES, "boot", "widget.rb")
    app = File.join(FIXTURES, "boot", "app_boot.rb")
    [["--boot", app], ["--rails"]].each do |flags|
      _, err, status = mutineer("run", src, *flags)
      assert_equal 2, status.exitstatus, flags.inspect
      assert_includes err, "--boot/--rails requires at least one --test file"

      out, err, status = mutineer("run", src, "--dry-run", *flags)
      assert_equal 0, status.exitstatus, "#{flags.inspect}: #{err}"
      refute_includes err, "requires at least one --test file"
      assert_match(/[1-9]\d* unpaired \(1 source has no paired test/, out, flags.inspect)
    end
  end

  # --since with a ref git cannot resolve is a usage error (exit 2). Run inside
  # the mutineer repo (chdir: ROOT) so git exists and we're in a work tree; the
  # ref name is one that cannot exist.
  def test_since_unknown_ref_exits_two
    _, err, status = mutineer("run", "lib/mutineer/version.rb",
                              "--since", "definitely-not-a-ref-xyz", chdir: ROOT)
    assert_equal 2, status.exitstatus
    assert_includes err, "unknown git ref: definitely-not-a-ref-xyz"
  end

  # An empty --since is an error, not "no scoping": `--since "$REF"` with an
  # unset variable must not turn into a full run.
  def test_since_empty_ref_exits_two
    ["", "  "].each do |blank|
      _, err, status = mutineer("run", "lib/mutineer/version.rb", "--since", blank, chdir: ROOT)
      assert_equal 2, status.exitstatus
      assert_includes err, "--since must be a git ref, not blank (got: #{blank.inspect})"
    end
  end

  # The file path follows the same rule as the flag, and `since: false` stays
  # the one way to write "no scoping" in the file.
  def test_blank_since_in_config_file_exits_two_and_false_does_not
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "since: \"\"\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, ".mutineer.yml: since must be a git ref, not blank (got: \"\")"
      File.write(File.join(proj, ".mutineer.yml"), "since: false\n")
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus
    end
  end

  # `only: false` in the file must fail like a bad flag. It once ran zero mutants,
  # scored nil and exited 0 even with a weak test.
  def test_only_false_in_config_file_exits_two
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "only: false\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, ".mutineer.yml: only must be a string (got: false)"
    end
  end

  # `baseline:` with no value once switched the baseline check off and exited 0.
  def test_string_key_with_no_value_in_config_file_exits_two
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "baseline:\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, ".mutineer.yml: baseline must be a string (got: nil)"
    end
  end

  # --no-daemon keeps a --rails run in-process; without --rails it changes nothing.
  def test_no_daemon_flag_is_accepted
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--dry-run", "--no-daemon", chdir: proj)
      assert_equal 0, status.exitstatus, err
    end
  end

  # Like --no-fail-fast, a typed --no-daemon beats the file key: without it the
  # file's daemon: true reaches the daemon checks, which need --rails/--boot.
  def test_no_daemon_flag_beats_a_daemon_true_file_key
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "daemon: true\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--no-daemon", chdir: proj)
      assert_equal 0, status.exitstatus, err
    end
  end

  # #631: a test removes the report folder, so the write fails after every
  # mutant ran. The run cannot be trusted (exit 3). It is not a usage error.
  def test_a_system_error_in_the_middle_of_a_run_exits_three
    with_project do |proj|
      File.write(File.join(proj, "cleanup_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require "fileutils"
        require_relative "calculator"
        class CleanupTest < Minitest::Test
          def test_add
            FileUtils.rm_rf(File.join(__dir__, "out"))
            assert_equal 5, Calculator.new.add(2, 3)
          end
        end
      RUBY
      { [] => false, ["--verbose"] => true }.each do |flags, backtrace|
        FileUtils.mkdir_p(File.join(proj, "out"))
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--test", "cleanup_test.rb",
                                  "--format", "json", "--output", "out/report.json", *flags, chdir: proj)
        assert_equal 3, status.exitstatus, err
        assert_includes err, "mutineer: the run stopped on a system error:"
        assert_includes err, "No such file or directory"
        assert_includes err, "do not use the result of this run"
        refute_includes err, "--no-daemon"
        assert_equal !backtrace, err.include?("re-run with --verbose"), err
        assert_equal backtrace, err.match?(BACKTRACE_LINE), err
      end
    end
  end

  def test_a_test_command_that_cannot_start_exits_three
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--test-command", "nosuchprog631 %{files}", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "the run stopped on a system error"
      assert_includes err, "nosuchprog631"
      refute_match BACKTRACE_LINE, err
    end
  end

  def test_a_cache_folder_that_cannot_be_made_exits_three
    with_project do |proj|
      File.write(File.join(proj, "blocker"), "")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--cache-dir", "blocker/cache", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "the run stopped on a system error"
      assert_includes err, "blocker"
    end
  end

  # A --capture-only run must not name its coverage map for this error.
  def test_a_test_file_that_cannot_be_read_exits_three
    skip "root can read every file" if Process.uid.zero?
    [[], ["--capture-only"]].each do |flags|
      with_project do |proj|
        File.chmod(0o000, File.join(proj, "calculator_strong_test.rb"))
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", *flags, chdir: proj)
        assert_equal 3, status.exitstatus, "#{flags}: #{err}"
        assert_includes err, "the run stopped on a system error"
        assert_includes err, "calculator_strong_test.rb"
        refute_includes err, "could not read or save the coverage map"
      end
    end
  end

  def test_unknown_operator_exits_two_on_a_real_run
    with_project do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--operators", "comparsion", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, 'Unknown operator: "comparsion" (did you mean "comparison"?)'
      assert_empty out
      refute_match(/\[mutineer\].*mutant/, err)
    end
  end

  # #631: each of these once rose inside the run. They stop before it, with exit 2.
  def test_a_cache_dir_ruby_cannot_expand_is_a_usage_error
    assert_usage_error("nosuchuser631", "--cache-dir", "~nosuchuser631/x")
  end

  def test_a_coverage_from_path_ruby_cannot_expand_is_a_usage_error
    assert_usage_error("nosuchuser631", "--boot", "boot.rb", "--coverage-from", "~nosuchuser631/c.json")
  end

  # Only a --capture-only run reaches the run with these two unchecked.
  def test_a_capture_only_report_path_ruby_cannot_expand_is_a_usage_error
    assert_usage_error("nosuchuser631", "--capture-only", "--output", "~nosuchuser631/r.json")
    assert_usage_error("nosuchuser631", "--capture-only", "--baseline", "~nosuchuser631/b.json")
  end

  # Without the check these two rise before the run, and exit 3 with a backtrace.
  def test_a_source_or_test_path_ruby_cannot_expand_is_a_usage_error
    assert_usage_error("nosuchuser631", "~nosuchuser631/x.rb")
    assert_usage_error("nosuchuser631", "{~nosuchuser631,lib}/*.rb")
    assert_usage_error("nosuchuser631", "--test", "~nosuchuser631/x_test.rb")
  end

  def test_migrate_with_a_source_path_ruby_cannot_expand_is_a_usage_error
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "ignore: []\n")
      _, err, status = mutineer("migrate", "~nosuchuser631/x.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "nosuchuser631"
      refute_match BACKTRACE_LINE, err
    end
  end

  def test_an_unclosed_quote_in_test_command_is_a_usage_error
    assert_usage_error("Unmatched", "--test-command", "ruby 'x %{files}")
  end

  # Runs the strong calculator test with `args`, and expects exit 2 with
  # `text` in one plain message.
  def assert_usage_error(text, *args)
    with_project do |proj|
      File.write(File.join(proj, "boot.rb"), "require_relative \"calculator\"\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", *args, chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, text
      refute_includes err, "the run stopped on a system error"
      refute_match BACKTRACE_LINE, err
    end
  end

  def test_a_dangling_output_link_is_checked_at_its_target
    with_project do |proj|
      File.symlink("gone/report.json", File.join(proj, "bad.json"))
      File.symlink("report.json", File.join(proj, "good.json"))
      run = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json", "--output"]

      _, err, status = mutineer(*run, "bad.json", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "mutineer: cannot write to bad.json: no such directory"
      refute_path_exists File.join(proj, ".mutineer"), "no run started"

      # The run makes the cache folder, so a link into it is valid before it exists.
      File.symlink(".mutineer/run.json", File.join(proj, "cache.json"))
      # `..` starts at the real folder of the link, not at the name it was reached by.
      FileUtils.mkdir_p([File.join(proj, "store"), File.join(proj, "real/links")])
      File.symlink("real/links", File.join(proj, "links"))
      File.symlink("../../store/r.json", File.join(proj, "links/up.json"))
      { "cache.json" => ".mutineer/run.json", "good.json" => "report.json",
        "links/up.json" => "store/r.json" }.each do |link, target|
        _, err, status = mutineer(*run, link, chdir: proj)
        assert_equal 0, status.exitstatus, err
        assert_path_exists File.join(proj, target)
      end
    end
  end

  def test_an_output_path_that_is_a_folder_stops_before_the_run
    with_project do |proj|
      FileUtils.mkdir(File.join(proj, "outdir"))
      cases = { "outdir" => "is a directory" }
      unless Process.uid.zero? # root can write a read-only file
        File.write(File.join(proj, "ro.json"), "old")
        File.chmod(0o444, File.join(proj, "ro.json"))
        cases["ro.json"] = "file is not writable"
      end
      cases.each do |path, reason|
        out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                    "--format", "json", "--output", path, chdir: proj)
        assert_equal 2, status.exitstatus, err
        assert_includes err, "mutineer: cannot write to #{path}: #{reason}"
        assert_empty out
        refute_match(/score/i, err)
        refute_path_exists File.join(proj, ".mutineer"), "no run started"
      end
    end
  end

  # #631: these commands exit 0 in 1.x, and the new checks must not stop
  # them. The last one has no boot file, so it does not use --coverage-from.
  # That a dry run does not check these paths is issue #821.
  def test_the_run_checks_add_no_usage_error_for_a_value_the_run_does_not_use
    command = ["--test-command", "ruby %{files}"]
    [
      [["--boot", "missing_boot.rb", "--dry-run"], ""],
      [["--dry-run"], "require: [missing_req.rb]\n"],
      [command, "require: [missing_req.rb]\n"],
      [["--cache-dir", "~nosuchuser631/x", *command], ""],
      [["--dry-run"], "cache_dir: \"~nosuchuser631/c\"\n"],
      [["--dry-run", "--format", "json"], "cache_dir: \"~nosuchuser631/c\"\n"],
      [["--coverage-from", "~nosuchuser631/c.json"], ""]
    ].each do |args, yml|
      with_project do |proj|
        File.write(File.join(proj, ".mutineer.yml"), yml)
        out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", *args, chdir: proj)
        assert_equal 0, status.exitstatus, "#{args} #{yml}: #{err}"
        if args.include?("json")
          refute_empty JSON.parse(out).fetch("mutants")
        else
          assert_match(args.include?("--dry-run") ? /calculator\.rb:\d+/ : /score: 100\.0%/, out)
        end
        refute_match(/missing_|nosuchuser/, err)
      end
    end
  end

  def test_misspelled_operators_flag_exits_two_with_a_hint
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--dry-run", "--operators", "comparsion", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, 'Unknown operator: "comparsion" (did you mean "comparison"?)'
    end
  end

  # `operators:` with no value still exits 2. --operators replaces that
  # list, including one that names only an unknown operator.
  def test_operators_flag_replaces_a_blank_or_unknown_file_list
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "operators:\n")
      _, err, status = mutineer("run", "calculator.rb", "--dry-run", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "operators must name at least one operator, not blank"

      out, err, status = mutineer("run", "calculator.rb", "--dry-run", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_match(/arithmetic: [1-9]/, out)

      File.write(File.join(proj, ".mutineer.yml"), "operators: [bogus]\n")
      out, err, status = mutineer("run", "calculator.rb", "--dry-run", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.scan('unknown operator "bogus"').size, err
      assert_includes err, "not used: --operators replaces this list"
      assert_match(/arithmetic: [1-9]/, out)
    end
  end

  # 2.0 strict config: each mistake in .mutineer.yml exits 2 before the run.
  def test_unknown_config_key_exits_two
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "threshhold: 80\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_equal "", out
      assert_includes err, 'mutineer: .mutineer.yml: unknown config key "threshhold" (did you mean "threshold"?)'
    end
  end

  def test_unknown_operator_in_the_config_file_exits_two
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "operators: [arithmetic, comparsion]\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, 'mutineer: .mutineer.yml: unknown operator "comparsion" (did you mean "comparison"?)'
    end
  end

  # Any YAML error, not only a syntax error, is a config mistake: exit 2.
  def test_yaml_date_or_alias_in_the_config_file_exits_two
    ["since: 2024-01-01\n", "a: &x 1\nthreshold: *x\n"].each do |yaml|
      with_project do |proj|
        File.write(File.join(proj, ".mutineer.yml"), yaml)
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
        assert_equal 2, status.exitstatus, "#{yaml.inspect}: #{err}"
        assert_includes err, "mutineer: .mutineer.yml parse error:"
      end
    end
    return if Process.uid.zero? # root reads a mode-000 file

    with_project do |proj|
      path = File.join(proj, ".mutineer.yml")
      File.write(path, "jobs: 1\n")
      File.chmod(0o000, path)
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "mutineer: .mutineer.yml cannot be read:"
    end
  end

  # A count that failed is not "no mutants", but the run still exits 3
  # unless --allow-empty (KTD4, :unpaired_unknown).
  def test_an_unknown_unpaired_count_fails_the_empty_run_unless_allow_empty
    unpaired = { "lib/odd.rb" => nil }
    config = Mutineer::Config.new(sources: ["lib/odd.rb"])
    assert_equal :unpaired_unknown, Mutineer::CLI.empty_run_kind(config, {}, unpaired)
    assert Mutineer::CLI.empty_run_fails?(config, {}, unpaired)
    refute Mutineer::CLI.empty_run_fails?(Mutineer::Config.new(sources: ["lib/odd.rb"], allow_empty: true), {}, unpaired)
  end

  def test_unknown_ignore_mapping_key_exits_two
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - id: 0123456789ab\n    reasn: typo\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, 'mutineer: ignore entry 1 in .mutineer.yml has unknown key "reasn" (did you mean "reason"?)'
    end
  end

  # --- happy paths driven through bin/mutineer -----------------------------

  def test_successful_run_exits_zero
    with_project do |proj|
      out, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_includes out, "Mutation score: 100.0%"
    end
  end

  # #96: a red unmutated suite must not certify a 100% mutation gate.
  def test_failing_clean_suite_exits_three_not_perfect_score
    with_project do |proj|
      File.write(File.join(proj, "calculator_strong_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calculator"
        class CalculatorStrongTest < Minitest::Test
          def test_add
            refute_nil Calculator.new.add(2, 3)
          end
          def test_unrelated
            assert_equal 1, 2
          end
        end
      RUBY
      out, err, status = mutineer(
        "run", "calculator.rb", "--test", "calculator_strong_test.rb",
        "--operators", "arithmetic", "--jobs", "1", "--format", "json",
        "--threshold", "100", chdir: proj
      )
      assert_equal 3, status.exitstatus
      assert_match(/unmutated suite is not green/, err)
      assert_match(/CalculatorStrongTest#test_unrelated/, err)
      refute_match(/"score": 100\.0/, out)
    end
  end

  def test_below_threshold_exits_one
    with_project do |proj|
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                              "--threshold", "90", chdir: proj)
      assert_equal 1, status.exitstatus
    end
  end

  # #374: a dry run counts a dropped repeat and the JSON lists its id.
  def test_dry_run_counts_a_dropped_copy_and_json_lists_its_id
    Dir.mktmpdir("mutineer-dropped") do |dir|
      File.write(File.join(dir, "g.rb"), "class G\n  def a\n    \"hi\"\n  end\nend\n")
      out, err, status = mutineer("run", "g.rb", "--dry-run",
                                  "--operators", "literal_mutation,string_literal", chdir: dir)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "1 dropped (repeats of a kept mutant)"

      json, err, status = mutineer("run", "g.rb", "--dry-run", "--format", "json",
                                   "--operators", "literal_mutation,string_literal", chdir: dir)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(json)
      assert_equal 1, doc["summary"]["dropped"]
      listed = doc["mutants"].select { |row| row["copies"] }
      assert_equal 1, listed.size
      assert_equal "literal_mutation", listed.first["operator"]
      string_id = Mutineer::JobPlan.collect_jobs(
        Mutineer::Config.new(sources: [File.join(dir, "g.rb")], project_root: dir),
        Mutineer::MutatorRegistry.resolve(%w[string_literal])
      ).first.first.last
      assert_equal [string_id], listed.first["copies"]
      assert_equal "dbbe61663631", string_id
    end
  end

  # A project where literal_mutation and string_literal make the same edit
  # ("hi" -> ""), and a test that cannot see it. With `b: false` the source
  # holds only that one edit.
  def write_repeat_project(dir, b: true)
    body = +"class G\n  def a\n    \"hi\"\n  end\n"
    body << "\n  def b(x)\n    x + 1\n  end\n" if b
    File.write(File.join(dir, "g.rb"), "#{body}end\n")
    test = +"require \"minitest/autorun\"\nrequire_relative \"g\"\n\nclass GTest < Minitest::Test\n"
    test << "  def test_a\n    assert G.new.a\n  end\n"
    test << "\n  def test_b\n    assert_equal 2, G.new.b(1)\n  end\n" if b
    File.write(File.join(dir, "g_test.rb"), "#{test}end\n")
  end

  # #566 case A (probe P1): the baseline ran string_literal only, so it stored
  # the copy this run drops. Before the fix the stored id read as fixed and the
  # kept copy as a new survivor (exit 1).
  def test_baseline_matches_a_survivor_that_this_run_drops_as_a_repeat
    Dir.mktmpdir("mutineer-repeat") do |dir|
      write_repeat_project(dir)
      run = ["run", "g.rb", "--test", "g_test.rb", "--format", "json", "--threshold", "0"]
      _, err, status = mutineer(*run, "--operators", "string_literal", "--output", "base.json", chdir: dir)
      assert_equal 0, status.exitstatus, err
      stored = JSON.parse(File.read(File.join(dir, "base.json")))["survivors"].map { |h| h["id"] }
      assert_equal 1, stored.size

      out, err, status = mutineer(*run, "--operators", "literal_mutation,string_literal",
                                  "--baseline", "base.json", chdir: dir)
      doc = JSON.parse(out)
      assert_equal 0, status.exitstatus, err
      assert_empty doc["baseline"]["new_survivors"]
      assert_empty doc["baseline"]["fixed_survivors"]
      assert_equal stored, doc["survivors"][0]["copies"], "the match goes through this run's copies"
    end
  end

  # #566 case B (AE2): the baseline ran both operators and lists the dropped
  # copy on its survivor. This run keeps that copy.
  def test_baseline_matches_a_survivor_through_its_stored_copies
    Dir.mktmpdir("mutineer-repeat") do |dir|
      write_repeat_project(dir, b: false)
      run = ["run", "g.rb", "--test", "g_test.rb", "--format", "json", "--threshold", "0"]
      _, err, status = mutineer(*run, "--operators", "literal_mutation,string_literal", "--output", "base.json", chdir: dir)
      assert_equal 0, status.exitstatus, err
      stored = JSON.parse(File.read(File.join(dir, "base.json")))["survivors"]
      assert_equal 1, stored.size
      refute_nil stored[0]["copies"], "the stored survivor lists its dropped copy"

      out, err, status = mutineer(*run, "--operators", "string_literal", "--baseline", "base.json", chdir: dir)
      doc = JSON.parse(out)
      assert_equal 0, status.exitstatus, err
      assert_equal stored[0]["copies"], doc["survivors"].map { |h| h["id"] }
      %w[new_survivors fixed_survivors unverified_survivors].each { |key| assert_empty doc["baseline"][key], key }
    end
  end

  # Devin on #653: a stored copy id is old evidence. The baseline stored the
  # emptying of `"\ "`, with string_literal's id as its copy. The source now
  # returns a string of only a line continuation, and string_literal's
  # insertion gets that same id, because MutantId hashes the
  # whitespace-normalised original (#812). It is a different edit,
  # so it must be a new survivor (exit 1), not a known one.
  def test_baseline_does_not_match_a_different_edit_through_a_stale_stored_copy
    Dir.mktmpdir("mutineer-repeat") do |dir|
      write_repeat_project(dir, b: false)
      File.write(File.join(dir, "g.rb"), File.read(File.join(dir, "g.rb")).sub('"hi"') { '"\\ "' })
      run = ["run", "g.rb", "--test", "g_test.rb", "--format", "json", "--threshold", "0",
             "--operators", "literal_mutation,string_literal"]
      _, err, status = mutineer(*run, "--output", "base.json", chdir: dir)
      assert_equal 0, status.exitstatus, err
      stored = JSON.parse(File.read(File.join(dir, "base.json")))["survivors"]
      assert_equal 1, stored.size
      refute_nil stored[0]["copies"], "the stored survivor lists its dropped copy"

      File.write(File.join(dir, "g.rb"), File.read(File.join(dir, "g.rb")).sub('"\\ "') { "\"\\\n\"" })
      out, err, status = mutineer(*run, "--baseline", "base.json", chdir: dir)
      doc = JSON.parse(out)
      assert_equal stored[0]["copies"], doc["survivors"].map { |h| h["id"] }, "the premise: the ids collide"
      assert_equal stored[0]["copies"], doc["baseline"]["new_survivors"].map { |h| h["id"] }
      assert_equal 1, status.exitstatus, err
    end
  end

  def test_dry_run_prints_breakdown
    with_project do |proj|
      out, _, status = mutineer("run", "calculator.rb", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_includes out, "mutations (dry run, not executed)"
      assert_includes out, "arithmetic:"
      assert_includes out, "0 declined"
      mutations = out[/(\d+) mutations \(dry run/, 1]
      unpaired = out[/(\d+) unpaired \(1 source has no paired test/, 1]
      assert_equal mutations, unpaired
      assert_includes out, "no mutants in 0 of 6 methods"
    end
  end

  # #386: the Fizzy method shape (a bare if/else with a def-level rescue),
  # which the default operators do not mutate, beside `total`, which they do.
  DAY_SOURCE = "class Day\n  def day\n    if @day\n      Time.parse(@day)\n    else\n      Time.now\n    end\n  " \
               "rescue ArgumentError\n    :not_found\n  end\n\n  def total(a, b)\n    a + b\n  end\nend\n"

  def test_dry_run_counts_methods_with_no_mutants
    with_project do |proj|
      File.write(File.join(proj, "day.rb"), DAY_SOURCE)
      out, err, status = mutineer("run", "day.rb", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "no mutants in 1 of 2 methods"
      refute_includes out, "no mutants: "

      out, err, status = mutineer("run", "day.rb", "--dry-run", "--verbose", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "no mutants: Day#day  day.rb:2\n"
      assert_includes out, "[arithmetic] Day#total"
    end
  end

  def test_dry_run_with_condition_false_mutates_the_bare_if
    with_project do |proj|
      File.write(File.join(proj, "day.rb"), DAY_SOURCE)
      out, err, status = mutineer("run", "day.rb", "--dry-run", "--verbose", "--operators", "condition_false", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, out.scan("[condition_false] Day#day").size
      refute_includes out, "no mutants: Day#day"
      assert_includes out, "no mutants: Day#total  day.rb:12\n"
    end
  end

  def test_dry_run_labels_unmutated_methods_under_since
    with_project do |proj|
      File.write(File.join(proj, "day.rb"), DAY_SOURCE)
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub("a + b", "a + b + 0"))
      out, err, status = mutineer("run", "calculator.rb", "day.rb", "--dry-run", "--since", "HEAD", chdir: proj)
      assert_equal 0, status.exitstatus, err
      # #420: only methods whose def intersects the calculator.rb edit.
      assert_match(/no mutants in 0 of 1 methods\n/, out)
      refute_match(/no mutants in .*not narrowed by --since/, out)
    end
  end

  def test_empty_run_names_unmutated_methods
    with_project do |proj|
      File.write(File.join(proj, "day.rb"), DAY_SOURCE.sub(/\n  def total.*?end\n/m, ""))
      _, err, status = mutineer("run", "day.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "1 method was found, and the selected operators made no mutant in it " \
                           "(--list-operators shows the others)."
      refute_includes err, "Check that the sources contain code"

      File.write(File.join(proj, "day.rb"), DAY_SOURCE.sub(/  def total.*?end\n/m, "  def noop; end\n"))
      _, err, status = mutineer("run", "day.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "2 methods were found, and the selected operators made no mutant in any of them"
    end
  end

  def test_json_report_carries_unmutated_subjects
    with_project do |proj|
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub(/end\s*\z/, "  def note\n    if @n\n      :a\n    else\n      :b\n    end\n  end\nend\n"))
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json",
                                "--output", "r.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(File.read(File.join(proj, "r.json")))
      assert_equal 7, doc["summary"]["subjects"]
      assert_equal 1, doc["summary"]["unmutated_subjects"]
      assert_equal ["Calculator#note"], doc["unmutated_subjects"].map { |h| h["subject"] }
    end
  end

  # #362: --dry-run --format json prints candidates with stable ids so a later
  # real run can be joined without parsing human text.
  def test_dry_run_format_json_lists_mutants_with_ids
    with_project do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--dry-run", "--format", "json",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"]
      assert_operator doc["mutants"].size, :>, 0
      assert_equal doc["summary"]["total"], doc["mutants"].size
      assert_equal 3, doc["summary"]["id_format"]
      entry = doc["mutants"].first
      assert_equal %w[subject file line operator token id], entry.keys
      assert_match(/\A[0-9a-f]{12}\z/, entry["id"])
      assert_equal "calculator.rb", entry["file"]
      assert doc["summary"].key?("declined")
      assert doc["summary"].key?("declined_by_operator")
      assert doc["summary"].key?("by_operator")
      assert_equal [], doc["summary"]["unmatched_ignores"]
      assert_operator doc["summary"]["by_operator"]["arithmetic"], :>, 0
    end
  end

  def test_dry_run_format_json_ids_match_a_real_run
    with_project do |proj|
      dry_out, dry_err, dry = mutineer("run", "calculator.rb", "--dry-run", "--format", "json",
                                       "--operators", "arithmetic", chdir: proj)
      assert_equal 0, dry.exitstatus, dry_err
      dry_ids = JSON.parse(dry_out)["mutants"].map { |h| h["id"] }.sort

      _, run_err, run = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                 "--operators", "arithmetic", "--format", "json",
                                 "--output", "run.json", chdir: proj)
      assert_equal 0, run.exitstatus, run_err
      report = JSON.parse(File.read(File.join(proj, "run.json")))
      run_ids = (report["killed"] + report["survivors"] + report["no_coverage"] +
                 report["uncapturable"] + report["unplaceable"] + report["ran_at_load"] +
                 report["ignored"]).map { |h| h["id"] }.sort
      assert_equal dry_ids, run_ids
    end
  end

  def test_dry_run_format_json_honors_output
    with_project do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--dry-run", "--format", "json",
                                  "--output", "dry.json", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_empty out
      assert_includes err, "Report written to"
      doc = JSON.parse(File.read(File.join(proj, "dry.json")))
      assert_operator doc["mutants"].size, :>, 0
    end
  end

  def test_dry_run_format_html_warns_unused
    with_project do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--dry-run", "--format", "html", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "mutations (dry run, not executed)"
      assert_includes err, "--format html has no effect with --dry-run"
    end
  end

  HEREDOC_CONDITION = "class Notes\n  def note(x)\n    if x == <<~S\n      hi\n    S\n      1\n    end\n  end\nend\n"

  def test_dry_run_prints_declined_counts
    with_project do |proj|
      File.write(File.join(proj, "notes.rb"), HEREDOC_CONDITION)
      out, err, status = mutineer("run", "notes.rb", "--dry-run", "--operators", "condition_true", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "1 declined (condition_true: 1)"

      # A repeated operator name runs once, so its decline counts once.
      out, err, status = mutineer("run", "notes.rb", "--dry-run", "--operators", "condition_true,condition_true", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "1 declined (condition_true: 1)"
    end
  end

  def test_dry_run_labels_declined_under_since
    with_project do |proj|
      # The declined heredoc sits on a line the change does not touch.
      File.write(File.join(proj, "notes.rb"), HEREDOC_CONDITION)
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub("a + b", "a + b + 0"))
      out, err, status = mutineer("run", "calculator.rb", "notes.rb", "--dry-run", "--since", "HEAD",
                                  "--operators", "arithmetic,condition_true", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "1 declined in the scanned files (not narrowed by --since) (condition_true: 1)"
    end
  end

  def test_empty_run_names_declined_candidates
    with_project do |proj|
      File.write(File.join(proj, "notes.rb"), HEREDOC_CONDITION)
      _, err, status = mutineer("run", "notes.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "condition_true", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "no mutants were generated. 1 candidate was declined (--dry-run shows the count per operator)."
      refute_includes err, "Check that the sources contain code"
    end
  end

  def test_json_report_carries_declined_counts
    with_project do |proj|
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub(/end\s*\z/, "  def note(x)\n    if x == <<~S\n      hi\n    S\n      1\n    end\n  end\nend\n"))
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "condition_true,arithmetic", "--format", "json",
                                "--output", "r.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      summary = JSON.parse(File.read(File.join(proj, "r.json")))["summary"]
      assert_equal({ "condition_true" => 1 }, summary["declined_by_operator"])
      assert_equal 1, summary["declined"]
    end
  end

  # --no-since must beat a .mutineer.yml `since:` key end to end, through the
  # real OptionParser wiring. The counterfactual is asserted too: without the
  # flag, the file's unresolvable ref reaches validate_since! and exits 2.
  def test_no_since_overrides_config_file_since
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "since: origin/does-not-exist\n")
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                              "--no-since", chdir: proj)
      assert_equal 0, status.exitstatus, "--no-since must neutralize the file's since:"
      _, err, status2 = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                 chdir: proj)
      assert_equal 2, status2.exitstatus, "without --no-since the file's since: applies"
      assert_match(/--since requires a git repository|unknown git ref/, err)
    end
  end

  # --since end to end through the real CLI wiring: the emitted JSON must
  # record summary.scoped, or a scoped report would be written unmarked and
  # the baseline refusal could not recognize it.
  def test_since_run_records_scoped_in_json
    with_project do |proj|
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                              "--since", "HEAD", "--format", "json", "--output", "r.json", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_equal true, JSON.parse(File.read(File.join(proj, "r.json")))["summary"]["scoped"]
    end
  end

  # 2.0: an empty full scan exits 3 unless --allow-empty marks it as expected.
  def test_empty_full_scan_exits_three_unless_allow_empty
    with_project do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "regex"]
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "no mutants were generated"
      assert_includes err, "The run exits 3. Pass --allow-empty (or allow_empty: true) if an empty run is expected."

      _, err, status = mutineer(*args, "--allow-empty", chdir: proj)
      assert_equal 0, status.exitstatus, err
      # The project has no git, and this run reuses the map: the one line is
      # the note of what the coverage cache cannot see (#595).
      assert_equal "[mutineer] coverage cache: git gives no answer for this project (no repository, git is not " \
                   "installed, or git ignores or refuses the folder), so an edit to a view, a fixture or a lock " \
                   "file is not seen; after such an edit, delete .mutineer/coverage.json " \
                   "(https://github.com/davidteren/mutineer/issues/602).\n", err

      File.write(File.join(proj, ".mutineer.yml"), "allow_empty: true\n")
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "The run exits 3"
      _, err, status = mutineer(*args, "--no-allow-empty", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "The run exits 3"
    end
  end

  # #604: a reload run writes each mutant beside the source and restores it.
  # The next run of the unchanged git project still reuses the map: no test
  # file is captured again.
  def test_a_reload_run_leaves_the_coverage_map_reusable
    Dir.mktmpdir do |tmp|
      proj = File.join(tmp, "proj")
      FileUtils.mkdir_p(proj)
      FileUtils.cp(File.join(FIXTURES, "calculator.rb"), proj)
      sentinel = File.join(tmp, "sentinel")
      File.write(File.join(proj, "calculator_strong_test.rb"),
                 File.read(File.join(FIXTURES, "calculator_strong_test.rb")) +
                 "\nFile.write(ENV[\"MUTINEER_SENTINEL\"], \"x\\n\", mode: \"a\") if ENV[\"MUTINEER_SENTINEL\"] && defined?(Coverage) && Coverage.running?\n")
      [%w[init -q], %w[add -A], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, "-c", "user.email=t@t", "-c", "user.name=t", *args, out: File::NULL, err: File::NULL)
      end
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--strategy", "reload"]
      env = { "MUTINEER_SENTINEL" => sentinel }
      _, err, status = mutineer(*args, chdir: proj, env: env)
      assert_equal 0, status.exitstatus, err
      refute_empty File.read(sentinel), "the first run captures"
      File.write(sentinel, "")
      _, err, status = mutineer(*args, chdir: proj, env: env)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "coverage cache:"
      assert_empty File.read(sentinel), "the second run reuses the map"
    end
  end

  # An empty --since run is a stated success: a pull request that touched no
  # Ruby code has nothing to test, and that is not a mistake.
  def test_empty_since_run_says_nothing_changed_and_does_not_warn
    with_project do |proj|
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--since", "HEAD", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "nothing to test in the changes since HEAD"
      refute_includes err, "The run exits 3"
      refute_includes err, "No mutations generated"
    end
  end

  # A suppressed mutant on an unchanged line is not a mutant the changes hold:
  # the run still says the changes hold nothing to test (PR #235 review).
  def test_empty_since_run_with_a_suppressed_mutant_still_says_nothing_changed
    with_project do |proj|
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub("    a + b\n", "    a + b # mutineer:disable-line\n"))
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--since", "HEAD", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "nothing to test in the changes since HEAD"
      refute_includes err, "no covered mutations", "the out-of-scope suppressed mutant must not reach the report"
    end
  end

  # The narrowing keeps a suppressed mutant on a changed line in the report.
  def test_since_run_keeps_a_suppressed_mutant_on_a_changed_line
    with_project do |proj|
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub("    a + b\n", "    a + b # mutineer:disable-line\n"))
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--since", "HEAD", "--format", "json", "--output", "r.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, JSON.parse(File.read(File.join(proj, "r.json")))["summary"]["ignored"]
    end
  end

  # A --since run whose sources hold no mutants at all is misconfigured (the
  # operators never match), not "nothing changed", so it exits 3 (#244 T5, T28).
  def test_since_run_whose_sources_hold_no_mutants_exits_three
    with_project do |proj|
      init_git_project(proj)
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "regex", "--since", "HEAD"]
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "no mutants were generated"
      assert_includes err, "The run exits 3"
      refute_includes err, "nothing to test in the changes"

      _, err, status = mutineer(*args, "--allow-empty", chdir: proj)
      assert_equal 0, status.exitstatus, err
    end
  end

  # Mutants only in sources with no paired test: no mutant ran, so the run
  # exits 3 unless --allow-empty, on a full scan and on --since (KTD4).
  def test_empty_run_with_only_unpaired_mutants_exits_three_unless_allow_empty
    with_unpaired_mix do |proj, args|
      init_git_project(proj)
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "mutants are in sources with no paired test"
      assert_includes err, "The run exits 3. Pass --allow-empty (or allow_empty: true) if that is expected."
      _, err, status = mutineer(*args, "--allow-empty", chdir: proj)
      assert_equal 0, status.exitstatus, err

      File.write(File.join(proj, "lib", "calc.rb"), File.read(File.join(proj, "lib", "calc.rb")).sub("a + b", "b + a"))
      _, err, status = mutineer(*args, "--since", "HEAD", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "in a source with no paired test"
    end
  end

  # --only that matches no method generates no mutant: exit 3.
  def test_only_that_matches_no_method_exits_three
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--only", "Calculator#nope", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "The run exits 3"
    end
  end

  # A dry run of a selection that a real run fails as empty says so. Its own
  # exit code does not change ("Cover the siblings": no mutants, all ignored,
  # all unpaired).
  def test_dry_run_of_an_empty_selection_says_the_run_exits_three
    empty_line = "mutineer: a run of this selection generates no mutants and exits 3."
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "regex", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, empty_line
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "regex", chdir: proj)
      assert_equal 3, status.exitstatus, err
    end

    with_project do |proj|
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).gsub(/^(    a .+ b)$/, '\1 # mutineer:disable-line'))
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "arithmetic", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "exits 3"
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
    end

    with_unpaired_mix do |proj, args|
      _, err, status = mutineer(*args, "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "mutants are in sources with no paired test"
      assert_includes err, "The run exits 3"
      refute_includes err, empty_line
      _, err, status = mutineer(*args, chdir: proj)
      assert_equal 3, status.exitstatus, err

      # Every source unpaired: the real run exits 2 (no test found), so the
      # dry run makes no exit-3 claim.
      _, err, status = mutineer("run", "lib/calc.rb", "--operators", "arithmetic", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "exits 3"
      _, err, status = mutineer("run", "lib/calc.rb", "--operators", "arithmetic", chdir: proj)
      assert_equal 2, status.exitstatus, err

      # The same with a boot file: the real run exits 2 ("--boot/--rails
      # requires at least one --test file").
      File.write(File.join(proj, "boot.rb"), "")
      _, err, status = mutineer("run", "lib/calc.rb", "--operators", "arithmetic", "--boot", "boot.rb", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "exits 3"
      _, err, status = mutineer("run", "lib/calc.rb", "--operators", "arithmetic", "--boot", "boot.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
    end
  end

  # lib/paired.rb (a test, no arithmetic mutant) and lib/calc.rb (mutants, no test).
  def with_unpaired_mix
    with_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib"))
      FileUtils.mkdir_p(File.join(proj, "test"))
      File.write(File.join(proj, "lib", "paired.rb"), "class Paired\n  def name = :paired\nend\n")
      File.write(File.join(proj, "test", "paired_test.rb"),
                 "require \"minitest/autorun\"\nrequire_relative \"../lib/paired\"\n" \
                 "class PairedTest < Minitest::Test\n  def test_name = assert_equal(:paired, Paired.new.name)\nend\n")
      FileUtils.cp(File.join(proj, "calculator.rb"), File.join(proj, "lib", "calc.rb"))
      yield proj, ["run", "lib/paired.rb", "lib/calc.rb", "--operators", "arithmetic"]
    end
  end

  # A --since run whose only mutants are in an unpaired source, and whose
  # changes touch no mutable line, has nothing to test: exit 0 (review P2-1).
  def test_since_run_with_mutants_only_in_an_unpaired_source_and_no_changes_passes
    with_unpaired_mix do |proj, args|
      init_git_project(proj)
      File.write(File.join(proj, "lib", "calc.rb"), File.read(File.join(proj, "lib", "calc.rb")) + "# note\n")
      _, err, status = mutineer(*args, "--since", "HEAD", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "nothing to test in the changes since HEAD"
      _, err, status = mutineer(*args, "--since", "HEAD", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "exits 3"
    end
  end

  # An untracked source has no git diff. --since must still mutate it, or a
  # weak suite passes the threshold with zero mutants scored.
  def test_since_keeps_untracked_source_and_fails_a_weak_suite
    with_project do |proj|
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add calculator_weak_test.rb], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                              "--since", "HEAD", "--threshold", "90", "--format", "json",
                              "--output", "r.json", chdir: proj)
      assert_equal 1, status.exitstatus
      assert_operator JSON.parse(File.read(File.join(proj, "r.json")))["summary"]["total"], :>, 0
    end
  end

  def test_json_output_round_trips_to_file
    with_project do |proj|
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                              "--format", "json", "--output", "report.json", chdir: proj)
      assert_equal 0, status.exitstatus
      doc = JSON.parse(File.read(File.join(proj, "report.json")))
      assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"]
      assert_equal 100.0, doc["summary"]["score"]
      assert_equal doc["summary"]["killed"], doc["killed"].size
      # #498: each killed diff applies to the source it names.
      system("git", "init", "-q", chdir: proj, exception: true) unless File.directory?(File.join(proj, ".git"))
      doc["killed"].each do |entry|
        _, err, st = Open3.capture3("git", "apply", "--unidiff-zero", "--check", stdin_data: entry["diff"], chdir: proj)
        assert st.success?, "#{entry["id"]}: #{err}"
      end
    end
  end

  # #495: an in-process run times every phase and each mutant run, and the
  # human summary prints the Time line. Types and order only, never values.
  def test_json_report_times_the_run_and_each_mutant
    with_project do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      timing = doc.fetch("timing")
      assert_equal %w[total_seconds boot_seconds coverage_seconds clean_check_seconds mutants_seconds], timing.keys
      %w[total_seconds boot_seconds coverage_seconds mutants_seconds].each { |k| assert_kind_of Numeric, timing[k], k }
      assert_operator timing["total_seconds"], :>=, timing["mutants_seconds"]
      refute_empty doc["killed"]
      doc["killed"].each { |entry| assert_kind_of Numeric, entry["seconds"], entry["id"] }

      text, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_match(/^Time: +\d+\.\d{3}s +\(boot \d+\.\d{3}s, coverage \d+\.\d{3}s, clean check (n\/a|\d+\.\d{3}s), mutants \d+\.\d{3}s;/, text)
    end
  end

  # #495: a run with no job to run times nothing but the total.
  def test_timing_phases_are_null_when_no_mutant_runs
    with_project do |proj|
      init_git_project(proj)
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--since", "HEAD", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      timing = JSON.parse(out).fetch("timing")
      assert_kind_of Numeric, timing["total_seconds"]
      assert_equal [nil, nil, nil, nil], timing.values_at("boot_seconds", "coverage_seconds", "clean_check_seconds",
                                                          "mutants_seconds")
    end
  end

  # #495: an in-process run whose operators give no mutant still boots and
  # captures coverage, but mutants_seconds is null, never 0.0.
  def test_mutants_seconds_is_null_with_no_job
    with_project do |proj|
      out, err, = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                           "--operators", "regex", "--format", "json", chdir: proj)
      doc = JSON.parse(out)
      assert_equal 0, doc["summary"]["total"], err
      assert_nil doc.fetch("timing")["mutants_seconds"]
      assert_kind_of Numeric, doc["timing"]["boot_seconds"]
    end
  end

  def test_strategy_surgical_smoke
    with_project do |proj|
      _, _, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                              "--strategy", "redefine", chdir: proj)
      assert_equal 0, status.exitstatus
    end
  end

  # A syntactically invalid source is reported cleanly, not as a raw backtrace.
  def test_syntax_error_source_is_handled_cleanly
    with_project do |proj|
      File.write(File.join(proj, "broken.rb"), "def oops(\n")
      _, err, status = mutineer("run", "broken.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 3, status.exitstatus
      assert_includes err, "mutineer: cannot load broken.rb: SyntaxError"
      refute_includes err, "cli.rb:", "no internal backtrace should leak"
    end
  end

  # #288: a load error in the tool process can quote DATABASE_URL. The run
  # prints one redacted line and exits 3, with no backtrace unless --verbose.
  BAD_DATABASE_URL = "postgres://u:s3cret@ho st/db"
  # A boot file that fails the way Rails does on a malformed DATABASE_URL.
  URI_BOOT = %(require "uri"\nURI.parse(ENV.fetch("DATABASE_URL"))\n)

  def run_with_boot(boot_source, *flags)
    with_project do |proj|
      File.write(File.join(proj, "boot.rb"), boot_source)
      return mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--boot", "boot.rb",
                      *flags, chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })
    end
  end

  def backtrace_lines(err)
    err.lines.grep(/\A\s/)
  end

  # #631: in the run phase an ArgumentError is a defect, not a usage error.
  def test_an_argument_error_in_the_run_phase_exits_three_from_start
    with_project do |proj|
      status = nil
      _, err = capture_io do
        Mutineer::CLI.stub(:execute, ->(_config) { raise ArgumentError, "boom631" }) do
          status = assert_raises(SystemExit) do
            Dir.chdir(proj) { Mutineer::CLI.start(["run", "calculator.rb", "--test", "calculator_strong_test.rb"]) }
          end
        end
      end
      assert_equal 3, status.status
      assert_includes err, "boom631"
      assert_match BACKTRACE_LINE, err
    end
  end

  # #631: the backtrace that --verbose adds to a system error is redacted too.
  def test_a_verbose_system_error_backtrace_hides_the_password
    with_project do |proj|
      File.write(File.join(proj, ".env"), "DATABASE_URL=postgres://u:s3cret@host/db\n")
      status = nil
      error = Errno::ENOENT.new("x")
      error.set_backtrace(["/app/postgres://u:s3cret@host/db.rb:1:in 'boom631'"])
      _, err = capture_io do
        Mutineer::CLI.stub(:execute, ->(_config) { raise error }) do
          status = assert_raises(SystemExit) do
            Dir.chdir(proj) { Mutineer::CLI.start(["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--verbose"]) }
          end
        end
      end
      assert_equal 3, status.status
      assert_includes err, "the run stopped on a system error"
      assert_includes err, "boom631"
      refute_includes err, "s3cret"
    end
  end

  # #341: an unexpected error is printed redacted, with exit 3, instead of
  # reaching Ruby's default printer with the raw password.
  def test_unexpected_error_is_redacted_and_exits_3
    cli = Mutineer::CLI.singleton_class
    original = Mutineer::CLI.method(:run)
    cli.send(:define_method, :run) { |_config| raise "cannot connect: s3cret" }
    previous = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = BAD_DATABASE_URL
    with_project do |proj|
      status = nil
      _, err = capture_io do
        status = assert_raises(SystemExit) do
          Dir.chdir(proj) { Mutineer::CLI.start(["run", "calculator.rb", "--test", "calculator_strong_test.rb"]) }
        end
      end
      assert_equal 3, status.status
      assert_includes err, "mutineer: "
      assert_includes err, "cannot connect: [REDACTED]"
      refute_includes err, "s3cret"
    end
  ensure
    cli.send(:define_method, :run, original)
    previous ? ENV["DATABASE_URL"] = previous : ENV.delete("DATABASE_URL")
  end

  # A ScriptError (NotImplementedError here) is caught by the last-resort
  # handler too, so it cannot reach Ruby's printer unredacted (#341).
  def test_unexpected_script_error_is_redacted_and_exits_3
    cli = Mutineer::CLI.singleton_class
    original = Mutineer::CLI.method(:run)
    cli.send(:define_method, :run) { |_config| raise NotImplementedError, "adapter: s3cret" }
    previous = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = BAD_DATABASE_URL
    with_project do |proj|
      status = nil
      _, err = capture_io do
        status = assert_raises(SystemExit) do
          Dir.chdir(proj) { Mutineer::CLI.start(["run", "calculator.rb", "--test", "calculator_strong_test.rb"]) }
        end
      end
      assert_equal 3, status.status
      assert_includes err, "adapter: [REDACTED]"
      refute_includes err, "s3cret"
    end
  ensure
    cli.send(:define_method, :run, original)
    previous ? ENV["DATABASE_URL"] = previous : ENV.delete("DATABASE_URL")
  end

  # #364 repro (the reporter's files): a run under the default reload
  # strategy kills its one mutant and prints no constant-redefinition warning.
  def test_reload_run_prints_no_constant_redefinition_warnings
    Dir.mktmpdir("mutineer-proj") do |proj|
      %w[constant_reload.rb constant_reload_test.rb].each { |f| FileUtils.cp(File.join(FIXTURES, f), proj) }
      out, err, status = mutineer("run", "constant_reload.rb", "--test", "constant_reload_test.rb",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      summary = JSON.parse(out).fetch("summary")
      assert_equal [1, 1, 0], summary.values_at("total", "killed", "survived")
      refute_match(/already initialized constant|previous definition of/, err)
    end
  end

  def test_ambiguous_option_is_a_usage_error
    _, err, status = mutineer("--ver")
    assert_equal 2, status.exitstatus
    assert_match(/\Amutineer: ambiguous option: --ver/, err)
  end

  # #739: --capture-only made --cap to --capture- ambiguous (STABILITY.md).
  def test_capture_prefix_is_ambiguous
    _, err, status = mutineer("run", "x.rb", "--cap", "5")
    assert_equal 2, status.exitstatus
    assert_match(/\Amutineer: ambiguous option: --cap/, err)
  end

  # The subcommands parse their own options; a malformed one exits 2 there too.
  def test_malformed_subcommand_options_are_usage_errors
    [%w[init --force=1], %w[triage report.json --all=1]].each do |argv|
      _, err, status = mutineer(*argv)
      assert_equal 2, status.exitstatus, "#{argv.join(' ')}: #{err}"
      assert_match(/\Amutineer: needless argument: --(force|all)=1/, err)
    end
  end

  def test_boot_error_hides_the_database_password
    _, err, status = run_with_boot(URI_BOOT)

    assert_equal 3, status.exitstatus, err
    assert_includes err, "mutineer: cannot load boot.rb: URI::InvalidURIError"
    assert_includes err, "[REDACTED]"
    refute_includes err, "s3cret"
    assert_empty backtrace_lines(err)
    assert_includes err, "mutineer: re-run with --verbose for the backtrace and causes"
  end

  def test_boot_error_prints_a_redacted_backtrace_under_verbose
    _, err, status = run_with_boot(URI_BOOT, "--verbose")

    assert_equal 3, status.exitstatus, err
    assert_includes err, "boot.rb:2"
    refute_includes err, "s3cret"
    refute_includes err, "re-run with --verbose"
  end

  def test_boot_error_prints_a_redacted_cause_under_verbose
    boot = <<~RUBY
      require "uri"
      begin
        URI.parse(ENV.fetch("DATABASE_URL"))
      rescue URI::InvalidURIError
        raise "boot failed"
      end
    RUBY
    _, err, status = run_with_boot(boot, "--verbose")

    assert_equal 3, status.exitstatus, err
    assert_includes err, "mutineer: caused by: URI::InvalidURIError"
    assert_includes err, "[REDACTED]"
    refute_includes err, "s3cret"
  end

  def test_boot_load_error_exits_three_cleanly
    _, err, status = run_with_boot(%(require "no_such_gem_288"\n))

    assert_equal 3, status.exitstatus, err
    assert_includes err, "mutineer: cannot load boot.rb: LoadError"
    assert_empty backtrace_lines(err)
  end

  def test_require_file_error_hides_the_password
    with_project do |proj|
      File.write(File.join(proj, "extra.rb"), %(raise "no db: #{BAD_DATABASE_URL}"\n))
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - extra.rb\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })

      assert_equal 3, status.exitstatus, err
      assert_includes err, "mutineer: cannot load extra.rb: RuntimeError"
      refute_includes err, "s3cret"
      assert_empty backtrace_lines(err)
    end
  end

  # A non-ASCII path next to a Latin-1 message must not break the message
  # build, or Ruby would print the raw error as the cause.
  def test_boot_error_with_a_non_ascii_path_and_latin1_message_hides_the_password
    with_project do |proj|
      File.write(File.join(proj, "bööt.rb"), %(raise "caf\\xE9 #{BAD_DATABASE_URL}".dup.force_encoding("ISO-8859-1")\n))
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--boot", "bööt.rb",
                                chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })

      assert_equal 3, status.exitstatus, err
      assert_includes err, "mutineer: cannot load bööt.rb: RuntimeError"
      refute_includes err.b, "s3cret".b
    end
  end

  def test_boot_path_ruby_cannot_expand_stays_a_usage_error
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--boot", "~nosuchuser288/boot.rb", chdir: proj)

      assert_equal 2, status.exitstatus, err
      refute_includes err, "cannot load"
    end
  end

  def test_missing_boot_file_is_a_usage_error
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--boot", "missing_boot.rb", chdir: proj)

      assert_equal 2, status.exitstatus, err
      assert_includes err, "missing_boot.rb"
      refute_includes err, "cannot load"
    end
  end

  def test_missing_boot_file_is_a_usage_error_for_empty_since
    with_project do |proj|
      init_git_project(proj)
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--boot", "missing_boot.rb", "--since", "HEAD", chdir: proj)

      assert_equal 2, status.exitstatus, err
      assert_includes err, "missing_boot.rb"
      refute_includes err, "cannot load"
    end
  end

  # #631: an empty --since run returns before it uses these values, so it exited 0.
  def test_empty_since_run_rejects_a_value_the_run_cannot_use
    with_project do |proj|
      File.write(File.join(proj, "boot.rb"), "require_relative \"calculator\"\n")
      init_git_project(proj)
      {
        ["--cache-dir", "~nosuchuser631/x"] => "nosuchuser631",
        ["--boot", "boot.rb", "--coverage-from", "~nosuchuser631/c.json"] => "nosuchuser631",
        ["--test-command", "ruby 'x %{files}"] => "Unmatched"
      }.each do |args, text|
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--since", "HEAD", *args, chdir: proj)

        assert_equal 2, status.exitstatus, "#{args}: #{err}"
        assert_includes err, text
      end
    end
  end

  def test_missing_boot_file_is_a_usage_error_under_daemon
    with_project do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--boot", "missing_boot.rb", "--daemon", chdir: proj)

      assert_equal 2, status.exitstatus, err
      assert_includes err, "missing_boot.rb"
      refute_includes err, "daemon"
    end
  end

  # The boot file can create a require: file, so the check is at load time (#631).
  def test_a_require_file_that_the_boot_file_creates_is_not_missing
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "require: [generated.rb]\n")
      File.write(File.join(proj, "boot.rb"), <<~RUBY)
        File.write(File.join(__dir__, "generated.rb"), "GENERATED = true\\n")
        require_relative "calculator"
      RUBY
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--boot", "boot.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_match(/score: 100\.0%/, out)
    end
  end

  def test_missing_require_file_is_a_usage_error
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - missing_extra.rb\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)

      assert_equal 2, status.exitstatus, err
      assert_includes err, "missing_extra.rb"
      refute_includes err, "cannot load"
    end
  end

  def test_missing_require_file_is_a_usage_error_for_empty_since
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - missing_extra.rb\n")
      init_git_project(proj)
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--since", "HEAD", chdir: proj)

      assert_equal 2, status.exitstatus, err
      assert_includes err, "missing_extra.rb"
      refute_includes err, "cannot load"
    end
  end

  # #396: the reported in-process shape. A comment-only diff, a red suite and
  # a boot file that raises. The run exits 0 and names the empty diff. The
  # suite does not run and the boot file does not load. --boot is the same
  # Runner path as --rails --no-daemon.
  def test_comment_only_since_run_skips_a_red_suite_and_a_raising_boot
    with_project do |proj|
      marker = File.join(proj, "ran.txt")
      File.write(File.join(proj, "red_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calculator"
        class RedSuiteTest < Minitest::Test
          def test_fails
            File.write(#{marker.dump}, "ran")
            flunk "red suite"
          end
        end
      RUBY
      File.write(File.join(proj, "boot.rb"), "raise \"must not boot\"\n")
      init_git_project(proj)
      calc = File.join(proj, "calculator.rb")
      File.write(calc, File.read(calc).sub("class Calculator\n", "class Calculator\n  # note\n"))
      _out, err, status = mutineer("run", "calculator.rb", "--test", "red_test.rb", "--boot", "boot.rb",
                                   "--since", "HEAD", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "nothing to test in the changes since HEAD"
      refute_includes err, "not green"
      refute_includes err, "must not boot"
      refute_path_exists marker
    end
  end

  def test_boot_not_implemented_error_exits_three_cleanly
    _, err, status = run_with_boot(%(raise NotImplementedError, "adapter for #{BAD_DATABASE_URL}"\n))

    assert_equal 3, status.exitstatus, err
    assert_includes err, "mutineer: cannot load boot.rb: NotImplementedError"
    refute_includes err, "s3cret"
  end

  # The clean-suite check writes a failing test's report to stderr; a test that
  # fails on a database error can quote DATABASE_URL.
  def test_failing_clean_suite_report_hides_the_password
    with_project do |proj|
      File.write(File.join(proj, "fail_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calculator"
        class FailTest < Minitest::Test
          def test_db = flunk("no db: \#{ENV.fetch("DATABASE_URL")}")
        end
      RUBY
      _, err, status = mutineer("run", "calculator.rb", "--test", "fail_test.rb",
                                chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })

      assert_equal 3, status.exitstatus, err
      assert_includes err, "no db: postgres://u:[REDACTED]@ho st/db"
      refute_includes err, "s3cret"
    end
  end

  def test_test_file_load_error_in_the_clean_suite_hides_the_password
    with_project do |proj|
      File.write(File.join(proj, "boom_test.rb"), %(raise "cannot connect: \#{ENV.fetch("DATABASE_URL")}"\n))
      _, err, status = mutineer("run", "calculator.rb", "--test", "boom_test.rb",
                                chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })

      assert_equal 3, status.exitstatus, err
      assert_includes err, "[mutineer] load failed: RuntimeError: cannot connect: postgres://u:[REDACTED]@ho st/db"
      assert_includes err, "[mutineer] re-run with --verbose for the backtrace"
      refute_includes err, "s3cret"

      _, err, = mutineer("run", "calculator.rb", "--test", "boom_test.rb", "--verbose",
                         chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })

      assert_includes err, "boom_test.rb:1"
      refute_includes err, "s3cret"
    end
  end

  def test_source_argument_error_at_load_exits_three
    with_project do |proj|
      File.write(File.join(proj, "bad.rb"), %(def one = 1\nraise ArgumentError, "bad #{BAD_DATABASE_URL}"\n))
      _, err, status = mutineer("run", "bad.rb", "--test", "calculator_strong_test.rb",
                                chdir: proj, env: { "DATABASE_URL" => BAD_DATABASE_URL })

      assert_equal 3, status.exitstatus, err
      assert_includes err, "cannot load"
      refute_includes err, "s3cret"
      refute_includes err, "needs other files loaded first"
    end
  end

  # #376: cart.rb reads Shop::Price at load and does not load it. The reported
  # files, copied into a temp project so the run cannot see this checkout.
  SOURCE_NEEDS_BOOT = File.join(FIXTURES, "source_needs_boot")
  # The extra stderr line, word for word. A change to the hint fails this.
  SOURCE_NEEDS_BOOT_LINE = "mutineer: a source that needs other files loaded first takes them from " \
                           "`boot:` (or `--boot`), which loads before the sources; " \
                           "`require:` files load after them"

  def with_source_needs_boot
    Dir.mktmpdir("mutineer-needs-boot") do |proj|
      FileUtils.cp_r("#{SOURCE_NEEDS_BOOT}/.", proj)
      # A file here stops config walk-up from picking up a parent .mutineer.yml.
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      yield proj
    end
  end

  def assert_source_needs_boot(err, path)
    assert_includes err, "mutineer: cannot load #{path}"
    assert_includes err, SOURCE_NEEDS_BOOT_LINE
  end

  # The reporter's gem: running cart.rb alone raises NameError, prints the
  # boot hint, and writes no report. require: still loads after the source.
  def test_source_that_cannot_load_alone_points_at_boot
    with_source_needs_boot do |proj|
      out, err, status = mutineer("run", "lib/shop/cart.rb", "--test", "test/test_cart.rb",
                                  "--format", "json", "--output", "report.json", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_equal "", out
      refute File.exist?(File.join(proj, "report.json")), "a load failure writes no report"
      assert_source_needs_boot(err, "lib/shop/cart.rb: NameError: uninitialized constant Shop::Cart::Price")
      assert_includes err, "mutineer: re-run with --verbose for the backtrace and causes"
      assert_empty backtrace_lines(err)

      _, verbose, verbose_status = mutineer("run", "lib/shop/cart.rb", "--test", "test/test_cart.rb",
                                            "--verbose", chdir: proj)
      assert_equal 3, verbose_status.exitstatus, verbose
      assert_source_needs_boot(verbose, "lib/shop/cart.rb: NameError")
      assert_includes verbose, "cart.rb:"
      refute_includes verbose, "re-run with --verbose"

      _, redefine, redefine_status = mutineer("run", "lib/shop/cart.rb", "--test", "test/test_cart.rb",
                                              "--strategy", "redefine", chdir: proj)
      assert_equal 3, redefine_status.exitstatus, redefine
      assert_source_needs_boot(redefine, "lib/shop/cart.rb: NameError")
    end
  end

  # #217: require: loads after the sources, so it cannot define Price first.
  def test_require_does_not_load_before_a_source_that_needs_it
    ["require:\n  - lib/shop.rb\n", "require:\n  - lib/shop/price.rb\n"].each do |yaml|
      with_source_needs_boot do |proj|
        File.write(File.join(proj, ".mutineer.yml"), yaml)
        _, err, status = mutineer("run", "lib/shop/cart.rb", "--test", "test/test_cart.rb", chdir: proj)
        assert_equal 3, status.exitstatus, err
        assert_source_needs_boot(err, "lib/shop/cart.rb: NameError: uninitialized constant Shop::Cart::Price")
        refute_includes err, "cannot load lib/shop.rb"
        refute_includes err, "cannot load lib/shop/price.rb"
      end
    end
  end

  # boot: and --boot load the entry file first, so the one arithmetic mutant
  # (`*` -> `/`) is killed. Listing the entry file as a source does the same.
  def test_boot_runs_a_source_that_cannot_load_alone
    expectations = [
      ["boot: lib/shop.rb\n", []],
      ["threshold: 0\n", ["--boot", "lib/shop.rb"]]
    ]
    expectations.each do |yaml, flags|
      with_source_needs_boot do |proj|
        File.write(File.join(proj, ".mutineer.yml"), yaml)
        out, err, status = mutineer("run", "lib/shop/cart.rb", "--test", "test/test_cart.rb",
                                    "--format", "json", *flags, chdir: proj)
        assert_equal 0, status.exitstatus, err
        refute_includes err, "needs other files loaded first"
        doc = JSON.parse(out)
        assert_equal [1, 1, 100.0], doc["summary"].values_at("total", "killed", "score")
        killed = doc.fetch("killed")
        assert_equal ["Shop::Cart.total", "arithmetic", "*"],
                     killed.fetch(0).values_at("subject", "operator", "token")
      end
    end
  end

  def test_listing_the_entry_file_before_the_source_runs_it
    with_source_needs_boot do |proj|
      out, err, status = mutineer("run", "lib/shop.rb", "lib/shop/cart.rb", "--test", "test/test_cart.rb",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "needs other files loaded first"
      doc = JSON.parse(out)
      assert_equal [1, 1, 100.0], doc["summary"].values_at("total", "killed", "score")
      assert_equal "Shop::Cart.total", doc.fetch("killed").fetch(0).fetch("subject")
    end
  end

  # The hint is the NameError rule, not the shop example: a missing constant,
  # a missing local, and a missing method.
  def test_name_error_shapes_at_source_load_point_at_boot
    {
      "VALUE = MissingConst376\n" => "NameError",
      "VALUE = unknown_size_376\n" => "NameError",
      "VALUE = nil.no_such_method_376\n" => "NoMethodError"
    }.each do |body, error_class|
      with_project do |proj|
        File.write(File.join(proj, "box.rb"), "class Box\n  #{body}  def self.size = VALUE\nend\n")
        _, err, status = mutineer("run", "box.rb", "--test", "calculator_strong_test.rb", chdir: proj)
        assert_equal 3, status.exitstatus, err
        assert_source_needs_boot(err, "box.rb: #{error_class}")
      end
    end
  end

  # A load error that is not a NameError, and a NameError that is not a source,
  # stay on the old one-line message.
  def test_other_load_errors_do_not_point_at_boot
    {
      "raise 'plain'\n" => "RuntimeError",
      "require 'no_such_gem_376'\n" => "LoadError",
      "raise NotImplementedError, 'adapter'\n" => "NotImplementedError",
      "def oops(\n" => "SyntaxError",
      "begin\n  MissingWrapped376\nrescue NameError\n  raise 'wrapped'\nend\n" => "RuntimeError"
    }.each do |body, error_class|
      with_project do |proj|
        File.write(File.join(proj, "bad.rb"), body)
        _, err, status = mutineer("run", "bad.rb", "--test", "calculator_strong_test.rb", chdir: proj)
        assert_equal 3, status.exitstatus, err
        assert_includes err, "mutineer: cannot load bad.rb: #{error_class}"
        refute_includes err, "needs other files loaded first"
      end
    end

    with_project do |proj|
      File.write(File.join(proj, "boot.rb"), "MissingBoot376\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--boot", "boot.rb", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "mutineer: cannot load boot.rb: NameError"
      refute_includes err, "needs other files loaded first"
    end

    with_project do |proj|
      File.write(File.join(proj, "extra.rb"), "MissingRequire376\n")
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - extra.rb\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "mutineer: cannot load extra.rb: NameError"
      refute_includes err, "needs other files loaded first"
    end
  end

  # A dry run parses the source and does not load it, so there is no hint.
  def test_dry_run_does_not_load_a_source_that_cannot_load_alone
    with_source_needs_boot do |proj|
      out, err, status = mutineer("run", "lib/shop/cart.rb", "--dry-run", "--test", "test/test_cart.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "needs other files loaded first"
      assert_includes out, "Shop::Cart.total"
      assert_includes out, "arithmetic"
    end
  end

  # #491: every spelling of the flag reaches the config, and each entry must
  # be a directory. A dry run still checks, so a typo exits 2 before any work.
  def test_load_path_flag_forms_and_directory_check
    with_project do |proj|
      root = File.realpath(proj)
      FileUtils.mkdir_p(File.join(proj, "support"))
      ["-Inope", "-I nope", "--load-path nope", "--load-path=nope"].each do |form|
        _, err, status = mutineer("run", "--dry-run", "calculator.rb", *form.split, chdir: proj)
        assert_equal 2, status.exitstatus, form
        assert_equal "mutineer: not a directory: #{root}/nope (--load-path)\n", err, form
      end

      _, err, status = mutineer("run", "--dry-run", "calculator.rb", "-I", "a", "-I", "support", "-I", "calculator.rb",
                                chdir: proj)
      assert_equal 2, status.exitstatus
      assert_equal "mutineer: not a directory: #{root}/a, #{root}/calculator.rb (--load-path)\n", err,
                   "every bad entry on one line; a file is not a directory"

      File.write(File.join(proj, ".mutineer.yml"), "load_path: gone\n")
      _, err, status = mutineer("run", "--dry-run", "calculator.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "mutineer: not a directory: #{root}/gone (load_path in .mutineer.yml)"
      _, err, status = mutineer("run", "--dry-run", "calculator.rb", "-I", "support", chdir: proj)
      assert_equal 0, status.exitstatus, "-I replaces the file's list: #{err}"
      File.delete(File.join(proj, ".mutineer.yml"))

      _, err, status = mutineer("run", "--dry-run", "calculator.rb", "-I", "", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_equal "mutineer: --load-path must name a directory, not blank (got: \"\")\n", err
      _, err, status = mutineer("run", "--dry-run", "calculator.rb", "-I", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "missing argument: -I"
    end
  end

  def test_help_documents_load_path
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    entry = out[/^  --load-path DIR, -I DIR.*?(?=^  --)/m].to_s
    %w[$LOAD_PATH replaces --test-command RUBYLIB].each { |word| assert_includes entry, word }
  end

  # #8: --verbose is documented and both it and its --debug alias are accepted
  # flags (not "invalid option") — a clean run still exits 0.
  def test_help_documents_verbose
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    assert_includes out, "--verbose"
  end

  # #376: --boot is how a gem loads a file that cannot load alone, not a Rails-only flag.
  def test_help_describes_boot_for_a_gem_entry_file
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    boot = out.lines.drop_while { |line| !line.include?("--boot FILE") }.take(3).join
    assert_includes boot, "before the sources"
    assert_includes boot, "lib/<name>.rb"
    refute_includes boot, "Rails apps"
  end

  def test_verbose_and_debug_are_accepted_flags
    with_project do |proj|
      %w[--verbose --debug].each do |flag|
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  flag, chdir: proj)
        assert_equal 0, status.exitstatus, "#{flag} should be accepted"
        refute_includes err, "invalid option"
      end
    end
  end

  # #22: --dry-run honors suppression — a `# mutineer:disable-line` mutation is
  # omitted from the listing and counted as "ignored (suppressed)".
  def test_dry_run_honors_suppression
    out, _, status = mutineer("run", File.join(FIXTURES, "equivalent.rb"), "--dry-run", chdir: ROOT)
    assert_equal 0, status.exitstatus
    assert_match(/ignored \(suppressed\)/, out)
    refute_match(/Equivalent#add/, out, "the disable-line'd add mutation must not be listed")
    assert_match(/Equivalent#double/, out, "the non-suppressed mutation is still listed")
  end

  # 2.0 (#244 KTD3): an old-format ignore entry suppresses nothing. The run
  # warns once and names `mutineer migrate`; the entry is in unmatched_ignores.
  def test_old_format_ignore_entry_does_not_suppress_and_warns
    with_project do |proj|
      old, new = calculator_ids(proj)
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{old}\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--operators", "arithmetic", "--jobs", "1", "--format", "json",
                                  chdir: proj)
      assert_equal 0, status.exitstatus, err
      warnings = legacy_warnings(err)
      assert_equal 1, warnings.size, err
      assert_equal old_id_line(old), warnings.first
      doc = JSON.parse(out)
      assert_equal 0, doc["summary"]["ignored"]
      assert_includes doc["killed"].map { |row| row["id"] }, new
      assert_equal [old], doc["summary"]["unmatched_ignores"]
      refute doc["summary"].key?("legacy_id_matches")
      assert_empty unmatched_warnings(err)
    end
  end

  # AE8: migrate rewrites the 1.x id, and the next run ignores that mutant
  # with no warning.
  def test_migrate_then_run_ignores_the_same_mutant_with_no_warning
    with_project do |proj|
      old, new = calculator_ids(proj)
      path = File.join(proj, ".mutineer.yml")
      File.write(path, "ignore:\n  - #{old}\noperators:\n  - arithmetic\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--jobs", "1", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, legacy_warnings(err).size, err
      assert_includes JSON.parse(out)["killed"].map { |row| row["id"] }, new

      _, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes File.read(path), "- #{new}\n"
      refute_match(/^[[:space:]]*- #{old}$/, File.read(path))

      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--jobs", "1", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_empty legacy_warnings(err), err
      assert_empty unmatched_warnings(err), err
      doc = JSON.parse(out)
      assert_includes doc["ignored"].map { |row| row["id"] }, new
      refute_includes doc["killed"].map { |row| row["id"] }, new
      assert_equal [], doc["summary"]["unmatched_ignores"]
    end
  end

  # AE10. Limit L9 (#680): migrate keeps the match the last 1.x release made.
  # `3e6f2df2f256` is line 4 of Shop#pick after #460 declined line 3, not line 3.
  def test_migrate_keeps_the_match_of_the_last_1_x_release
    source = "class Shop\n  def pick(xs, ys)\n    xs.first\n    ys.first\n  end\nend\n"
    Dir.mktmpdir("mutineer-shop") do |root|
      FileUtils.mkdir_p(File.join(root, "lib"))
      file = File.join(root, "lib/shop.rb")
      File.write(file, source)
      File.write(File.join(root, ".mutineer.yml"), "ignore:\n  - 3e6f2df2f256\noperators:\n  - collection_method\n")
      subject = Mutineer::Project.discover([file]).first
      open = Class.new(Mutineer::Mutators::CollectionMethod) do
        def equivalent_swap?(_node) = false
      end
      operator = open.new
      live = operator.mutations_for(subject, source)
      ids = Mutineer::MutantId.for_subject(subject, source, live, path: "lib/shop.rb",
                                                              candidates: operator.candidates)
      line3 = live.zip(ids).find { |mutation, _id| Mutineer::Parser.line_at(source, mutation.start_offset) == 3 }.last
      out, err, status = mutineer("migrate", "--dry-run", "lib/shop.rb", chdir: root)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "[mutineer] 3e6f2df2f256 -> a7d42844c460"
      refute_includes out, "3e6f2df2f256 -> #{line3}"
    end
  end

  # AE12: every 1.x ignore entry of the run is one stderr line.
  def test_many_old_ignore_entries_print_one_line
    Dir.mktmpdir("mutineer-olds") do |root|
      body = Array.new(30) { |i| "  def m#{i}(a, b)\n    a + b\n  end" }.join("\n")
      File.write(File.join(root, "sums.rb"), "class Sums\n#{body}\nend\n")
      config = Mutineer::Config.new(sources: [File.join(root, "sums.rb")], project_root: root,
                                    operators: %w[arithmetic])
      _jobs, _ignored, _source_map, extras = Mutineer::JobPlan.collect_jobs(config, [Mutineer::Mutators::Arithmetic])
      olds = extras[:id_map].values
      assert_equal 30, olds.size
      File.write(File.join(root, ".mutineer.yml"),
                 "ignore:\n#{olds.map { |id| "  - #{id}\n" }.join}operators:\n  - arithmetic\n")
      _out, err, status = mutineer("run", "sums.rb", "--dry-run", "--operators", "arithmetic", chdir: root)
      assert_equal 0, status.exitstatus, err
      warnings = legacy_warnings(err)
      assert_equal [old_id_line(olds)], warnings, err
      assert_empty unmatched_warnings(err), err
    end
  end

  # An old id in a mapping matches nothing either (D1), and warns the same way.
  def test_an_old_ignore_mapping_suppresses_nothing_and_warns
    with_project do |proj|
      old, = calculator_ids(proj)
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - id: #{old}\n    reason: same value\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--operators", "arithmetic", "--jobs", "1", "--format", "json",
                                  chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 0, JSON.parse(out)["summary"]["ignored"]
      assert_equal 1, legacy_warnings(err).size, err
    end
  end

  # R10: under --only the stale-entry check is off, but an old id that hits a
  # mutant of the run still warns: that is a fact about this run.
  def test_only_run_still_warns_about_an_old_ignore_id
    with_project do |proj|
      old, = calculator_ids(proj)
      stale = "0123456789ab"
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{old}\n  - #{stale}\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--only", "Calculator#add", "--operators", "arithmetic", "--jobs", "1",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, legacy_warnings(err).size, err
      assert_empty unmatched_warnings(err)
      assert_equal [old], JSON.parse(out)["summary"]["unmatched_ignores"]
    end
  end

  def test_new_format_ignore_entry_does_not_warn
    with_project do |proj|
      _, new = calculator_ids(proj)
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{new}\n")
      out, err, status = mutineer("run", "calculator.rb", "--dry-run", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_match(/1 ignored/, out)
      assert_empty legacy_warnings(err)
      assert_empty unmatched_warnings(err)
    end
  end

  # #377: a stale ignore id is named, listed, and does not change the exit code.
  # A current id in the same list is in use, so it is not named. A repeated
  # stale id is named once, in file order.
  def test_run_warns_when_an_ignore_entry_matches_no_mutant
    with_project do |proj|
      _old, current = calculator_ids(proj)
      first = "aaaaaaaaaaaa"
      second = "0123456789ab"
      File.write(File.join(proj, ".mutineer.yml"), <<~YML)
        ignore:
          - #{first}
          - #{current}
          - #{second}
          - #{first}
        operators:
          - arithmetic
      YML
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--operators", "arithmetic", "--jobs", "1", "--format", "json",
                                  chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal [first, second], doc["summary"]["unmatched_ignores"]
      assert_includes doc["ignored"].map { |row| row["id"] }, current
      assert_equal ["[mutineer] ignore entry #{first} matched no mutant in this run's sources and operators. " \
                    "If those cover its code, the entry is stale: remove it.\n",
                    "[mutineer] ignore entry #{second} matched no mutant in this run's sources and operators. " \
                    "If those cover its code, the entry is stale: remove it.\n"],
                   unmatched_warnings(err)
    end
  end

  # #377: --since narrows after matching, so an entry for a mutant outside the
  # diff is not a miss. A stale id in the same file still is.
  def test_since_does_not_warn_about_an_ignore_outside_the_diff
    with_project do |proj|
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      _old, current = calculator_ids(proj)
      stale = "0123456789ab"
      File.write(File.join(proj, ".mutineer.yml"), <<~YML)
        ignore:
          - #{current}
          - #{stale}
        operators:
          - arithmetic
      YML
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path) + "# note\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--since", "HEAD", "--operators", "arithmetic", "--jobs", "1",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal true, doc["summary"]["scoped"]
      assert_equal [stale], doc["summary"]["unmatched_ignores"]
      assert_equal 1, unmatched_warnings(err).size
      assert_includes unmatched_warnings(err).first, stale
      refute_includes unmatched_warnings(err).join, current
    end
  end

  # #377: --only narrows methods before matching, so a miss would not mean the
  # entry is stale. The warning is skipped and the list is empty.
  def test_only_skips_the_unmatched_ignore_warning
    with_project do |proj|
      _old, add_id = calculator_ids(proj)
      stale = "0123456789ab"
      File.write(File.join(proj, ".mutineer.yml"), <<~YML)
        ignore:
          - #{add_id}
          - #{stale}
        operators:
          - arithmetic
      YML
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--only", "Calculator#subtract", "--operators", "arithmetic",
                                  "--jobs", "1", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_empty unmatched_warnings(err)
      assert_equal [], JSON.parse(out)["summary"]["unmatched_ignores"]
    end
  end

  # #377: pairing drops a requested source that has no test, but its ignore
  # entries are still in use. A real run and a dry run of the same files
  # list the same unmatched ids. An old-format id in that source matches
  # nothing (2.0): it is listed, and it gets the old-id warning, not the
  # stale-entry one.
  def test_an_unpaired_source_ignore_is_not_unmatched
    Dir.mktmpdir("mutineer-unpaired") do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib"))
      FileUtils.mkdir_p(File.join(proj, "test"))
      File.write(File.join(proj, "lib/a.rb"), "class A\n  def f(x) = x + 1\nend\n")
      File.write(File.join(proj, "lib/b.rb"), "class B\n  def f(x) = x + 1\nend\n")
      File.write(File.join(proj, "test/a_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/a"
        class ATest < Minitest::Test
          def test_f = assert_equal(2, A.new.f(1))
        end
      RUBY
      b_path = File.join(proj, "lib/b.rb")
      source = File.read(b_path)
      subject = Mutineer::Project.discover([b_path]).find do |item|
        Mutineer::Mutators::Arithmetic.new.mutations_for(item, source).any?
      end
      mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
      new_id = Mutineer::MutantId.for(subject, mutation, source, path: "lib/b.rb")
      old_id = Mutineer::MutantId.legacy_for(subject, mutation, source, path: "lib/b.rb")
      stale = "0123456789ab"
      File.write(File.join(proj, ".mutineer.yml"), <<~YML)
        ignore:
          - #{new_id}
          - #{old_id}
          - #{stale}
        operators:
          - arithmetic
      YML

      out, err, status = mutineer("run", "lib/a.rb", "lib/b.rb", "--jobs", "1", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "no test found by convention for lib/b.rb"
      assert_equal [old_id, stale], JSON.parse(out)["summary"]["unmatched_ignores"]
      assert_equal [stale], unmatched_warnings(err).map { |line| line[/[0-9a-f]{12}/] }
      assert_equal 1, legacy_warnings(err).size
      assert_includes legacy_warnings(err).first, old_id
      refute_includes unmatched_warnings(err).join, new_id

      dry_out, dry_err, dry = mutineer("run", "lib/a.rb", "lib/b.rb", "--dry-run", "--format", "json", chdir: proj)
      assert_equal 0, dry.exitstatus, dry_err
      assert_equal [old_id, stale], JSON.parse(dry_out)["summary"]["unmatched_ignores"]
      assert_equal unmatched_warnings(err), unmatched_warnings(dry_err)
      assert_includes legacy_warnings(dry_err).join, old_id
    end
  end

  # #377: a run of one file warns about an entry whose mutant is in another
  # file. The text says the list covers only this run. Both files do not warn.
  def test_a_file_subset_warns_about_an_entry_in_another_file
    Dir.mktmpdir("mutineer-subset") do |proj|
      %w[a b].each do |name|
        File.write(File.join(proj, "#{name}.rb"), "class #{name.upcase}\n  def f(x) = x + 1\nend\n")
      end
      b_id = arithmetic_new_id(File.join(proj, "b.rb"), "b.rb")
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{b_id}\noperators:\n  - arithmetic\n")

      out, err, status = mutineer("run", "a.rb", "--dry-run", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal [b_id], JSON.parse(out)["summary"]["unmatched_ignores"]
      assert_includes unmatched_warnings(err).join, "this run's sources and operators"
      assert_includes unmatched_warnings(err).join, "If those cover its code, the entry is stale: remove it."

      out, err, status = mutineer("run", "a.rb", "b.rb", "--dry-run", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal [], JSON.parse(out)["summary"]["unmatched_ignores"]
      assert_empty unmatched_warnings(err)
    end
  end

  # #377: a dropped repeat's id is still current, so it is not an unmatched entry.
  def test_a_dropped_copy_ignore_is_not_unmatched
    Dir.mktmpdir("mutineer-dropped") do |root|
      path = File.join(root, "str.rb")
      File.write(path, "class Str\n  def a\n    \"hi\"\n  end\nend\n")
      ops = %w[literal_mutation string_literal]
      classes = Mutineer::MutatorRegistry.resolve(ops)
      string_only = Mutineer::Config.new(sources: [path], project_root: root, operators: %w[string_literal])
      dropped_id, old_id = Mutineer::JobPlan.collect_jobs(
        string_only, Mutineer::MutatorRegistry.resolve(%w[string_literal])
      ).last[:id_map].first
      stale = "0123456789ab"
      config = Mutineer::Config.new(sources: [path], project_root: root, operators: ops,
                                    ignore: [stale, dropped_id, old_id, stale])
      extras = Mutineer::JobPlan.collect_jobs(config, classes).last
      assert_equal [stale, old_id], Mutineer::CLI.unmatched_ignore_ids(config, extras)
      narrowed = Mutineer::Config.new(sources: [path], project_root: root, operators: ops,
                                      ignore: [stale, dropped_id], only: "Str#other")
      assert_equal [], Mutineer::CLI.unmatched_ignore_ids(narrowed, extras)

      File.write(File.join(root, ".mutineer.yml"), "ignore:\n  - #{dropped_id}\noperators:\n  - literal_mutation\n  - string_literal\n")
      _out, err, status = mutineer("run", "str.rb", "--dry-run", chdir: root)
      assert_equal 0, status.exitstatus, err
      assert_empty unmatched_warnings(err)
    end
  end

  # The new id of the first arithmetic mutant, relative to the run directory.
  def arithmetic_new_id(path, relative)
    source = File.read(path)
    subject = Mutineer::Project.discover([path]).find do |item|
      Mutineer::Mutators::Arithmetic.new.mutations_for(item, source).any?
    end
    mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
    Mutineer::MutantId.for(subject, mutation, source, path: relative)
  end

  # --dry-run --since prints the same old-format warnings as a real run. No
  # ignored count is compared: a real run does not narrow ignored results.
  def test_dry_run_with_since_prints_the_same_old_id_warning
    with_project do |proj|
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      old, = calculator_ids(proj)
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{old}\n")
      _, dry_err, dry = mutineer("run", "calculator.rb", "--dry-run", "--since", "HEAD",
                                 "--operators", "arithmetic", chdir: proj)
      _, run_err, run = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                 "--since", "HEAD", "--operators", "arithmetic", "--jobs", "1", chdir: proj)
      assert_equal 0, dry.exitstatus, dry_err
      assert_equal 0, run.exitstatus, run_err
      refute_empty legacy_warnings(dry_err)
      assert_equal legacy_warnings(run_err), legacy_warnings(dry_err)
    end
  end

  # --fail-fast stops at the first survivor, but ids are matched before the
  # run, so an old id still warns once.
  def test_fail_fast_still_warns_about_a_bare_old_ignore_id
    with_project do |proj|
      old, = calculator_ids(proj)
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{old}\n")
      _, err, = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb", "--fail-fast",
                         "--operators", "arithmetic", chdir: proj)
      assert_equal 1, legacy_warnings(err).size, err
      assert_empty unmatched_warnings(err)
    end
  end

  # #14: tier-2 operators are surfaced when they're not in the active set.
  def test_tier2_hint_lists_unused_tier2_operators
    hint = Mutineer::CLI.tier2_hint(nil) # nil => default (Tier-1) set
    Mutineer::MutatorRegistry::TIER2_NAMES.each { |op| assert_includes hint, op }
    assert_includes hint, "--operators"
  end

  def test_tier2_hint_nil_when_all_enabled
    all = Mutineer::MutatorRegistry::DEFAULT_NAMES + Mutineer::MutatorRegistry::TIER2_NAMES
    assert_nil Mutineer::CLI.tier2_hint(all)
  end

  # --- #11 auto-pairing (driven through bin/mutineer) ----------------------

  # Copy the conventional autopair fixture tree (lib/ + test/) into a temp dir.
  def with_autopair_project
    Dir.mktmpdir("mutineer-autopair") do |proj|
      FileUtils.cp_r(File.join(FIXTURES, "autopair", "."), proj)
      yield proj
    end
  end

  # R1/R2/R7: a directory source expands and each file is paired to its test by
  # convention; the combined JSON carries a per_source entry per source.
  def test_directory_autopair_produces_per_source
    with_autopair_project do |proj|
      out, _, status = mutineer("run", "lib", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus
      doc = JSON.parse(out)
      assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"]
      per = doc["per_source"].sort_by { |h| h["file"] }
      assert_equal ["lib/calc.rb", "lib/greeter.rb"], per.map { |h| h["file"] }
      assert_equal 100.0, per.find { |h| h["file"] == "lib/greeter.rb" }["score"]
      assert_operator per.find { |h| h["file"] == "lib/calc.rb" }["score"], :<, 100.0
    end
  end

  # #104: `./lib/calc.rb`, its absolute path and `lib/calc.rb` pair with the
  # same test, and given together they run the source once.
  def test_equivalent_source_spellings_autopair_once
    with_autopair_project do |proj|
      out, err, status = mutineer("run", "./lib/calc.rb", File.join(proj, "lib/calc.rb"), "lib/calc.rb",
                                  "--format", "json", chdir: proj)
      refute_includes err, "no test found"
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal ["lib/calc.rb"], doc["per_source"].map { |h| h["file"] }

      single, = mutineer("run", "lib/calc.rb", "--format", "json", chdir: proj)
      assert_equal JSON.parse(single)["summary"]["total"], doc["summary"]["total"]

      explicit, err, status = mutineer("run", "./lib/calc.rb", "--test", "./test/calc_test.rb",
                                       "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal JSON.parse(single)["summary"], JSON.parse(explicit)["summary"]
    end
  end

  def test_autopair_records_unpaired_sources
    Dir.mktmpdir do |proj|
      FileUtils.mkdir_p(File.join(proj, "app/foo"))
      FileUtils.mkdir_p(File.join(proj, "test/foo"))
      File.write(File.join(proj, "app/foo/bar.rb"), "class Bar; def n(a); a + 1; end; end\n")
      File.write(File.join(proj, "test/foo/bar_test.rb"), "class BarTest; end\n")
      File.write(File.join(proj, "app/foo/lone.rb"), "class Lone; def n(a); a + 1; end; end\n")
      cfg = Mutineer::Config.new(sources: ["app/foo/bar.rb", "app/foo/lone.rb"], project_root: proj)
      _out, err = capture_io { Mutineer::CLI.autopair!(cfg) }
      assert_equal ["app/foo/bar.rb"], cfg.sources
      assert_equal ["app/foo/lone.rb"], cfg.unpaired_sources
      assert_includes err, "app/foo/lone.rb"
    end
  end

  def test_autopair_with_explicit_test_records_no_unpaired_source
    Dir.mktmpdir do |proj|
      FileUtils.mkdir_p(File.join(proj, "app/foo"))
      File.write(File.join(proj, "app/foo/lone.rb"), "class Lone; def n(a); a + 1; end; end\n")
      cfg = Mutineer::Config.new(sources: ["app/foo/lone.rb"], tests: ["test/foo/bar_test.rb"], project_root: proj)
      Mutineer::CLI.autopair!(cfg)
      assert_equal [], cfg.unpaired_sources
      assert_equal ["app/foo/lone.rb"], cfg.sources
    end
  end

  def test_unpaired_sources_are_counted_on_every_backend
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      File.write(File.join(proj, "lib/blank.rb"), "class Blank; end\n")
      [[], ["--test-command", "true %{files}"]].each do |backend|
        out, err, status = mutineer("run", "lib", "--format", "json", *backend, chdir: proj)
        assert_equal 0, status.exitstatus, err
        doc = JSON.parse(out)
        assert_equal 2, doc["summary"]["unpaired_sources"]
        assert_equal 1, doc["summary"]["unpaired_mutants"]
        assert_equal [
          { "file" => "lib/blank.rb", "mutants" => 0 },
          { "file" => "lib/orphan.rb", "mutants" => 1 }
        ], doc["unpaired_sources"]
        assert_equal 2, doc["summary"]["total"]
        assert_equal ["lib/calc.rb", "lib/greeter.rb"], doc["per_source"].map { |row| row["file"] }.sort
        assert_includes err, "lib/orphan.rb"
        assert_includes err, "lib/blank.rb"
      end
    end
  end

  def test_explicit_test_leaves_no_unpaired_source
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      out, err, status = mutineer("run", "lib", "--test", "test/calc_test.rb", "--format", "json",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal 0, doc["summary"]["unpaired_sources"]
      assert_equal 0, doc["summary"]["unpaired_mutants"]
      assert_equal [], doc["unpaired_sources"]
      assert_includes doc["per_source"].map { |row| row["file"] }, "lib/orphan.rb"
    end
  end

  def test_unpaired_count_failure_does_not_fail_the_run
    with_autopair_project do |proj|
      Dir.mkdir(File.join(proj, "lib/odd.rb"))
      out, err, status = mutineer("run", "lib", "--format", "json", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      row = doc["unpaired_sources"].find { |item| item["file"] == "lib/odd.rb" }
      assert_nil row["mutants"]
      assert_includes err, "lib/odd.rb"
      assert_includes err, "could not count the mutants"
      assert_includes err, "no test found by convention for lib/odd.rb"
    end
  end

  def test_empty_run_names_unpaired_mutants
    Dir.mktmpdir do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib"))
      FileUtils.mkdir_p(File.join(proj, "test"))
      File.write(File.join(proj, "lib/plain.rb"), "class Plain; def n(a); a + 1; end; end\n")
      File.write(File.join(proj, "test/plain_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/plain"
        class PlainTest < Minitest::Test
          def test_n
            assert_equal 2, Plain.new.n(1)
          end
        end
      RUBY
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a, b, c); [a > 1, b < 2, c == 3]; end; end\n")
      _out, err, status = mutineer("run", "lib", "--operators", "comparison", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "no mutant ran. 3 mutants are in sources with no paired test"
      refute_includes err, "no mutants were generated"
      refute_includes err, "were not run"

      _out, err, status = mutineer("run", "lib", "--operators", "comparison", "--allow-empty", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "no mutant ran. 3 mutants are in sources with no paired test"
    end
  end

  def test_empty_run_with_failed_unpaired_count_does_not_say_no_mutants
    _out, err = capture_io do
      Mutineer::CLI.warn_empty_run(Mutineer::Config.new, {}, { "lib/odd.rb" => nil })
    end
    assert_includes err,
                    "no mutant ran. 1 source has no paired test; the mutant count is unavailable for 1 of them"
    refute_includes err, "no mutants were generated"
  end

  # A zero count next to a failed count still names every unpaired source.
  def test_empty_run_names_all_unpaired_sources_when_one_count_failed
    _out, err = capture_io do
      Mutineer::CLI.warn_empty_run(Mutineer::Config.new, {}, { "lib/a.rb" => 0, "lib/b.rb" => nil })
    end
    assert_includes err,
                    "no mutant ran. 2 sources have no paired test; the mutant count is unavailable for 1 of them"
    refute_includes err, "no mutants were generated"
  end

  def test_since_run_counts_unpaired_mutants_on_changed_lines
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      [%w[init -q], %w[config user.email t@t], %w[config user.name t],
       %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 2; end; end\n")
      out, err, status = mutineer("run", "lib", "--since", "HEAD", "--format", "json",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 3, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal 1, doc["summary"]["unpaired_mutants"]
      assert_equal [{ "file" => "lib/orphan.rb", "mutants" => 1 }], doc["unpaired_sources"]

      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      greeter = File.join(proj, "lib/greeter.rb")
      File.write(greeter, File.read(greeter).sub("def double(n)", "def double(n) # touched"))
      out, err, status = mutineer("run", "lib", "--since", "HEAD", "--format", "json",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal 0, doc["summary"]["unpaired_mutants"]
      assert_equal [{ "file" => "lib/orphan.rb", "mutants" => 0 }], doc["unpaired_sources"]
    end
  end

  def test_dry_run_counts_unpaired_mutants
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      File.write(File.join(proj, "lib/blank.rb"), "class Blank; end\n")
      out, err, status = mutineer("run", "lib", "--dry-run", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "lib/orphan.rb"
      assert_includes out, "1 unpaired (2 sources have no paired test; a run without --test skips them)"
    end
  end

  def test_dry_run_unpaired_count_matches_the_run
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib/orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      File.write(File.join(proj, "lib/blank.rb"), "class Blank; end\n")
      dry, err, status = mutineer("run", "lib", "--dry-run", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      out, err, status = mutineer("run", "lib", "--format", "json", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      listed = dry[/(\d+) unpaired \(2 sources have no paired test/]
      assert_equal JSON.parse(out)["summary"]["unpaired_mutants"], listed.to_i
    end
  end

  def test_dry_run_with_explicit_test_reports_zero_unpaired
    with_autopair_project do |proj|
      out, err, status = mutineer("run", "lib", "--test", "test/calc_test.rb", "--dry-run",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "; 0 unpaired"
    end
  end

  # R3: a source with no inferred test warns on stderr and is skipped; the run
  # continues on the rest (not exit 2).
  def test_orphan_source_warns_and_is_skipped
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib", "orphan.rb"), "class Orphan; def z(a); a + 1; end; end\n")
      out, err, status = mutineer("run", "lib", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_includes err, "[mutineer] no test found by convention for lib/orphan.rb; skipping"
      files = JSON.parse(out)["per_source"].map { |h| h["file"] }
      refute_includes files, "lib/orphan.rb"
    end
  end

  # Copy the concern fixture. Its test lives at the namespace path.
  def with_concern_namespace_project
    Dir.mktmpdir("mutineer-concern") do |proj|
      FileUtils.cp_r(File.join(FIXTURES, "concern_namespace", "."), proj)
      yield proj
    end
  end

  # A concern with only a namespace test is scored. The run does not skip it.
  def test_concern_pairs_with_its_namespace_test_and_is_scored
    with_concern_namespace_project do |proj|
      out, err, status = mutineer("run", "app/models/concerns/storage/totaled.rb",
                                  "--matrix", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "no test found by convention"
      doc = JSON.parse(out)
      assert_equal ["app/models/concerns/storage/totaled.rb"], doc["per_source"].map { |h| h["file"] }
      assert_equal 1, doc.dig("summary", "total")
      assert_equal 1, doc.dig("summary", "killed")
      assert_equal 100.0, doc.dig("summary", "score")
      assert_equal [{ "file" => "test/models/storage/totaled_test.rb",
                      "name" => "TotaledTest#test_total",
                      "id" => "TotaledTest#test_total",
                      "kills" => 1 }], doc.dig("matrix", "tests")
      row = doc.dig("matrix", "mutants").find { |item| item["status"] == "killed" }
      assert_equal [0], row["killed_by"]
    end
  end

  # A namespace split file is the suite when the concerns path has no test.
  # The named test in that file kills the mutant.
  def test_concern_pairs_with_its_namespace_split_and_is_scored
    Dir.mktmpdir("mutineer-concern-split") do |proj|
      source = "app/models/concerns/storage/totaled.rb"
      test_rel = "test/models/storage/totaled_bytes_test.rb"
      [source, test_rel].each do |rel|
        path = File.join(proj, rel)
        FileUtils.mkdir_p(File.dirname(path))
      end
      File.write(File.join(proj, source), <<~RUBY)
        module Storage
          module Totaled
            def total(used, reserved)
              used + reserved
            end
          end
        end
      RUBY
      File.write(File.join(proj, test_rel), <<~RUBY)
        require "minitest/autorun"
        require_relative "../../../app/models/concerns/storage/totaled"
        class TotaledBytesTest < Minitest::Test
          include Storage::Totaled
          def test_bytes
            assert_equal 5, total(2, 3)
          end
        end
      RUBY
      out, err, status = mutineer("run", source, "--matrix", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "no test found by convention"
      doc = JSON.parse(out)
      assert_equal [source], doc["per_source"].map { |h| h["file"] }
      assert_equal 1, doc.dig("summary", "total")
      assert_equal 1, doc.dig("summary", "killed")
      assert_equal [{ "file" => test_rel,
                      "name" => "TotaledBytesTest#test_bytes",
                      "id" => "TotaledBytesTest#test_bytes",
                      "kills" => 1 }], doc.dig("matrix", "tests")
      row = doc.dig("matrix", "mutants").find { |item| item["status"] == "killed" }
      assert_equal [0], row["killed_by"]
    end
  end

  # R3: when EVERY source lacks a test, it's a usage error (exit 2), not a crash.
  def test_all_sources_unpaired_exits_two
    Dir.mktmpdir("mutineer-notests") do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib"))
      File.write(File.join(proj, "lib", "a.rb"), "class A; def z(a); a + 1; end; end\n")
      _, err, status = mutineer("run", "lib", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "no test files found by convention"
    end
  end

  # #87: bar_*_test.rb is the suite when bar_test.rb does not exist. The source
  # must run, not be skipped as if it had no tests.
  def test_split_test_files_are_paired_and_run
    Dir.mktmpdir("mutineer-split") do |proj|
      FileUtils.mkdir_p(File.join(proj, "app/foo"))
      FileUtils.mkdir_p(File.join(proj, "test/foo"))
      File.write(File.join(proj, "app/foo/bar.rb"), "class Bar\n  def n(a)\n    a + 1\n  end\nend\n")
      File.write(File.join(proj, "test/foo/bar_upsert_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../../app/foo/bar"
        class BarUpsertTest < Minitest::Test
          def test_n
            assert_equal 2, Bar.new.n(1)
          end
        end
      RUBY
      out, err, status = mutineer("run", "app/foo/bar.rb", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "no test found by convention"
      doc = JSON.parse(out)
      assert_equal ["app/foo/bar.rb"], doc["per_source"].map { |h| h["file"] }
      assert_operator doc["summary"]["killed"], :>, 0
    end
  end

  def test_autopair_keeps_every_split_file
    Dir.mktmpdir("mutineer-split-list") do |proj|
      FileUtils.mkdir_p(File.join(proj, "app/foo"))
      FileUtils.mkdir_p(File.join(proj, "test/foo"))
      File.write(File.join(proj, "app/foo/bar.rb"), "class Bar; def n(a); a + 1; end; end\n")
      %w[bar_guards_test.rb bar_upsert_test.rb].each do |name|
        File.write(File.join(proj, "test/foo", name), "# #{name}\n")
      end
      config = config_resolved_by_cli(proj, "run", "app/foo/bar.rb")
      Mutineer::CLI.autopair!(config)
      assert_equal ["app/foo/bar.rb"], config.sources
      assert_equal ["test/foo/bar_guards_test.rb", "test/foo/bar_upsert_test.rb"], config.tests
    end
  end

  # #380: the temp fixture drops test/models so a later file there cannot change these lists.
  def with_test_expand_project
    with_autopair_project do |proj|
      FileUtils.rm_rf(File.join(proj, "test", "models"))
      yield proj
    end
  end

  def test_a_test_directory_expands_and_matches_the_file_list
    with_test_expand_project do |proj|
      config = config_resolved_by_cli(proj, "run", "lib", "--test", "test")
      assert_equal ["test/calc_test.rb", "test/greeter_test.rb"], config.tests

      listed, = mutineer("run", "lib", "--test", "test/calc_test.rb", "--test", "test/greeter_test.rb",
                         "--format", "json", chdir: proj)
      out, err, status = mutineer("run", "lib", "--test", "test", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] --test test: 2 test files"
      assert_equal JSON.parse(listed)["summary"], JSON.parse(out)["summary"]
      assert_equal JSON.parse(listed)["per_source"], JSON.parse(out)["per_source"]
    end
  end

  def test_a_quoted_test_glob_selects_the_same_files
    with_test_expand_project do |proj|
      config = config_resolved_by_cli(proj, "run", "lib/calc.rb", "--test", "test/*_test.rb")
      assert_equal ["test/calc_test.rb", "test/greeter_test.rb"], config.tests
    end
  end

  # --- #644: a source can be a quoted glob --------------------------------

  def with_pattern_project
    with_calc_gem("lib", "test/calc_test.rb") do |proj|
      FileUtils.mkdir_p([File.join(proj, "lib/deep/er"), File.join(proj, "bin")])
      File.write(File.join(proj, "lib/deep/er/more.rb"), "class More\n  def sub(a, b) = a - b\nend\n")
      File.write(File.join(proj, "bin/tool"), "#!/bin/sh\n")
      yield proj
    end
  end

  def test_a_quoted_source_glob_selects_files_at_every_depth
    with_pattern_project do |proj|
      out, err, status = mutineer("run", "lib/**/*.rb", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "lib/calc.rb"
      assert_includes out, "lib/deep/er/more.rb"
      assert_includes err.lines, "[mutineer] source pattern lib/**/*.rb: 2 .rb files\n"

      _out, err, status = mutineer("run", "lib/*.rb", "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err.lines, "[mutineer] source pattern lib/*.rb: 1 .rb file\n"
    end
  end

  def test_a_source_glob_with_no_rb_file_exits_2
    with_pattern_project do |proj|
      root = File.realpath(proj)
      no_match = lambda do |pattern|
        "mutineer: source pattern #{pattern} matched no .rb files. A relative pattern is read from #{root}: " \
          "check it, or pass the files or the directory\n"
      end
      [["nope/*.rb"], ["lib/calc.rb", "nope/*.rb"], ["bin/*", "--dry-run"],
       ["lib/calc.rb", "nope/*.rb", "app/**/*.rb", "--dry-run"]].each do |args|
        out, err, status = mutineer("run", *args, chdir: root)
        assert_equal 2, status.exitstatus, err
        assert_empty out
        patterns = args.grep(/\*/)
        assert_equal patterns.map(&no_match), err.lines.grep(/source pattern/), args.inspect
      end

      absolute = File.join(root, "nope/*.rb")
      _out, err, status = mutineer("run", absolute, chdir: root)
      assert_equal 2, status.exitstatus, err
      assert_includes err.lines, "mutineer: source pattern #{absolute} matched no .rb files. " \
                                 "Check it, or pass the files or the directory\n"

      _out, err, status = mutineer("run", "lib/nope.rb", "--dry-run", chdir: root)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "no such file: lib/nope.rb"
    end
  end

  def test_migrate_reads_a_source_glob
    with_pattern_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "operators: [arithmetic]\n")
      _out, err, status = mutineer("migrate", "--dry-run", "lib/**/*.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] source pattern lib/**/*.rb: 2 .rb files"
      _out, err, status = mutineer("migrate", "--dry-run", "lib/calc.rb", "nope/*.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "source pattern nope/*.rb matched no .rb files"
    end
  end

  def test_a_source_glob_leaves_out_the_test_list
    with_calc_gem("lib", "lib/calc_test.rb") do |proj|
      files, err = json_sources("run", "lib/**/*.rb", "--test", "lib/calc_test.rb", chdir: proj)
      assert_equal ["lib/calc.rb"], files
      assert_includes err, "source pattern lib/**/*.rb: 2 .rb files"
      assert_includes err, "[mutineer] folder sources: left out 1 file, such as lib/calc_test.rb"

      _out, err, status = mutineer("run", "lib/*.rb", "--test", "lib/calc_test.rb",
                                   "--test-command", "ruby -Ilib %{files}", chdir: proj)
      assert_includes err, "[mutineer] folder sources: left out 1 file, such as lib/calc_test.rb"
      assert_equal 0, status.exitstatus, err

      _out, err, status = mutineer("run", "lib/*[t].rb", "--test", "lib/calc_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_operator err.index("[mutineer] folder sources: left out 1 file"), :<, err.index("run requires at least one source file"), err
    end
    with_pattern_project do |proj|
      _out, err, status = mutineer("run", "test/**/*_test.rb", "--test", "test", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "source pattern test/**/*_test.rb names test files, not sources"
      assert_includes err, "--test 'test/**/*_test.rb'"
      refute_includes err, "Quote the glob"
    end
  end

  def test_a_typed_file_wins_over_the_same_file_from_a_directory
    with_test_expand_project do |proj|
      config = config_resolved_by_cli(proj, "run", "lib", "--test", "./test/calc_test.rb", "--test", "test")
      assert_equal ["./test/calc_test.rb", "test/greeter_test.rb"], config.tests

      _, err, status = mutineer("run", "--dry-run", "lib", "--test", "./test/calc_test.rb", "--test", "test",
                                chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.lines.grep(/\[mutineer\] --test /).size
      assert_includes err, "[mutineer] --test test: 2 test files"
      refute_includes err, "--test ./test/calc_test.rb:"
    end
  end

  def test_a_spec_directory_selects_specs_and_detects_rspec
    with_test_expand_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "spec", "nested"))
      File.write(File.join(proj, "spec", "calc_spec.rb"), <<~RUBY)
        require_relative "../lib/calc"

        RSpec.describe Calc do
          it "adds" do
            expect(Calc.new.add(2, 3)).to eq(5)
          end
        end
      RUBY
      File.write(File.join(proj, "spec", "nested", "greeter_spec.rb"), <<~RUBY)
        RSpec.describe "greeter" do
          it "passes" do
            expect(true).to eq(true)
          end
        end
      RUBY
      File.write(File.join(proj, "spec", "spec_helper.rb"), "# helper\n")

      config = config_resolved_by_cli(proj, "run", "lib/calc.rb", "--test", "spec")
      assert_equal ["spec/calc_spec.rb", "spec/nested/greeter_spec.rb"], config.tests
      assert_equal "rspec", config.framework

      kept = config_resolved_by_cli(proj, "run", "lib/calc.rb", "--framework", "minitest", "--test", "spec")
      assert_equal "minitest", kept.framework

      out, err, status = mutineer("run", "lib/calc.rb", "--test", "spec", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, JSON.parse(out)["summary"]["killed"]
    end
  end

  def test_a_blank_or_empty_test_value_exits_two
    with_test_expand_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "empty"))
      ["", "nowhere/*_test.rb", "empty"].each do |value|
        out, err, status = mutineer("run", "lib/calc.rb", "--test", value, "--format", "json", chdir: proj)
        assert_equal 2, status.exitstatus, err
        assert_empty out
        dry_out, dry_err, dry = mutineer("run", "--dry-run", "lib/calc.rb", "--test", value, chdir: proj)
        assert_equal 2, dry.exitstatus, dry_err
        assert_empty dry_out
      end

      _, blank_err, = mutineer("run", "lib/calc.rb", "--test", "", chdir: proj)
      assert_includes blank_err, 'mutineer: --test must name a file, a directory or a glob, not blank (got: "")'
      _, glob_err, = mutineer("run", "lib/calc.rb", "--test", "nowhere/*_test.rb", chdir: proj)
      assert_includes glob_err, "mutineer: --test nowhere/*_test.rb matched no test files"
      refute_includes glob_err, "A directory gives"
      _, dir_err, = mutineer("run", "lib/calc.rb", "--test", "empty", chdir: proj)
      assert_includes dir_err, "mutineer: --test empty matched no test files"
      assert_includes dir_err, "A directory gives the files under it named *_test.rb, *_spec.rb or test_*.rb."
    end
  end

  def test_a_missing_test_file_still_says_no_such_file
    with_test_expand_project do |proj|
      _, err, status = mutineer("run", "lib/calc.rb", "--test", "test/nope_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "no such file: test/nope_test.rb"
    end
  end

  def test_dry_run_of_a_test_directory_prints_the_count
    with_test_expand_project do |proj|
      _, err, status = mutineer("run", "--dry-run", "lib", "--test", "test", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] --test test: 2 test files"
    end
  end

  def test_one_test_file_uses_the_singular_count
    with_test_expand_project do |proj|
      FileUtils.rm(File.join(proj, "test", "greeter_test.rb"))
      _, err, status = mutineer("run", "--dry-run", "lib/calc.rb", "--test", "test", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] --test test: 1 test file"
    end
  end

  def test_test_command_keeps_a_directory_and_expands_a_glob
    with_test_expand_project do |proj|
      log = File.join(proj, "args.txt")
      File.write(File.join(proj, "record.rb"), "File.open(#{log.dump}, 'a') { |f| f.puts ARGV }\n")
      command = "#{RbConfig.ruby} record.rb %{files}"

      _, err, status = mutineer("run", "lib/calc.rb", "--test", "test", "--test-command", command, chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_match(/\[mutineer\] --test /, err)
      # The runner passes an absolute path. It does not expand the directory.
      recorded = File.read(log).lines.map { |line| File.realpath(line.strip) }.uniq
      assert_equal [File.realpath(File.join(proj, "test"))], recorded

      File.write(log, "")
      _, glob_err, glob_status = mutineer("run", "lib/calc.rb", "--test", "test/*_test.rb",
                                          "--test-command", command, chdir: proj)
      assert_equal 0, glob_status.exitstatus, glob_err
      assert_includes glob_err, "[mutineer] --test test/*_test.rb: 2 test files"
      files = ["test/calc_test.rb", "test/greeter_test.rb"].map { |path| File.realpath(File.join(proj, path)) }
      assert_equal files, File.read(log).lines.map { |line| File.realpath(line.strip) }.uniq.sort
    end
  end

  # AE11 (#406, #648): the Action passes `test/*` to the CLI in 2.0. The CLI's
  # glob keeps files only, so it selects 1 file where the 1.x bash expansion
  # (`test/a test/top_test.rb`) selected 3. The stderr count shows each number.
  def test_a_test_glob_that_matches_a_directory_keeps_files_only
    Dir.mktmpdir("mutineer-glob-dir") do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib"))
      FileUtils.mkdir_p(File.join(proj, "test", "a", "b"))
      File.write(File.join(proj, "lib", "calc.rb"), "class Calc\n  def one = 1\nend\n")
      %w[test/top_test.rb test/a/one_test.rb test/a/b/two_test.rb].each do |path|
        File.write(File.join(proj, path), "require \"minitest/autorun\"\n")
      end

      _, glob_err, glob_status = mutineer("run", "--dry-run", "lib/calc.rb", "--test", "test/*", chdir: proj)
      assert_equal 0, glob_status.exitstatus, glob_err
      assert_includes glob_err, "[mutineer] --test test/*: 1 test file\n"
      assert_includes glob_err, "[mutineer] warning: --test test/* also matches directories, " \
                                "and a glob keeps files only, so tests inside them do not run: test/a."
      _, deep_err, deep_status = mutineer("run", "--dry-run", "lib/calc.rb", "--test", "test/**/*_test.rb", chdir: proj)
      assert_equal 0, deep_status.exitstatus, deep_err
      assert_includes deep_err, "[mutineer] --test test/**/*_test.rb: 3 test files\n"
      refute_includes deep_err, "also matches directories"
      _, all_err, all_status = mutineer("run", "--dry-run", "lib/calc.rb", "--test", "test/**/*", chdir: proj)
      assert_equal 0, all_status.exitstatus, all_err
      assert_includes all_err, "[mutineer] --test test/**/*: 3 test files\n"
      refute_includes all_err, "also matches directories"

      _, dir_err, dir_status = mutineer("run", "--dry-run", "lib/calc.rb", "--test", "test/a",
                                        "--test", "test/top_test.rb", chdir: proj)
      assert_equal 0, dir_status.exitstatus, dir_err
      assert_includes dir_err, "[mutineer] --test test/a: 2 test files"
    end
  end

  # A bad --test-command is reported before an unmatched --test glob.
  def test_test_command_error_comes_before_a_test_glob_error
    with_test_expand_project do |proj|
      _, err, status = mutineer("run", "lib/calc.rb", "--test", "nowhere/*_test.rb",
                                "--test-command", "rake test", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "must contain %{files}"
      refute_includes err, "matched no test files"
    end
  end

  # With --test-command, an empty directory stays one path. The run does not exit 2.
  def test_test_command_keeps_an_empty_directory
    with_test_expand_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "empty"))
      _, err, status = mutineer("run", "--dry-run", "lib/calc.rb", "--test", "empty",
                                "--test-command", "true %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "matched no test files"
    end
  end

  def test_help_names_a_test_directory
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    assert_includes out, "--test PATH"
    assert_includes out, "directory"
  end

  # R5: an explicit --test disables inference entirely — only the named source runs.
  def test_explicit_test_overrides_autopairing
    with_autopair_project do |proj|
      out, err, status = mutineer("run", "lib/calc.rb", "--test", "test/calc_test.rb",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus
      refute_includes err, "no test found by convention"
      files = JSON.parse(out)["per_source"].map { |h| h["file"] }
      assert_equal ["lib/calc.rb"], files
    end
  end

  # --- #382 tests: map in .mutineer.yml --------------------------------------

  CONCERNS_TO_CONTROLLER_TESTS = <<~YAML
    tests:
      - sources: "app/controllers/concerns/**/*.rb"
        tests: "test/controllers/**/*_test.rb"
  YAML

  # Copy the test_map fixture and write `.mutineer.yml` for one scenario.
  # Always write a file so walk-up discovery cannot pick a parent `.mutineer.yml`.
  def with_test_map_project(yaml = CONCERNS_TO_CONTROLLER_TESTS)
    Dir.mktmpdir("mutineer-test-map") do |proj|
      FileUtils.cp_r(File.join(FIXTURES, "test_map", "."), proj)
      File.write(File.join(proj, ".mutineer.yml"), yaml || "threshold: 0\n")
      yield proj
    end
  end

  # AE1 / R6, R7: an unpaired concern joins the run via the map; the matrix
  # names the controller test as its killer.
  def test_tests_map_brings_an_unpaired_source_into_the_run
    with_test_map_project do |proj|
      out, err, status = mutineer("run", "app/controllers", "--format", "json", "--matrix",
                                  chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      files = doc["per_source"].map { |h| h["file"] }
      assert_includes files, "app/controllers/concerns/board_scoped.rb"
      refute_includes err, "no test found by convention for app/controllers/concerns/board_scoped.rb"

      tests = doc.dig("matrix", "tests")
      killed = doc.dig("matrix", "mutants").select do |row|
        row["file"] == "app/controllers/concerns/board_scoped.rb" && row["status"] == "killed"
      end
      refute_empty killed, "expected killed mutants in board_scoped.rb"
      killer_files = killed.flat_map { |row| row["killed_by"] }.map { |i| tests[i]["file"] }.uniq
      assert_includes killer_files, "test/controllers/boards_controller_test.rb"
    end
  end

  # AE2 / R7, R11: a models-only run keeps only the paired model test.
  def test_tests_map_adds_nothing_when_no_mapped_source_runs
    with_test_map_project do |proj|
      config = config_resolved_by_cli(proj, "run", "app/models")
      Mutineer::CLI.autopair!(config)
      assert_equal ["test/models/board_test.rb"], config.tests
    end
  end

  # AE6 / R6, R10: paired test first, then mapped; no duplicate path.
  def test_tests_map_keeps_paired_tests_first
    with_test_map_project do |proj|
      config = config_resolved_by_cli(proj, "run",
                                     "app/controllers/concerns/authentication.rb")
      Mutineer::CLI.autopair!(config)
      assert_equal "test/controllers/concerns/authentication_test.rb", config.tests.first
      assert_equal config.tests, config.tests.uniq
      assert_operator config.tests.size, :>, 1
    end
  end

  # AE3 / R9: --test replaces the map; reports match a run with no map, plus
  # one "no effect" stderr line when the file holds entries.
  def test_explicit_test_replaces_the_tests_map
    with_test_map_project do |proj|
      out_map, err_map, status_map = mutineer(
        "run", "app", "--test", "test/models/board_test.rb", "--format", "json", chdir: proj
      )
      assert_equal 0, status_map.exitstatus, err_map
      assert_includes err_map, "[mutineer] tests in .mutineer.yml has no effect when --test is given"

      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      out_plain, err_plain, status_plain = mutineer(
        "run", "app", "--test", "test/models/board_test.rb", "--format", "json", chdir: proj
      )
      assert_equal 0, status_plain.exitstatus, err_plain
      refute_includes err_plain, "has no effect when --test is given"
      assert_equal without_wall_clock(out_plain), without_wall_clock(out_map)
    end
  end

  # AE4 / R5: an unmatched tests pattern exits 2 for run and dry-run; --test
  # skips the check (R9) and exits 0.
  def test_tests_map_pattern_without_a_match_exits_two
    yaml = <<~YAML
      tests:
        - sources: "app/controllers/concerns/**/*.rb"
          tests: "test/controlers/**/*_test.rb"
    YAML
    with_test_map_project(yaml) do |proj|
      _, err, status = mutineer("run", "app/controllers", "--format", "json", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "tests entry 1"
      assert_includes err, "tests"
      assert_includes err, "test/controlers/**/*_test.rb"

      _, dry_err, dry = mutineer("run", "--dry-run", "app/controllers", chdir: proj)
      assert_equal 2, dry.exitstatus
      assert_includes dry_err, "tests entry 1"

      out, err_ok, ok = mutineer("run", "app/models/board.rb",
                                 "--test", "test/models/board_test.rb",
                                 "--format", "json", chdir: proj)
      assert_equal 0, ok.exitstatus, err_ok
      assert_operator JSON.parse(out)["summary"]["killed"], :>, 0
    end
  end

  # AE5 / R2: a malformed tests: value is a usage error naming the file and entry.
  def test_malformed_tests_map_exits_two
    with_test_map_project("tests: [test/a_test.rb]\n") do |proj|
      _, err, status = mutineer("run", "app/models/board.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, ".mutineer.yml"
      assert_includes err, "entry 1"
      assert_includes err, "mapping with sources and tests"
    end
  end

  # R6: a source with neither paired nor mapped tests still gets today's skip.
  def test_source_without_paired_or_mapped_test_is_still_skipped
    with_test_map_project do |proj|
      File.write(File.join(proj, "app/models/orphan.rb"),
                 "class Orphan; def z(a); a + 1; end; end\n")
      out, err, status = mutineer("run", "app/models", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] no test found by convention for app/models/orphan.rb; skipping"
      refute_includes JSON.parse(out)["per_source"].map { |h| h["file"] }, "app/models/orphan.rb"
    end
  end

  # R12: dry-run checks the map but pairs nothing; mutant listing matches no map.
  def test_dry_run_lists_the_same_mutants_with_a_tests_map
    with_test_map_project do |proj|
      with_map, err_map, status_map = mutineer("run", "--dry-run", "app/models", chdir: proj)
      assert_equal 0, status_map.exitstatus, err_map

      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      without_map, err_plain, status_plain = mutineer("run", "--dry-run", "app/models",
                                                      chdir: proj)
      assert_equal 0, status_plain.exitstatus, err_plain
      assert_equal without_map, with_map
    end
  end

  # R12: --test-command reads the same run test list the map fills.
  # Load every %{files} path: plain `ruby a.rb b.rb` only runs `a.rb`.
  def test_tests_map_applies_under_test_command
    with_test_map_project do |proj|
      log = File.join(proj, "args.txt")
      wrapper = File.join(proj, "run_all.rb")
      File.write(wrapper, <<~RUBY)
        File.open(#{log.dump}, "a") { |f| ARGV.each { |path| f.puts path } }
        ARGV.each { |path| load path }
      RUBY
      command = "#{RbConfig.ruby} #{wrapper} %{files}"
      out, err, status = mutineer(
        "run", "app/controllers/concerns/board_scoped.rb",
        "--test-command", command, "--format", "json", chdir: proj
      )
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal ["app/controllers/concerns/board_scoped.rb"],
                   doc["per_source"].map { |h| h["file"] }
      assert_operator doc["summary"]["killed"], :>, 0
      recorded = File.read(log).lines.map { |line| File.realpath(line.strip) }.uniq.sort
      expected = [
        "test/controllers/boards_controller_test.rb",
        "test/controllers/concerns/authentication_test.rb"
      ].map { |path| File.realpath(File.join(proj, path)) }
      assert_equal expected, recorded
    end
  end

  # --- a typed flag beats the config file, whatever the file holds (#103) ---

  # Runs Mutineer::CLI.start in-process inside `proj` and returns the Config it
  # would have run, without running it.
  def config_resolved_by_cli(proj, *argv)
    captured = nil
    cli = Mutineer::CLI.singleton_class
    original = Mutineer::CLI.method(:run)
    cli.send(:define_method, :run) { |config| captured = config }
    begin
      Dir.chdir(proj) { Mutineer::CLI.start(argv) }
    ensure
      cli.send(:define_method, :run, original)
    end
    captured
  end

  def test_typed_rails_beats_config_file_rails_false
    Dir.mktmpdir("mutineer-proj") do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "rails: false\n")
      src = File.join(FIXTURES, "boot", "widget.rb")
      # rails on means boot mode, whose own check fires; rails off would instead
      # report that no test was found by convention.
      _, err, status = mutineer("run", src, "--rails", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--boot/--rails requires at least one --test file"
    end
  end

  def test_typed_verbose_and_debug_beat_config_file_verbose_false
    Dir.mktmpdir("mutineer-proj") do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "verbose: false\n")
      %w[--verbose --debug].each do |flag|
        assert config_resolved_by_cli(proj, "run", "x.rb", flag).verbose, flag
      end
      refute config_resolved_by_cli(proj, "run", "x.rb").verbose
    end
  end

  def rspec_project
    with_autopair_project do |proj|
      File.write(File.join(proj, "test", "calc_test.rb"), <<~RUBY)
        require_relative "../lib/calc"

        RSpec.describe Calc do
          it "adds" do
            expect(Calc.new.add(2, 3)).to eq(5)
          end
        end
      RUBY
      yield proj
    end
  end

  # An RSpec file that autopair finds under test/calc_test.rb looks like minitest
  # by name. The file's framework: rspec must survive autopair's re-detection;
  # the minitest runner cannot even load this file.
  def test_config_file_framework_survives_autopair
    rspec_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "framework: rspec\n")
      config = config_resolved_by_cli(proj, "run", "lib/calc.rb")
      Mutineer::CLI.autopair!(config)
      assert_equal "rspec", config.framework
      assert_equal ["test/calc_test.rb"], config.tests

      out, err, status = mutineer("run", "lib/calc.rb", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      summary = JSON.parse(out)["summary"]
      assert_equal 1, summary["killed"], "the RSpec runner must have run the spec"
    end
  end

  def test_cli_framework_beats_config_file_framework
    rspec_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "framework: minitest\n")
      out, err, status = mutineer("run", "lib/calc.rb", "--framework", "rspec", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, JSON.parse(out)["summary"]["killed"]
    end
  end

  def test_framework_is_detected_from_names_when_nobody_wrote_one
    with_autopair_project do |proj|
      config = config_resolved_by_cli(proj, "run", "lib/calc.rb")
      Mutineer::CLI.autopair!(config)
      assert_equal "minitest", config.framework
      refute config.explicit?(:framework)
      FileUtils.mkdir_p(File.join(proj, "spec"))
      FileUtils.mv(File.join(proj, "test", "calc_test.rb"), File.join(proj, "spec", "calc_spec.rb"))
      config = config_resolved_by_cli(proj, "run", "lib/calc.rb")
      Mutineer::CLI.autopair!(config)
      assert_equal "rspec", config.framework
    end
  end

  # --- #13 baseline gating, end to end through bin/mutineer -----------------

  # A bad/missing baseline path is a usage error (exit 2), like every other path.
  def test_bad_baseline_path_exits_two
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--baseline", "/no/such.json")
    assert_equal 2, status.exitstatus
    assert_includes err, "mutineer:"
  end

  def test_dry_run_allows_output_same_file_as_baseline_without_writing_it
    with_project do |proj|
      baseline = File.join(proj, "base.json")
      before = JSON.generate("schema_version" => "1.8", "summary" => { "id_format" => Mutineer::MutantId::FORMAT }, "survivors" => [])
      File.write(baseline, before)
      File.write(File.join(proj, ".mutineer.yml"), "baseline: base.json\n")

      [[], ["--baseline", "base.json"]].each do |flags|
        out, err, status = mutineer("run", "calculator.rb", "--dry-run",
                                   "--output", "base.json", *flags, chdir: proj)
        assert_equal 0, status.exitstatus, err
        assert_includes out, "mutations (dry run, not executed)"
        assert_equal before, File.read(baseline)
      end
    end
  end

  # #362 writes --output on JSON dry runs, so the same-file guard must fire (#281).
  def test_json_dry_run_rejects_output_same_file_as_baseline
    with_project do |proj|
      baseline = File.join(proj, "base.json")
      before = JSON.generate("schema_version" => "1.8", "summary" => { "id_format" => Mutineer::MutantId::FORMAT }, "survivors" => [])
      File.write(baseline, before)
      File.symlink("base.json", File.join(proj, "link.json"))

      [[], ["--baseline", "base.json"]].each do |flags|
        File.write(File.join(proj, ".mutineer.yml"), "baseline: base.json\n") if flags.empty?
        File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n") unless flags.empty?

        %w[base.json link.json].each do |output|
          _, err, status = mutineer(
            "run", "calculator.rb", "--dry-run", "--format", "json",
            "--output", output, *flags, chdir: proj
          )
          assert_equal 2, status.exitstatus, "flags=#{flags.inspect} output=#{output}"
          assert_includes err, "are the same file"
          assert_equal before, File.read(baseline)
        end
      end
    end
  end

  # Non-JSON dry runs ignore --output; a missing parent must not exit 2 first.
  def test_human_dry_run_ignores_output_with_missing_parent
    with_project do |proj|
      out, err, status = mutineer(
        "run", "calculator.rb", "--dry-run",
        "--output", "missing-parent/dry.json", chdir: proj
      )
      assert_equal 0, status.exitstatus, err
      assert_includes out, "mutations (dry run, not executed)"
      assert_includes err, "has no effect with --dry-run"
      refute_path_exists File.join(proj, "missing-parent")
    end
  end

  # #281: --output naming the baseline file (directly or via a link) is a
  # usage error, so a failing run cannot replace its own baseline.
  def test_output_same_file_as_baseline_exits_two
    with_project do |proj|
      _, _, s1 = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                          "--format", "json", "--output", "base.json", chdir: proj)
      assert_equal 0, s1.exitstatus
      before = File.read(File.join(proj, "base.json"))
      marker = File.join(proj, "tests-loaded")
      File.open(File.join(proj, "calculator_weak_test.rb"), "a") do |file|
        file.puts "File.write(#{marker.dump}, 'loaded')"
      end
      File.symlink("base.json", File.join(proj, "link.json"))
      File.link(File.join(proj, "base.json"), File.join(proj, "hardlink.json"))
      %w[base.json ./base.json link.json hardlink.json nosuch/../base.json].each do |output|
        _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                  "--baseline", "base.json", "--output", output, chdir: proj)
        assert_equal 2, status.exitstatus, output
        assert_includes err, "--output and --baseline are the same file"
        refute_path_exists marker, "same-file rejection must happen before tests load (#{output})"
      end
      # A baseline from .mutineer.yml is named as such.
      File.write(File.join(proj, ".mutineer.yml"), "baseline: base.json\n")
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                "--output", "base.json", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--output and baseline in .mutineer.yml are the same file"
      refute_path_exists marker, "a configured baseline must be checked before tests load"
      # A separate report path runs the tests without replacing the baseline.
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                "--baseline", "base.json", "--format", "json", "--output", "pr.json", chdir: proj)
      assert_equal 1, status.exitstatus, err
      assert_path_exists marker, "the marker must detect a run that loads the tests"
      assert_equal before, File.read(File.join(proj, "base.json"))
    end
  end

  # NEW survivors vs a clean (100%) baseline regress -> exit 1, named on stdout.
  def test_baseline_new_survivors_exit_one
    with_project do |proj|
      _, _, s1 = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                          "--format", "json", "--output", "base.json", chdir: proj)
      assert_equal 0, s1.exitstatus
      out, _, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                "--baseline", "base.json", chdir: proj)
      assert_equal 1, status.exitstatus
      assert_includes out, "new survivors vs baseline"
      assert_includes out, "REGRESSION vs baseline"
    end
  end

  # Re-running the same (weak) run against its own baseline introduces nothing new
  # -> exit 0; ids are content-based so they match across runs.
  def test_baseline_no_regression_exits_zero
    with_project do |proj|
      _, _, s1 = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                          "--format", "json", "--output", "base.json", chdir: proj)
      assert_equal 0, s1.exitstatus
      out, _, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                "--baseline", "base.json", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_includes out, "0 new survivors vs baseline"
      assert_includes out, "OK: no regression vs baseline"
    end
  end

  def test_only_reports_the_killed_baseline_survivor_as_fixed
    with_project do |proj|
      _, err, first = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                               "--operators", "arithmetic", "--format", "json", "--output", "base.json", chdir: proj)
      assert_equal 0, first.exitstatus, err
      stored = JSON.parse(File.read(File.join(proj, "base.json")))["survivors"]
      assert_equal %w[Calculator#add Calculator#subtract], stored.map { |h| h["subject"] }.sort

      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--operators", "arithmetic", "--only", "Calculator#add",
                                  "--baseline", "base.json", "--format", "json", chdir: proj)

      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal 1, doc["summary"]["killed"]
      assert_equal [stored.find { |h| h["subject"] == "Calculator#add" }["id"]],
                   doc["baseline"]["fixed_survivors"].map { |h| h["id"] }
      assert_equal [[stored.find { |h| h["subject"] == "Calculator#subtract" }["id"], "not_run"]],
                   doc["baseline"]["unverified_survivors"].map { |h| [h["id"], h["status"]] }
      assert_equal false, doc["baseline"]["score_comparable"], "an --only run skips the score check (#570)"
    end
  end

  # #652: a report from a run that can leave out survivors is marked, and a
  # later run refuses it as a baseline before any mutant runs.
  def test_a_report_from_a_partial_run_is_refused_as_a_baseline
    with_project do |proj|
      run = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--operators", "arithmetic",
             "--format", "json"]
      { "only.json" => ["--only", "Calculator#add"], "fast.json" => ["--fail-fast"] }.each do |file, flags|
        _, err, status = mutineer(*run, *flags, "--output", file, chdir: proj)
        assert_equal 0, status.exitstatus, err
        assert_equal true, JSON.parse(File.read(File.join(proj, file)))["summary"]["partial"], file

        out, err, status = mutineer(*run, "--baseline", file, chdir: proj)
        assert_equal 2, status.exitstatus, err
        assert_includes err, "#{file} was written by a --fail-fast or --only run"
        assert_empty out, "no mutant ran"
      end
      _, err, status = mutineer(*run, "--output", "full.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal false, JSON.parse(File.read(File.join(proj, "full.json")))["summary"]["partial"]
    end
  end

  # The fixture of #570: the strong tests, with divide and modulo checked on
  # inputs that let their arithmetic mutants survive. The baseline has those
  # two survivors (score 66.7). With new_power: true the power test changes
  # too, so Calculator#power becomes a new survivor.
  def write_fail_fast_project(proj, new_power: false)
    tests = File.join(proj, "calculator_strong_test.rb")
    body = File.read(File.join(FIXTURES, "calculator_strong_test.rb")).sub("assert_equal 4, Calculator.new.divide(12, 3)", "assert_equal 1, Calculator.new.divide(1, 1)")
                           .sub("assert_equal 1, Calculator.new.modulo(7, 3)", "assert_equal 0, Calculator.new.modulo(0, 1)")
    body = body.sub("assert_equal 8, Calculator.new.power(2, 3)", "assert_equal 1, Calculator.new.power(1, 1)") if new_power
    File.write(tests, body)
  end

  # Writes base.json from the #570 fixture and then adds the new power survivor.
  def with_fail_fast_baseline
    with_project do |proj|
      write_fail_fast_project(proj)
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "arithmetic",
                                "--format", "json", "--output", "base.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      stored = JSON.parse(File.read(File.join(proj, "base.json")))
      assert_equal %w[Calculator#divide Calculator#modulo], stored["survivors"].map { |h| h["subject"] }.sort
      write_fail_fast_project(proj, new_power: true)
      yield proj
    end
  end

  # #570: before the fix, the --fail-fast run stopped at Calculator#divide (a
  # known survivor) after 4 mutants, scored 75.0 and exited 0, so it never
  # reached the new survivor Calculator#power.
  def test_baseline_with_fail_fast_exits_two_before_the_run
    with_fail_fast_baseline do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "arithmetic",
              "--baseline", "base.json", "--format", "json"]
      out, err, status = mutineer(*args, chdir: proj)
      assert_equal 1, status.exitstatus, err
      assert_equal ["Calculator#power"], JSON.parse(out)["baseline"]["new_survivors"].map { |h| h["subject"] }

      out, err, status = mutineer(*args, "--fail-fast", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "mutineer: --baseline cannot be combined with --fail-fast"
      assert_includes err, "can miss a new survivor"
      refute_includes err, "pass --no-fail-fast"
      refute_includes err, "remove baseline:"
      assert_empty out, "no mutant ran"
    end
  end

  def test_baseline_with_fail_fast_from_the_config_file_names_the_file_and_the_way_out
    with_fail_fast_baseline do |proj|
      write_fail_fast_project(proj) # the tests of the baseline run: no new survivor
      config = File.join(proj, ".mutineer.yml")
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "arithmetic"]
      File.write(config, "fail_fast: true\n")
      _, err, status = mutineer(*args, "--baseline", "base.json", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--baseline cannot be combined with fail_fast in .mutineer.yml"
      assert_includes err, "; pass --no-fail-fast to run without it)"

      _, err, status = mutineer(*args, "--baseline", "base.json", "--no-fail-fast", chdir: proj)
      refute_includes err, "cannot be combined"
      assert_equal 0, status.exitstatus, err

      File.write(config, "baseline: base.json\n")
      _, err, status = mutineer(*args, "--fail-fast", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "baseline in .mutineer.yml cannot be combined with --fail-fast"
      assert_includes err, "; run without --fail-fast, or remove baseline: from .mutineer.yml)"
    end
  end

  def test_baseline_with_fail_fast_exits_two_in_a_dry_run
    with_fail_fast_baseline do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--baseline", "base.json",
                                "--fail-fast", "--dry-run", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--baseline cannot be combined with --fail-fast"
    end
  end

  def test_matrix_conflict_is_reported_before_the_baseline_conflict
    with_fail_fast_baseline do |proj|
      _, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--matrix", "--fail-fast",
                                "--baseline", "base.json", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "--matrix cannot be combined with --fail-fast"
      refute_includes err, "--baseline cannot be combined"
    end
  end

  # #570: an --only run scores one method, so its score has another
  # denominator than the full baseline. Before the fix this run reported a
  # drop from 66.7 to 0.0 and exited 1.
  def test_only_with_a_baseline_skips_the_score_check
    with_fail_fast_baseline do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "arithmetic",
              "--only", "Calculator#divide", "--baseline", "base.json"]
      out, err, status = mutineer(*args, "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      baseline = JSON.parse(out)["baseline"]
      assert_equal false, baseline["score_comparable"]
      assert_equal false, baseline["score_dropped"]
      assert_empty baseline["new_survivors"]

      out, err, status = mutineer(*args, chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "score-drop check skipped (scores not comparable: a --since or --only run"
      assert_includes out, "OK: no regression vs baseline"
    end
  end

  def test_only_with_a_baseline_still_fails_on_a_new_survivor
    with_fail_fast_baseline do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "arithmetic",
                                  "--only", "Calculator#power", "--baseline", "base.json", "--format", "json", chdir: proj)
      assert_equal 1, status.exitstatus, err
      assert_equal ["Calculator#power"], JSON.parse(out)["baseline"]["new_survivors"].map { |h| h["subject"] }
    end
  end

  def test_narrower_sources_keep_existing_file_survivors_unverified_but_removed_files_fixed
    with_project do |proj|
      other = File.join(proj, "other.rb")
      File.write(other, "class OtherCalc\n  def add(a, b)\n    a + b\n  end\nend\n")
      File.write(File.join(proj, "other_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "other"
        class OtherCalcTest < Minitest::Test
          def test_add = assert_equal(5, OtherCalc.new.add(5, 0))
        end
      RUBY
      _, err, first = mutineer("run", "calculator.rb", "other.rb", "--test", "calculator_weak_test.rb",
                               "--test", "other_test.rb", "--operators", "arithmetic", "--format", "json",
                               "--output", "base.json", chdir: proj)
      assert_equal 0, first.exitstatus, err
      stored = JSON.parse(File.read(File.join(proj, "base.json")))["survivors"]
      assert_equal 3, stored.size
      calculator = stored.reject { |h| h["subject"] == "OtherCalc#add" }.map { |h| h["id"] }.sort
      other_id = stored.find { |h| h["subject"] == "OtherCalc#add" }.fetch("id")

      args = ["run", "calculator.rb", "--test", "calculator_strong_test.rb", "--operators", "arithmetic",
              "--baseline", "base.json", "--format", "json"]
      out, err, status = mutineer(*args, chdir: proj)
      assert_equal 0, status.exitstatus, err
      delta = JSON.parse(out).fetch("baseline")
      assert_equal calculator, delta["fixed_survivors"].map { |h| h["id"] }.sort
      assert_equal [[other_id, "not_run"]], delta["unverified_survivors"].map { |h| [h["id"], h["status"]] }

      File.delete(other)
      out, err, status = mutineer(*args, chdir: proj)
      assert_equal 0, status.exitstatus, err
      delta = JSON.parse(out).fetch("baseline")
      assert_equal stored.map { |h| h["id"] }.sort, delta["fixed_survivors"].map { |h| h["id"] }.sort
      assert_empty delta["unverified_survivors"], "the absent source was actually removed"
    end
  end

  # A source that pairing drops (no paired test, #381) is not run, so its stored
  # survivor is undecided: not_run, never fixed (#283). The user did select that
  # source, so the score check stays on (#651).
  def test_baseline_survivor_in_an_unpaired_source_is_not_run_not_fixed
    with_autopair_project do |proj|
      File.write(File.join(proj, "lib/other.rb"), <<~RUBY)
        class Other
          def add(a, b) = a + b
          def sub(a, b) = a - b
          def mul(a, b) = a * b
          def both(a, b) = a * b - a
        end
      RUBY
      File.write(File.join(proj, "test/other_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/other"
        class OtherTest < Minitest::Test
          def test_add = assert_equal(0, Other.new.add(0, 0))
          def test_sub = assert_equal(1, Other.new.sub(3, 2))
          def test_mul = assert_equal(6, Other.new.mul(3, 2))
          def test_both = assert_equal(3, Other.new.both(3, 2))
        end
      RUBY
      _, err, first = mutineer("run", "lib", "--operators", "arithmetic", "--format", "json",
                               "--output", "base.json", chdir: proj)
      assert_equal 0, first.exitstatus, err
      stored = JSON.parse(File.read(File.join(proj, "base.json")))["survivors"]
      assert_equal ["lib/calc.rb", "lib/other.rb"], stored.map { |h| h["file"] }.uniq.sort

      File.delete(File.join(proj, "test/other_test.rb"))
      out, err, status = mutineer("run", "lib", "--operators", "arithmetic", "--baseline", "base.json",
                                  "--format", "json", chdir: proj)
      assert_equal 1, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal 1, doc["summary"]["unpaired_sources"]
      delta = doc.fetch("baseline")
      assert_empty delta["new_survivors"]
      assert_equal [true, true, nil], delta.values_at("score_comparable", "score_dropped", "selection_gap"),
                   "a lost test file must not turn the score check off"
      assert_empty delta["fixed_survivors"]
      unverified = delta["unverified_survivors"]
      refute_empty unverified
      assert_equal [["lib/other.rb", "not_run"]], unverified.map { |h| [h["file"], h["status"]] }.uniq
    end
  end

  # #343: --format html exits 1 on a regression and the report says why.
  def test_html_report_shows_the_baseline_verdict
    with_project do |proj|
      common = ["calculator.rb", "--operators", "arithmetic"]
      _, err, first = mutineer("run", *common, "--test", "calculator_strong_test.rb", "--format", "json",
                               "--output", "base.json", chdir: proj)
      assert_equal 0, first.exitstatus, err
      _, err, status = mutineer("run", *common, "--test", "calculator_weak_test.rb", "--baseline", "base.json",
                                "--format", "html", "--output", "report.html", chdir: proj)
      assert_equal 1, status.exitstatus, err
      html = File.read(File.join(proj, "report.html"))
      assert_includes html, "<h2>Baseline comparison</h2>"
      assert_includes html, "REGRESSION vs baseline"
    end
  end

  # #651: the baseline ran two operators, or two source files. A run with less
  # has a lower score, and that is not a drop.
  def test_a_run_with_a_smaller_selection_skips_the_score_check
    Dir.mktmpdir("mutineer-selection") do |dir|
      File.write(File.join(dir, "a.rb"), "class A\n  def sum(x)\n    x + 1\n  end\n\n  def big(x)\n    x > 1\n  end\nend\n")
      File.write(File.join(dir, "b.rb"), "class B\n  def diff(x)\n    x - 1\n  end\nend\n")
      File.write(File.join(dir, "all_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "a"
        require_relative "b"

        class AllTest < Minitest::Test
          def test_sum = assert(A.new.sum(1))
          def test_big = assert_equal([false, false, true], [0, 1, 2].map { |x| A.new.big(x) })
          def test_diff = assert_equal(1, B.new.diff(2))
        end
      RUBY
      run = lambda do |sources, operators, *rest|
        mutineer("run", *sources, "--test", "all_test.rb", "--operators", operators, *rest, chdir: dir)
      end
      _, err, status = run.(%w[b.rb a.rb], "comparison,arithmetic", "--format", "json", "--output", "base.json")
      assert_equal 0, status.exitstatus, err
      summary = JSON.parse(File.read(File.join(dir, "base.json")))["summary"]
      assert_equal [%w[a.rb b.rb], %w[arithmetic comparison]], summary.values_at("sources", "operators")

      [[%w[a.rb b.rb], "arithmetic", "this run uses other operators than the baseline run " \
                                     "(baseline: arithmetic, comparison; this run: arithmetic)"],
       [%w[a.rb], "arithmetic,comparison", "this run does not mutate 1 source file(s) that the baseline run " \
                                           "mutated (first: b.rb)"]].each do |sources, operators, gap|
        out, err, status = run.(sources, operators, "--baseline", "base.json")
        assert_equal 0, status.exitstatus, out + err
        assert_includes out, "score-drop check skipped: #{gap}."

        out, err, status = run.(sources, operators, "--baseline", "base.json", "--format", "json")
        assert_equal 0, status.exitstatus, err
        delta = JSON.parse(out)["baseline"]
        assert_operator delta["score_after"], :<, delta["score_before"], "the premise: the score is lower"
        assert_equal [false, false, gap], delta.values_at("score_comparable", "score_dropped", "selection_gap")
      end
    end
  end

  def test_narrower_operators_keep_absent_baseline_survivors_unverified
    with_project do |proj|
      args = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--test-command", "true %{files}",
              "--format", "json"]
      _, err, first = mutineer(*args, "--operators", "arithmetic,return_nil", "--output", "base.json", chdir: proj)
      assert_equal 0, first.exitstatus, err
      stored = JSON.parse(File.read(File.join(proj, "base.json")))["survivors"]
      assert_equal %w[arithmetic return_nil], stored.map { |h| h["operator"] }.uniq.sort
      omitted = stored.select { |h| h["operator"] == "return_nil" }.map { |h| [h["id"], "not_run"] }.sort
      refute_empty omitted

      %i[flag file default].each do |mode|
        config = File.join(proj, ".mutineer.yml")
        File.delete(config) if File.exist?(config)
        File.write(config, "operators: [arithmetic]\n") if mode == :file
        extra = mode == :flag ? ["--operators", "arithmetic"] : []
        out, err, status = mutineer(*args, *extra, "--baseline", "base.json", chdir: proj)
        assert_equal 0, status.exitstatus, "#{mode}: #{err}"
        delta = JSON.parse(out).fetch("baseline")
        assert_empty delta["fixed_survivors"], mode.to_s
        assert_equal omitted, delta["unverified_survivors"].map { |h| [h["id"], h["status"]] }.sort, mode.to_s
      end
    end
  end

  # #283 AE1 end to end: a broken run errors every baseline survivor. Without
  # --threshold, --baseline still fails it (exit 3), and none reads as fixed.
  # The test command is shell only, so it does not depend on which Ruby the
  # external backend picks: it passes on the original file and exits 127
  # (scored error) on any mutant.
  def test_baseline_exits_three_when_every_baseline_survivor_errors
    with_project do |proj|
      _, err, s1 = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                            "--format", "json", "--output", "base.json", chdir: proj)
      assert_equal 0, s1.exitstatus, err
      stored = JSON.parse(File.read(File.join(proj, "base.json")))["survivors"].map { |h| h["id"] }.sort
      refute_empty stored

      FileUtils.cp(File.join(proj, "calculator.rb"), File.join(proj, "calculator.rb.orig"))
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                  "--test-command", "sh -c 'cmp -s calculator.rb calculator.rb.orig || exit 127' " \
                                                    "sh %{files}",
                                  "--jobs", "1", "--format", "json", "--baseline", "base.json", chdir: proj)
      assert_equal 3, status.exitstatus, err
      doc = JSON.parse(out)["baseline"]
      assert_equal true, doc["incomplete"]
      assert_equal false, doc["regressed"]
      assert_empty doc["fixed_survivors"]
      assert_equal stored, doc["unverified_survivors"].map { |h| h["id"] }.sort
      assert_equal ["error"], doc["unverified_survivors"].map { |h| h["status"] }.uniq
      assert_includes err, "so the --baseline gate fails"
    end
  end

  # 2.0: a run that is both incomplete and regressed exits 3. The highest
  # code wins: an untrustworthy run (3) beats weak tests (1).
  def test_incomplete_and_regressed_baseline_run_exits_three
    with_project do |proj|
      FileUtils.cp(File.join(proj, "calculator.rb"), File.join(proj, "calculator.rb.orig"))
      common = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--operators", "arithmetic",
                "--jobs", "1", "--format", "json"]
      # Every mutant killed: the baseline stores no survivor.
      _, err, s1 = mutineer(*common, "--output", "base.json",
                            "--test-command", "sh -c 'cmp -s calculator.rb calculator.rb.orig || exit 1' sh %{files}",
                            chdir: proj)
      assert_equal 0, s1.exitstatus, err
      # A mutant of the % line survives (new); every other mutant errors (exit 127).
      out, err, status = mutineer(*common, "--baseline", "base.json",
                                  "--test-command", "sh -c 'cmp -s calculator.rb calculator.rb.orig && exit 0; " \
                                                    "grep -q \"a % b\" calculator.rb || exit 0; exit 127' sh %{files}",
                                  chdir: proj)
      doc = JSON.parse(out)["baseline"]
      assert_equal true, doc["regressed"], err
      assert_equal true, doc["incomplete"], err
      assert_equal 3, status.exitstatus, err
      assert_includes err, "so the --baseline gate fails (exit 3)"
    end
  end

  # 2.0 --help names the exit codes of the gates and of migrate.
  def test_help_names_the_2_0_exit_codes
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    flat = out.gsub(/\s+/, " ")
    assert_includes flat, "--threshold FLOAT Fail (exit 1) when score < FLOAT (default: 0 = off); an incomplete run exits 3"
    assert_includes flat, "--baseline FILE Fail (exit 1) on NEW survivors or, without --since, a score " \
                          "drop vs a prior --format json run (CI delta gate); an incomplete run exits 3"
    assert_includes flat, "exits 1 for a miss, and 3 for a source it cannot read."
  end

  # 20-D2: --help states the 2.0 --rails default and its in-process cases.
  def test_help_names_the_rails_default
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    flat = out.gsub(/\s+/, " ")
    assert_includes flat, "--rails Boot config/environment. With Minitest tests: the daemon, reload, and one " \
                          "worker per processor. --no-daemon, RSpec tests, --matrix, --coverage-from and a written " \
                          "--strategy redefine (with no written daemon) stay in-process: redefine by default, one " \
                          "worker. A written --daemon runs Minitest and RSpec, and wins over redefine; --matrix with --daemon exits 2."
    assert_includes flat, "--test-command, --fail-fast, or an in-process --rails run forces 1"
    assert_includes flat, "Minitest --rails turns it on."
    assert_includes flat, "full_reload (an app on MRI Ruby 3.2 or later, with Rails, Minitest, " \
                          "and the daemon: reloads the app for each mutant)"
    assert_includes flat, "default: reload, except redefine on an in-process --rails run"
    refute_match(/2\.0 will/i, flat)
  end

  # The jobs warning of an in-process --rails run. Each run stops at the
  # boot-mode test check (exit 2), after the warning, so no app boots.
  def rails_jobs_warnings(*args, file: nil)
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), file) if file
      _, err, = mutineer("run", "calculator.rb", "--rails", *args, chdir: proj)
      err.lines.grep(/has no effect: this --rails run is in-process/)
    end
  end

  # R6: a written --jobs N above 1 that an in-process --rails run sets to 1
  # warns once, with the setting that keeps it in-process as the user wrote it.
  def test_a_written_jobs_value_on_an_in_process_rails_run_warns_one_time
    {
      %w[--no-daemon --jobs 4] => "--jobs has no effect: this --rails run is in-process (--no-daemon)",
      %w[--jobs 4 --framework rspec] => "(RSpec tests)",
      %w[--jobs 4 --matrix] => "(--matrix)",
      %w[--jobs 4 --coverage-from coverage.json] => "(--coverage-from)",
      %w[--jobs 4 --strategy redefine] => "(--strategy redefine)"
    }.each do |args, text|
      lines = rails_jobs_warnings(*args)
      assert_equal 1, lines.size, "#{args.inspect}: #{lines.inspect}"
      assert_includes lines.first, text, args.inspect
      assert_includes lines.first, "runs one worker", args.inspect
      hint = "Pass --daemon to run RSpec in parallel workers."
      args.include?("rspec") ? assert_includes(lines.first, hint) : refute_includes(lines.first, "--daemon to", args.inspect)
    end
    # Neither of these runs RSpec on parallel daemon workers, so no --daemon step.
    [%w[--matrix], %w[--coverage-from coverage.json]].each do |args|
      lines = rails_jobs_warnings("--jobs", "4", "--framework", "rspec", *args)
      assert_equal 1, lines.size, args.inspect
      refute_includes lines.first, "--daemon", args.inspect
    end
    lines = rails_jobs_warnings(file: "daemon: false\njobs: 4\n")
    assert_equal ["[mutineer] jobs in .mutineer.yml has no effect: this --rails run is in-process " \
                  "(daemon: false in .mutineer.yml) and runs one worker.\n"], lines
    assert_empty rails_jobs_warnings("--no-daemon", "--jobs", "4", "--dry-run")
    assert_empty rails_jobs_warnings("--no-daemon", "--jobs", "1")
    assert_empty rails_jobs_warnings("--no-daemon")
  end

  # A capture-only run uses one worker on every backend, so the flag gets its
  # one line there and not this one too.
  def test_a_capture_only_rails_run_says_once_that_jobs_has_no_effect
    with_project do |proj|
      _, err, = mutineer("run", "calculator.rb", "--rails", "--no-daemon", "--jobs", "4", "--capture-only", chdir: proj)
      assert_equal ["[mutineer] --jobs has no effect with --capture-only (no mutant runs); ignoring it."],
                   err.lines(chomp: true).grep(/--jobs/)
    end
  end

  # The warning is the run's: `config` and `migrate` resolve the same flags
  # and print nothing about jobs.
  def test_config_and_migrate_do_not_print_the_jobs_warning
    with_project do |proj|
      _, err, = mutineer("config", "cache_dir", "--rails", "--no-daemon", "--jobs", "4", chdir: proj)
      refute_includes err, "has no effect"
      _, err, = mutineer("migrate", "calculator.rb", "--rails", "--no-daemon", "--jobs", "4", "--dry-run", chdir: proj)
      refute_includes err, "has no effect"
    end
  end

  # A --test directory of specs makes the framework rspec (CLI.expand_tests!),
  # so the default daemon is off: the run is in-process, never the daemon's
  # "supports only --framework minitest" usage error. The boot file is
  # missing, so the run stops when it loads it (exit 2).
  def test_a_directory_of_specs_given_with_test_stays_in_process
    with_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "spec"))
      File.write(File.join(proj, "spec", "calculator_spec.rb"), "# spec\n")
      _, err, status = mutineer("run", "calculator.rb", "--rails", "--test", "spec", "--jobs", "4", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "--jobs has no effect: this --rails run is in-process (RSpec tests)"
      refute_includes err, "--daemon supports only"
    end
  end

  # A source migrate cannot read is not a stale entry (exit 1): exit 3.
  def test_migrate_exits_three_when_a_source_cannot_be_parsed
    skip "root reads any file" if Process.uid.zero?
    with_project do |proj|
      File.chmod(0o000, File.join(proj, "calculator.rb"))
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - 0123456789ab\n")
      _, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "mutineer: error reading:"
    end
  end

  # Rewrites a --format json report as 1.2.0 wrote it: no summary.id_format, and
  # each survivor stored under its old-format id (no file path in the hash).
  def downgrade_baseline(proj, path)
    config = Mutineer::Config.new(sources: [File.join(proj, "calculator.rb")], project_root: proj)
    id_map = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[arithmetic])).last[:id_map]
    doc = JSON.parse(File.read(path))
    doc["summary"].delete("id_format")
    doc["survivors"].each { |h| h["id"] = id_map.fetch(h["id"]) }
    File.write(path, JSON.generate(doc))
  end

  # 2.0 (#244 U4): a baseline with no summary.id_format stores old-format ids,
  # which 2.0 does not match. It exits 2 before the run, on every backend. The
  # same baseline in the new format runs.
  def test_baseline_without_id_format_exits_two
    [[], ["--test-command", "true %{files}"]].each do |backend|
      with_project do |proj|
        run = ->(*extra) do
          mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb", *backend,
                   "--operators", "arithmetic", "--jobs", "1", "--format", "json", *extra, chdir: proj)
        end
        _, err, first = run.("--output", "base.json")
        assert_equal 0, first.exitstatus, err

        out, err, status = run.("--baseline", "base.json")
        assert_equal 0, status.exitstatus, err
        refute JSON.parse(out)["summary"].key?("legacy_id_matches")

        downgrade_baseline(proj, File.join(proj, "base.json"))
        out, err, status = run.("--baseline", "base.json")
        assert_equal 2, status.exitstatus, "backend #{backend.inspect}: #{err}"
        assert_equal "", out
        assert_includes err, "base.json has no summary.id_format, so Mutineer 1.x wrote it."
        assert_includes err, "id_format 3 (#508)"
      end
    end
  end

  # AE9: a format-2 baseline exits 2 and runs no test. The same report with
  # format 3 is read. Taking `baseline:` out of `.mutineer.yml` for one run
  # writes a new baseline.
  def test_a_1_x_baseline_exits_two_and_a_run_without_the_key_writes_a_new_one
    with_project do |proj|
      run = lambda { |*extra|
        mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                 "--operators", "arithmetic", "--jobs", "1", "--format", "json", *extra, chdir: proj)
      }
      out, err, first = run.call("--output", "base.json")
      assert_equal 0, first.exitstatus, err
      doc = JSON.parse(File.read(File.join(proj, "base.json")))
      assert_equal Mutineer::MutantId::FORMAT, doc["summary"]["id_format"]
      doc["summary"]["id_format"] = 2
      File.write(File.join(proj, "base.json"), JSON.generate(doc))
      File.write(File.join(proj, ".mutineer.yml"), "baseline: base.json\n")

      out, err, status = run.call
      assert_equal 2, status.exitstatus, err
      assert_equal "", out
      assert_includes err, "summary.id_format 2"
      refute_includes err, "killed"

      File.write(File.join(proj, "base.json"), JSON.generate(doc.merge("summary" => doc["summary"].merge("id_format" => 3))))
      out, err, status = run.call
      assert_equal 0, status.exitstatus, err
      assert_includes out, '"id"'

      doc["summary"]["id_format"] = 2
      File.write(File.join(proj, "base.json"), JSON.generate(doc))
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      _out, err, status = run.call("--output", "new.json")
      assert_equal 0, status.exitstatus, err
      written = JSON.parse(File.read(File.join(proj, "new.json")))
      assert_equal 3, written["summary"]["id_format"]
    end
  end

  def test_test_helper_require_needs_no_rubyopt
    Dir.mktmpdir("mutineer-helper") do |proj|
      write = ->(path, body) { FileUtils.mkdir_p(File.dirname(File.join(proj, path))); File.write(File.join(proj, path), body) }
      write.("lib/calc.rb", "class Calc\n  def add(a, b) = a + b\nend\n")
      write.("test/test_helper.rb", "require 'minitest/autorun'\nrequire 'calc'\n")
      write.("test/calc_test.rb", "require 'test_helper'\n" \
                                  "class CalcTest < Minitest::Test\n  def test_add = assert_equal(3, Calc.new.add(1, 2))\nend\n")
      run = -> { mutineer("run", "lib/calc.rb", "--test", "test/calc_test.rb", "--format", "json", chdir: proj) }

      out, _err, status = run.call
      assert_equal 0, status.exitstatus
      assert_equal 100.0, JSON.parse(out).dig("summary", "score")

      Dir.mktmpdir("mutineer-helper-copy") do |copy|
        FileUtils.cp_r("#{proj}/.", copy)
        # A capture would drop this marker, so it survives only on a cache hit.
        cache = File.join(copy, ".mutineer/coverage.json")
        File.write(cache, JSON.parse(File.read(cache)).tap { |c| c["map"]["lib/calc.rb:99"] = ["test/calc_test.rb"] }.to_json)
        _out, _err, status = mutineer("run", "lib/calc.rb", "--test", "test/calc_test.rb", chdir: copy)
        assert_equal 0, status.exitstatus
        assert JSON.parse(File.read(cache))["map"].key?("lib/calc.rb:99"), "the cache must hit from another checkout"
      end

      write.("test/calc_test.rb", "require 'missing_helper'\n")
      _out, err, status = run.call
      assert_equal 3, status.exitstatus
      assert_match(/no test recorded coverage/, err)
      assert_match(/missing_helper/, err)
    end
  end

  # Both helper roots hold a check.rb; only test/a/check.rb asserts. A mutant
  # run that reverses the capture's load path order loads the empty one.
  def test_mutant_runs_keep_the_capture_load_path_order
    Dir.mktmpdir("mutineer-order") do |proj|
      write = ->(path, body) { FileUtils.mkdir_p(File.dirname(File.join(proj, path))); File.write(File.join(proj, path), body) }
      write.("lib/calc.rb", "class Calc\n  def add(a, b) = a + b\nend\n")
      %w[a b].each { |d| write.("test/#{d}/test_helper.rb", "require 'minitest/autorun'\n") }
      write.("test/a/check.rb", "module Check\n  def check = assert_equal(3, Calc.new.add(1, 2))\nend\n")
      write.("test/b/check.rb", "module Check\n  def check = pass\nend\n")
      write.("test/a/calc_test.rb", "require 'test_helper'\nrequire 'calc'\nrequire 'check'\n" \
                                    "class CalcTest < Minitest::Test\n  include Check\n  def test_add = check\nend\n")
      write.("test/b/other_test.rb", "require 'test_helper'\nclass OtherTest < Minitest::Test\n  def test_ok = pass\nend\n")

      out, _err, status = mutineer("run", "lib/calc.rb", "--test", "test/a/calc_test.rb", "--test", "test/b/other_test.rb",
                                   "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_equal 100.0, JSON.parse(out).dig("summary", "score")
    end
  end

  def test_help_documents_migrate
    out, _, status = mutineer("--help")
    assert_equal 0, status.exitstatus
    assert_includes out, "migrate [options] <source...>"
    assert_includes out, "matches no mutant"
    assert_includes out, "exits 1 for a miss"
    assert_includes out, "run warns and still exits 0"
  end

  def test_unmatched_ignore_warning_has_the_full_text
    _, err = capture_io { Mutineer::CLI.warn_unmatched_ignores(%w[0123456789ab], Set.new) }
    assert_equal "[mutineer] ignore entry 0123456789ab matched no mutant in this run's sources and operators. " \
                 "If those cover its code, the entry is stale: remove it.\n",
                 err
  end

  # An id that is no old id keeps the #377 text and does not name migrate.
  def test_unmatched_ignore_warning_names_migrate_only_for_an_old_id
    _, err = capture_io do
      Mutineer::CLI.warn_unmatched_ignores(%w[aaaaaaaaaaaa 0123456789ab], Set["aaaaaaaaaaaa"])
    end
    lines = err.lines
    assert_equal old_id_line("aaaaaaaaaaaa"), lines[0]
    refute_includes lines[1], "migrate"
  end

  def test_migrate_rewrites_old_ids_and_keeps_comments_and_key_order
    with_project do |proj|
      pairs = arithmetic_id_pairs(proj)
      (old1, new1), (old2, new2) = pairs
      path = File.join(proj, ".mutineer.yml")
      File.write(path, <<~YML)
        # project
        threshold: 0
        ignore:
          # kept
          - #{old1} # add
          - #{old2}
        operators:
          - arithmetic
      YML
      out, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~YML, File.read(path)
        # project
        threshold: 0
        ignore:
          # kept
          - #{new1} # add
          - #{new2}
        operators:
          - arithmetic
      YML
      assert_equal ["[mutineer] #{old1} -> #{new1}", "[mutineer] #{old2} -> #{new2}"], out.lines.map(&:chomp)
    end
  end

  # Plans 003 and 007 meet here: an ignore: mapping keeps its reason when
  # migrate rewrites the old id inside it.
  def test_migrate_rewrites_an_old_id_inside_a_mapping_entry_and_keeps_its_reason
    with_project do |proj|
      (old1, new1), (old2, new2) = arithmetic_id_pairs(proj)
      path = File.join(proj, ".mutineer.yml")
      File.write(path, <<~YML)
        ignore:
          - id: #{old1}
            reason: same value either way
          - { id: #{old2}, reason: "inline form" }
        operators:
          - arithmetic
      YML
      _, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~YML, File.read(path)
        ignore:
          - id: #{new1}
            reason: same value either way
          - { id: #{new2}, reason: "inline form" }
        operators:
          - arithmetic
      YML
    end
  end

  def test_migrate_dry_run_prints_changes_and_writes_nothing
    with_project do |proj|
      pairs = arithmetic_id_pairs(proj)
      (old1, new1), (old2, new2) = pairs
      path = File.join(proj, ".mutineer.yml")
      original = "ignore:\n  - #{old1}\n  - #{old2}\noperators:\n  - arithmetic\n"
      File.write(path, original)
      out, err, status = mutineer("migrate", "--dry-run", "calculator.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal original, File.read(path)
      assert_includes out, "[mutineer] #{old1} -> #{new1}"
      assert_includes out, "[mutineer] #{old2} -> #{new2}"
      assert_includes err, "dry run"
    end
  end

  def test_migrate_reports_an_unmapped_id_and_exits_1
    with_project do |proj|
      old1, new1 = arithmetic_id_pairs(proj).first
      path = File.join(proj, ".mutineer.yml")
      File.write(path, "ignore:\n  - #{old1}\n  - 0123456789ab # gone\noperators:\n  - arithmetic\n")
      out, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 1, status.exitstatus
      assert_includes out, "[mutineer] #{old1} -> #{new1}"
      assert_includes err, "0123456789ab"
      assert_includes err, "left in place"
      assert_equal "ignore:\n  - #{new1}\n  - 0123456789ab # gone\noperators:\n  - arithmetic\n", File.read(path)
    end
  end

  def test_migrate_of_an_already_migrated_file_changes_nothing
    with_project do |proj|
      pairs = arithmetic_id_pairs(proj)
      (_old1, new1), (_old2, new2) = pairs
      path = File.join(proj, ".mutineer.yml")
      body = "ignore:\n  - #{new1}\n  - #{new2}\noperators:\n  - arithmetic\n"
      File.write(path, body)
      2.times do
        out, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
        assert_equal 0, status.exitstatus, err
        assert_equal "", out
        assert_equal body, File.read(path)
      end
    end
  end

  # 2.0: the old id ignores nothing and warns; after `migrate` the new id
  # ignores the mutant the old id named, with no warning.
  def test_migrate_then_run_ignores_the_mutant_the_old_id_did_not
    with_project do |proj|
      old1, new1 = arithmetic_id_pairs(proj).first
      File.write(File.join(proj, ".mutineer.yml"), "ignore:\n  - #{old1}\noperators:\n  - arithmetic\n")
      before, err, status = ignored_ids(proj)
      assert_equal 0, status.exitstatus, err
      assert_empty before
      refute_empty legacy_warnings(err)
      assert_includes err, "mutineer migrate"

      _out, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err

      after, err, status = ignored_ids(proj)
      assert_equal 0, status.exitstatus, err
      assert_equal [new1], after
      assert_empty legacy_warnings(err)
    end
  end

  # A mapping keeps its reason through migrate, and the run then ignores it.
  def test_migrate_rewrites_an_ignore_mapping_and_the_run_still_ignores_it
    with_project do |proj|
      old1, new1 = arithmetic_id_pairs(proj).first
      File.write(File.join(proj, ".mutineer.yml"),
                 "ignore:\n  - id: #{old1}\n    reason: same value\noperators:\n  - arithmetic\n")
      _out, err, status = mutineer("migrate", "calculator.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      after, err, status = ignored_ids(proj)
      assert_equal 0, status.exitstatus, err
      assert_equal [new1], after
      assert_empty legacy_warnings(err)
    end
  end

  def test_migrate_without_a_config_file_exits_2
    Dir.mktmpdir("mutineer-migrate") do |proj|
      File.write(File.join(proj, "a.rb"), "def f(a) = a + 1\n")
      _, err, status = mutineer("migrate", "a.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, ".mutineer.yml"
    end
  end

  def test_migrate_without_sources_exits_2
    with_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      _, err, status = mutineer("migrate", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "at least one source"
    end
  end

  # A block scalar can hold an ignore id. The command must say so and must
  # not leave the user thinking the file was migrated.
  def test_migrate_rejects_a_block_scalar_and_keeps_the_file
    Dir.mktmpdir("mutineer-migrate") do |proj|
      body = "ignore: |\n  aaaaaaaaaaaa\n"
      File.write(File.join(proj, ".mutineer.yml"), body)
      File.write(File.join(proj, "a.rb"), "def f(a) = a + 1\n")
      _, err, status = mutineer("migrate", "a.rb", chdir: proj)
      assert_equal 2, status.exitstatus
      assert_includes err, "block scalar"
      refute_match(/\.rb:\d+:in /, err)
      assert_equal body, File.read(File.join(proj, ".mutineer.yml"))
    end
  end

  def ignored_ids(proj)
    out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                "--operators", "arithmetic", "--jobs", "1", "--format", "json",
                                chdir: proj)
    [JSON.parse(out).fetch("ignored").map { |row| row.fetch("id") }.sort, err, status]
  end
  # init is a command. A bad flag is a usage error, not an unknown command.
  def test_init_flag_is_usage_not_an_unknown_command
    Dir.mktmpdir("mutineer-init-cli") do |dir|
      _out, err, status = mutineer("init", "--nope", chdir: dir)
      assert_equal 2, status.exitstatus
      refute_includes err, "unknown command"
      assert_includes err, "invalid option"
      refute File.exist?(File.join(dir, ".mutineer.yml"))
    end
  end

  # #394: `config KEY` prints what `run` would use (flag > .mutineer.yml >
  # default), so the GitHub Action can ask instead of copying these rules.
  def test_config_prints_cache_dir_by_precedence
    Dir.mktmpdir("mutineer-config") do |dir|
      out, err, status = mutineer("config", "cache_dir", chdir: dir)
      assert_equal [0, ".mutineer\n"], [status.exitstatus, out], err

      File.write(File.join(dir, ".mutineer.yml"), "cache_dir: ycache\n")
      assert_equal "ycache\n", mutineer("config", "cache_dir", chdir: dir).first
      # A short form the option parser accepts, and a source argument, as a run passes them.
      out, err, status = mutineer("config", "cache_dir", "lib/a.rb", "--cac=zcache", chdir: dir)
      assert_equal [0, "zcache\n"], [status.exitstatus, out], err
      assert_equal %w[.mutineer.yml], Dir.children(dir), "config must not create the cache folder"
    end
  end

  def test_config_prints_the_last_baseline_flag_else_the_file_else_nothing
    Dir.mktmpdir("mutineer-config") do |dir|
      out, err, status = mutineer("config", "baseline", chdir: dir)
      assert_equal [0, ""], [status.exitstatus, out], err

      File.write(File.join(dir, ".mutineer.yml"), "baseline: file.json\n")
      assert_equal "file.json\n", mutineer("config", "baseline", chdir: dir).first
      out, = mutineer("config", "baseline", "--baseline", "a.json", "--base", "b.json", chdir: dir)
      assert_equal "b.json\n", out
    end
  end

  # Qodo: a value that ends in a newline keeps it; the CLI adds exactly one
  # more, so the Action can strip that one and see the real path.
  def test_config_ends_a_value_with_exactly_one_newline
    Dir.mktmpdir("mutineer-config") do |dir|
      File.write(File.join(dir, ".mutineer.yml"), %(baseline: "b.json\\n"\n))
      assert_equal "b.json\n\n", mutineer("config", "baseline", chdir: dir).first
    end
  end

  def test_config_with_an_unknown_or_missing_key_is_a_usage_error
    [%w[config threshold], %w[config]].each do |args|
      out, err, status = mutineer(*args)
      assert_equal 2, status.exitstatus, args.inspect
      assert_empty out
      assert_includes err, "cache_dir, baseline"
      refute_includes err, "unknown command"
    end
  end

  # #526 through the real binary: a test that ends its own process on a wrong
  # sum, as a container's memory limit would, leaves the add mutant errored.
  # Its no_verdict[] entry carries the diff, and git applies it.
  def test_an_errored_mutant_has_a_diff_that_git_applies
    with_project do |proj|
      File.write(File.join(proj, "calculator_kill_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calculator"

        class CalculatorKillTest < Minitest::Test
          def test_add
            Process.kill(:KILL, Process.pid) unless Calculator.new.add(2, 3) == 5
            assert_equal 5, Calculator.new.add(2, 3)
          end
        end
      RUBY
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_kill_test.rb",
                                  "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      entry = JSON.parse(out)["no_verdict"].find { |e| e["status"] == "error" }
      refute_nil entry, out
      assert_equal "calculator.rb", entry["file"]
      File.write(File.join(proj, "m.patch"), entry["diff"])
      _, apply_err, apply = Open3.capture3("git", "apply", "--unidiff-zero", "--check", "m.patch", chdir: proj)
      assert apply.success?, "git apply rejected the diff: #{apply_err}\n#{entry["diff"]}"
    end
  end

  # #479 through the real binary: an in-process reload run with two workers.
  # A require file makes the guard report Calculator after each load, so every
  # forked child logs it. The run prints it once, and the JSON report lists the
  # same rows in summary.callback_growth (#505). The score and the exit code are
  # the same as in a redefine run, which does not reload.
  def test_an_in_process_reload_run_prints_the_callback_growth_warning_once
    with_project do |proj|
      File.write(File.join(proj, "growth_stub.rb"),
                 "require \"mutineer/reload_guards\"\n" \
                 "Mutineer::ReloadGuards::RepeatedCallbacks.define_singleton_method(:grown_classes) { |_| [Calculator] }\n")
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - growth_stub.rb\n")
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--strategy", "reload", "--jobs", "2", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.lines.grep(/\A\[mutineer\] after a reload, 1 class runs a callback/).size, err
      assert_equal ["[mutineer]   Calculator (calculator.rb)\n"], err.lines.grep(/\A\[mutineer\]   Calculator/)
      doc = JSON.parse(out)
      rows = doc["summary"]["callback_growth"]
      assert_equal [{ "class" => "Calculator", "file" => "calculator.rb" }], rows
      warned = err.lines.grep(/\A\[mutineer\]   /).map { |l| l.chomp.match(/\A\[mutineer\]   (.*) \((.*)\)\z/).captures }
      assert_equal rows.map { |r| r.values_at("class", "file") }, warned, "stderr and JSON name the same rows"
      assert_includes doc["killed"].map { |k| k["file"] }, rows.first["file"]
      assert_equal 100.0, doc["summary"]["score"]

      redefine_out, redefine_err, redefine = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                                      "--strategy", "redefine", "--format", "json", chdir: proj)
      assert_equal status.exitstatus, redefine.exitstatus, redefine_err
      redefine_doc = JSON.parse(redefine_out)
      assert_equal [], redefine_doc["summary"]["callback_growth"], "a run that does not reload grows nothing"
      assert_equal doc["summary"]["score"], redefine_doc["summary"]["score"]
    end
  end

  # #505: a reload run with no log writes callback_growth: null, prints no
  # growth header, and finishes as before.
  def test_a_reload_run_without_a_growth_log_reports_null
    with_project do |proj|
      stub = File.join(proj, "no_growth_log.rb")
      File.write(stub, "require \"mutineer\"\n" \
                       "Mutineer::JobPlan.define_singleton_method(:create_callback_growth_log) { nil }\n")
      # -r as its own argument: RUBYOPT would split a path with a space and
      # drop the bundle's own options.
      out, err, status = Open3.capture3(RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", "-r#{stub}", BIN,
                                        "run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                        "--strategy", "reload", "--format", "json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, '"callback_growth":null'
      assert_empty err.lines.grep(/after a reload/)
      assert_equal 100.0, JSON.parse(out)["summary"]["score"]
    end
  end

  # #479: one header, then one line for each class; nothing when no class grew.
  def test_callback_growth_warning_prints_one_header_and_one_line_for_each_class
    out, err = capture_io do
      Mutineer::CLI.warn_callback_growth([%w[Doubled app/models/doubled.rb], ["Once\e[2J", "app/models/once.rb"]])
    end
    assert_empty out
    lines = err.lines
    assert_equal 3, lines.size
    assert_match(/\A\[mutineer\] after a reload, 2 classes run a callback more than once \(#479\)\./, lines[0])
    assert_includes lines[0], "This warning does not change the score or the exit code."
    assert_includes lines[0], "--no-daemon --strategy redefine, or with --test-command"
    assert_equal "[mutineer]   Doubled (app/models/doubled.rb)\n", lines[1]
    assert_equal "[mutineer]   Once\\e[2J (app/models/once.rb)\n", lines[2], "a control character is escaped"

    _out, err = capture_io { Mutineer::CLI.warn_callback_growth([%w[Doubled a.rb], %w[Doubled b.rb]]) }
    assert_includes err, "1 class runs a callback", "one class logged from two files counts once"
    assert_equal 3, err.lines.size

    _out, err = capture_io { Mutineer::CLI.warn_callback_growth([]) }
    assert_empty err
  end

  # --- #496 since_paired_tests ----------------------------------------------

  # AE4: pairing keeps each source's rows, convention tests then mapped tests,
  # and since_tests unions the rows of the live sources in full-list order.
  def test_autopair_records_tests_by_source
    with_test_map_project do |proj|
      config = config_resolved_by_cli(proj, "run", "app/controllers", "app/models")
      Mutineer::CLI.autopair!(config)
      rows = config.tests_by_source
      assert_equal config.sources, rows.keys
      assert_equal %w[test/controllers/boards_controller_test.rb test/controllers/concerns/authentication_test.rb],
                   rows["app/controllers/concerns/board_scoped.rb"].sort
      assert_equal "test/controllers/concerns/authentication_test.rb", rows["app/controllers/concerns/authentication.rb"].first
      assert_includes rows["app/controllers/concerns/authentication.rb"], "test/controllers/boards_controller_test.rb"
      assert_equal ["test/models/board_test.rb"], rows["app/models/board.rb"]
      assert_equal rows.values.flatten.uniq.sort, config.tests.sort

      config.since = "HEAD"
      config.since_paired_tests = true
      live = [[Struct.new(:file).new("app/models/board.rb"), nil, "x"],
              [Struct.new(:file).new("app/controllers/boards_controller.rb"), nil, "y"]]
      expected = config.tests.select do |t|
        %w[test/controllers/boards_controller_test.rb test/models/board_test.rb].include?(t)
      end
      refute_equal config.tests, expected, "the fixture must leave a test out"
      assert_equal expected, Mutineer::JobPlan.since_tests(config, live)
    end
  end

  # #467: a convention pair that does not check the value built at load, a
  # mapped test that does, and a test that loads nothing.
  def write_mapped_load_project(dir, map: true, price_test: true)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "lib/price.rb"), <<~RUBY)
      class Price
        def self.build(base)
          base * 2
        end

        ALL = [build(3)].freeze
      end
    RUBY
    FileUtils.mkdir_p(File.join(dir, "test"))
    if price_test
      File.write(File.join(dir, "test/price_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/price"
        class PriceTest < Minitest::Test
          def test_present
            assert Price
          end
        end
      RUBY
    end
    File.write(File.join(dir, "test/report_test.rb"), <<~RUBY)
      require "minitest/autorun"
      require_relative "../lib/price"
      class ReportTest < Minitest::Test
        def test_all
          assert_equal [6], Price::ALL
        end
      end
    RUBY
    File.write(File.join(dir, "test/mail_test.rb"), <<~RUBY)
      require "minitest/autorun"
      class MailTest < Minitest::Test
        def test_ok
          assert_equal 1, 1
        end
      end
    RUBY
    yaml = +"threshold: 0\n"
    if map
      yaml << <<~YAML
        tests:
          - sources: lib/price.rb
            tests: test/report_test.rb
      YAML
    end
    File.write(File.join(dir, ".mutineer.yml"), yaml)
  end

  def load_line_summary(dir, *args)
    out, err, status = mutineer("run", *args, "--operators", "arithmetic", "--format", "json", chdir: dir)
    [status, err, (JSON.parse(out) rescue nil)]
  end

  def assert_load_line_killed(dir, *args)
    status, err, doc = load_line_summary(dir, *args)
    assert_equal 0, status.exitstatus, err
    assert doc, err
    assert_equal 0, doc["summary"]["ran_at_load"], doc["summary"].inspect
    assert_operator doc["summary"]["killed"], :>, 0
    doc
  end

  def assert_load_line_ran_at_load(dir, *args)
    status, err, doc = load_line_summary(dir, *args)
    assert_equal 0, status.exitstatus, err
    assert_equal 1, doc["summary"]["ran_at_load"], doc["summary"].inspect
    assert_equal 1, doc["summary"]["ran_at_load_tested"]
    assert_equal true, doc["ran_at_load"].first["tested"]
    assert_equal 0, doc["summary"]["killed"]
  end

  # AE1: the mapped test is in the run and kills the load-only mutant.
  # `./lib/price.rb` is the same run. --matrix names the mapped test.
  def test_a_mapped_test_kills_a_load_only_mutant
    Dir.mktmpdir("mutineer-mapped-load") do |dir|
      write_mapped_load_project(dir)
      assert_load_line_killed(dir, "lib/price.rb")
      assert_load_line_killed(dir, "./lib/price.rb")
      status, err, doc = load_line_summary(dir, "lib/price.rb", "--matrix")
      assert_equal 0, status.exitstatus, err
      files = doc["matrix"]["tests"].map { |test| test["file"] }
      report = files.index { |file| file.end_with?("test/report_test.rb") }
      refute_nil report, files.inspect
      killed_by = doc["matrix"]["mutants"].flat_map { |row| row["killed_by"] }
      assert_includes killed_by, report
    end
  end

  # AE2: no convention file, the map still kills. No map and an explicit
  # test list that holds the checking test also kills. No pair and no map
  # exits 2.
  def test_a_load_only_mutant_stays_killed_without_a_convention_pair
    Dir.mktmpdir("mutineer-mapped-load") do |dir|
      write_mapped_load_project(dir, price_test: false)
      assert_load_line_killed(dir, "lib/price.rb")
    end
    Dir.mktmpdir("mutineer-mapped-load") do |dir|
      write_mapped_load_project(dir, map: false)
      assert_load_line_killed(dir, "lib/price.rb", "--test", "test/report_test.rb", "--test", "test/mail_test.rb")
    end
    Dir.mktmpdir("mutineer-mapped-load") do |dir|
      write_mapped_load_project(dir, map: false, price_test: false)
      _out, err, status = mutineer("run", "lib/price.rb", chdir: dir)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "no test files found by convention"
    end
  end

  # AE3: --test turns the map off, so the checking test does not judge the line.
  def test_test_flag_ignores_the_map_for_a_load_only_line
    Dir.mktmpdir("mutineer-mapped-load") do |dir|
      write_mapped_load_project(dir)
      assert_load_line_ran_at_load(dir, "lib/price.rb", "--test", "test/price_test.rb", "--test", "test/report_test.rb")
    end
  end

  # AE6: redefine runs the mapped test and cannot kill the mutant.
  def test_redefine_keeps_a_mapped_load_only_mutant_at_ran_at_load
    Dir.mktmpdir("mutineer-mapped-load") do |dir|
      write_mapped_load_project(dir)
      assert_load_line_ran_at_load(dir, "lib/price.rb", "--strategy", "redefine")
    end
  end

  # R5: a Minitest file and an RSpec file for one source, with no tests: entry.
  # The rows CLI stores are the convention tests, so load_line_pairs matches
  # a map that does not receive them.
  def test_both_frameworks_for_one_source_keep_the_base_load_line_pairs
    %w[minitest rspec].each do |framework|
      Dir.mktmpdir("mutineer-both-frameworks") do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "lib/price.rb"), "class Price\n  N = 1\nend\n")
        FileUtils.mkdir_p(File.join(dir, "test"))
        File.write(File.join(dir, "test/price_test.rb"), "class PriceTest < Minitest::Test; end\n")
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.write(File.join(dir, "spec/price_spec.rb"), "RSpec.describe(Price)\n")
        File.write(File.join(dir, ".mutineer.yml"), "threshold: 0\n")
        config = config_resolved_by_cli(dir, "run", "lib/price.rb", "--framework", framework)
        Mutineer::CLI.prepare_test_map!(config)
        Mutineer::CLI.autopair!(config)
        refute_empty config.tests, framework
        args = { source_paths: config.sources, test_paths: config.tests, cache_dir: File.join(dir, "cache"),
                 project_root: dir, framework: framework }
        base = Mutineer::CoverageMap.new(**args)
        with_rows = Mutineer::CoverageMap.new(**args, tests_by_source: config.tests_by_source)
        assert_equal base.send(:load_line_pairs), with_rows.send(:load_line_pairs), framework
        refute_empty with_rows.send(:load_line_pairs).values.flatten, framework
      end
    end
  end

  # The autopair fixture in a git repository, with one changed arithmetic
  # line in lib/calc.rb and none in lib/greeter.rb.
  def with_since_autopair_project(yaml: "threshold: 0\n")
    with_autopair_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), yaml)
      [%w[init -q], %w[config user.email t@t], %w[config user.name t], %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), args.join(" ")
      end
      calc = File.join(proj, "lib/calc.rb")
      File.write(calc, File.read(calc).sub("a + b", "a + b # touched"))
      yield proj
    end
  end

  # #728: under --since the clean check first runs the tests of the source
  # that holds a mutant. Here those two fail together and pass with the
  # third file, so the run goes on and the JSON report names the two.
  def test_a_wide_retry_that_passes_names_the_narrowed_files_in_the_json_report
    Dir.mktmpdir("mutineer-wide-retry") do |proj|
      files = {
        "lib/calc.rb" => "class Calc\n  def add(a, b)\n    a + b\n  end\nend\n",
        "lib/greeter.rb" => "class Greeter\n  def double(n)\n    n * 2\n  end\nend\n",
        "test/calc_test.rb" => "require \"minitest/autorun\"\nrequire_relative \"../lib/calc\"\n$calc_test_loaded = true\n" \
                               "class CalcTest < Minitest::Test\n  def test_add = assert_equal(5, Calc.new.add(2, 3))\nend\n",
        "test/calc_order_test.rb" => "require \"minitest/autorun\"\nrequire_relative \"../lib/calc\"\n" \
                                     "class CalcOrderTest < Minitest::Test\n  def test_order\n    Calc.new.add(1, 1)\n" \
                                     "    assert(!$calc_test_loaded || $greeter_test_loaded, \"order\")\n  end\nend\n",
        "test/greeter_test.rb" => "require \"minitest/autorun\"\nrequire_relative \"../lib/greeter\"\n$greeter_test_loaded = true\n" \
                                  "class GreeterTest < Minitest::Test\n  def test_double = assert_equal(6, Greeter.new.double(3))\nend\n"
      }
      files.each do |rel, body|
        FileUtils.mkdir_p(File.dirname(File.join(proj, rel)))
        File.write(File.join(proj, rel), body)
      end
      [%w[init -q], %w[config user.email t@t], %w[config user.name t], %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), args.join(" ")
      end
      File.write(File.join(proj, "lib/calc.rb"), files["lib/calc.rb"].sub("a + b", "a + b # touched"))
      out, err, status = mutineer("run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--format", "json",
                                  "--test", "test/calc_test.rb", "--test", "test/greeter_test.rb",
                                  "--test", "test/calc_order_test.rb", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "failed together, but the 3 test files of every source passed together", err
      assert_equal %w[test/calc_order_test.rb test/calc_test.rb], JSON.parse(out)["summary"]["narrowed_clean_failed"]
    end
  end

  NARROWED = "[mutineer] --since: running 1 of 2 test files, the ones paired with the 1 of 2 paired sources " \
             "that has a mutant on a changed line."

  # AE1, AE2: the flag narrows a --since run and prints one line, and so does
  # a run with no flag and no gate (#553). --no-since-paired-tests is the 1.x
  # run. The jobs and the report do not change (R7).
  def test_since_paired_tests_narrows_a_since_run
    with_since_autopair_project do |proj|
      args = ["run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--format", "json"]
      out, err, status = mutineer(*args, "--since-paired-tests", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.scan(NARROWED).size, err
      narrowed = JSON.parse(out)

      out, err, status = mutineer(*args, chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.scan(NARROWED).size, "no flag: the default narrows (#553)"
      assert_equal JSON.parse(out)["summary"].except("seconds"), narrowed["summary"].except("seconds")

      out, err, status = mutineer(*args, "--no-since-paired-tests", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "--since: running"
      full = JSON.parse(out)
      assert_equal [true, false], [narrowed, full].map { |doc| doc["summary"]["tests_narrowed"] }
      assert_equal full["summary"].except("seconds", "tests_narrowed"), narrowed["summary"].except("seconds", "tests_narrowed")
      assert_equal full["per_source"].map { |r| r["file"] }, narrowed["per_source"].map { |r| r["file"] }
    end
  end

  # AE3, AE5, R3: --test and a reused --coverage-from (a --boot run) keep the
  # full list and say the setting has no effect. A --coverage-from that the
  # run ignores (no --boot) does not stop narrowing. A dry run prints neither line.
  def test_since_paired_tests_has_no_effect_with_test_or_coverage_from
    with_since_autopair_project do |proj|
      base = ["run", "lib", "--since", "HEAD", "--since-paired-tests", "--operators", "arithmetic"]
      _out, err, status = mutineer(*base, "--test", "test", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "[mutineer] --since-paired-tests has no effect when --test is given"
      refute_includes err, "--since: running"

      File.write(File.join(proj, "cov.json"), "{}")
      _out, err, status = mutineer(*base, "--coverage-from", "cov.json", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "--coverage-from has no effect with a run without --rails/--boot"
      refute_includes err, "--since-paired-tests has no effect"
      assert_includes err, NARROWED

      _out, err, = mutineer(*base, "--boot", "lib/calc.rb", "--coverage-from", "cov.json", chdir: proj)
      assert_includes err, "[mutineer] --since-paired-tests has no effect when --coverage-from is given"
      refute_includes err, "--since: running"

      out, err, status = mutineer(*base, "--dry-run", chdir: proj)
      assert_equal 0, status.exitstatus, err
      dry_without, = mutineer("run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--dry-run", chdir: proj)
      assert_equal dry_without, out
      refute_includes err, "since-paired-tests"
      refute_includes err, "--since: running"
    end
  end

  # The file key turns it on; a typed --no-since-paired-tests beats it.
  # `since_paired_tests: false` and a run without --since print nothing.
  def test_since_paired_tests_file_key_and_negation
    with_since_autopair_project(yaml: "since_paired_tests: true\n") do |proj|
      base = ["run", "lib", "--operators", "arithmetic"]
      _out, err, = mutineer(*base, "--since", "HEAD", chdir: proj)
      assert_includes err, NARROWED

      _out, err, = mutineer(*base, "--since", "HEAD", "--test", "test", chdir: proj)
      assert_includes err, "[mutineer] since_paired_tests in .mutineer.yml has no effect when --test is given"

      _out, err, status = mutineer(*base, "--since", "HEAD", "--no-since-paired-tests", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "since_paired_tests"
      refute_includes err, "--since: running"

      _out, err, = mutineer(*base, "--test", "test", chdir: proj)
      refute_includes err, "since_paired_tests", "no --since: the key stays silent"
    end
  end

  # R3: a --test-command run never narrows, and says so once.
  def test_since_paired_tests_has_no_effect_with_test_command
    with_since_autopair_project do |proj|
      File.write(File.join(proj, "run.rb"), <<~RUBY)
        require "json"
        File.write("files.txt", JSON.generate(ARGV) + "\n", mode: "a")
        ARGV.each { |f| require File.expand_path(f) }
      RUBY
      _out, err, status = mutineer("run", "lib", "--since", "HEAD", "--since-paired-tests", "--operators", "arithmetic",
                                   "--test-command", "#{RbConfig.ruby} run.rb %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.scan("[mutineer] --since-paired-tests has no effect when --test-command is given").size, err
      refute_includes err, "--since: running"
      runs = File.readlines(File.join(proj, "files.txt"), chomp: true)
      refute_empty runs
      runs.each { |line| assert_equal %w[calc_test.rb greeter_test.rb], JSON.parse(line).map { |f| File.basename(f) } }
    end
  end

  # #552 item 3: a mutant that only another source's test covers, and does not
  # kill. lib/price.rb has the changed line; test/price_test.rb never calls
  # Price#total; test/cart_test.rb (paired with lib/cart.rb) calls it with no
  # assertion. Each test file writes a marker when it loads.
  def with_hidden_survivor_project(yaml: "threshold: 0\n")
    Dir.mktmpdir("mutineer-hidden-survivor") do |proj|
      FileUtils.mkdir_p([File.join(proj, "lib"), File.join(proj, "test")])
      File.write(File.join(proj, "lib/price.rb"), <<~RUBY)
        class Price
          def total(a, b)
            a + b
          end

          def label
            "price"
          end
        end
      RUBY
      File.write(File.join(proj, "lib/cart.rb"), "class Cart\n  def size\n    1\n  end\nend\n")
      File.write(File.join(proj, "test/price_test.rb"), <<~RUBY)
        File.write(File.join(__dir__, "price_loaded.txt"), "x", mode: "a")
        require "minitest/autorun"
        require_relative "../lib/price"
        class PriceTest < Minitest::Test
          def test_label
            assert_equal "price", Price.new.label
          end
        end
      RUBY
      File.write(File.join(proj, "test/cart_test.rb"), <<~RUBY)
        File.write(File.join(__dir__, "cart_loaded.txt"), "x", mode: "a")
        require "minitest/autorun"
        require_relative "../lib/cart"
        require_relative "../lib/price"
        class CartTest < Minitest::Test
          def test_size
            Price.new.total(1, 2)
            assert_equal 1, Cart.new.size
          end
        end
      RUBY
      File.write(File.join(proj, "base.json"), JSON.generate("schema_version" => Mutineer::Reporter::SCHEMA_VERSION,
                                                             "summary" => { "id_format" => Mutineer::MutantId::FORMAT }, "survivors" => []))
      File.write(File.join(proj, ".mutineer.yml"), yaml)
      [%w[init -q], %w[config user.email t@t], %w[config user.name t], %w[add .], %w[commit -qm base]].each do |args|
        assert system("git", "-C", proj, *args, out: File::NULL, err: File::NULL), args.join(" ")
      end
      price = File.join(proj, "lib/price.rb")
      File.write(price, File.read(price).sub("a + b", "a + b # touched"))
      yield proj
    end
  end

  BASELINE_GUARD = "[mutineer] --since-paired-tests has no effect when --baseline is given"

  # AE5 (#553): with no flag, a --threshold run keeps every test, so the gate
  # sees the survivor that cart_test.rb reaches and fails. A written flag
  # still narrows: the mutant hides as no_coverage, the gate passes, and the
  # narrowing line says why.
  def test_the_default_keeps_every_test_under_threshold
    with_hidden_survivor_project do |proj|
      args = ["run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--format", "json", "--threshold", "50"]
      out, err, status = mutineer(*args, chdir: proj)
      assert_equal 1, status.exitstatus, err
      refute_includes err, "--since: running"
      refute_includes err, "has no effect"
      assert_path_exists File.join(proj, "test/cart_loaded.txt")
      full = JSON.parse(out)
      assert_equal false, full["summary"]["tests_narrowed"]
      refute_empty full["survivors"]

      FileUtils.rm_f(File.join(proj, "test/cart_loaded.txt"))
      out, err, status = mutineer(*args, "--since-paired-tests", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "--since: running 1 of 2 test files"
      assert_includes err, "so this --threshold gate can pass where a full run fails"
      refute_path_exists File.join(proj, "test/cart_loaded.txt")
      assert_equal true, JSON.parse(out)["summary"]["tests_narrowed"]
    end
  end

  # #553: the default (nil) is not a written setting, so a run that cannot
  # narrow says nothing about it: --test, --test-command, --baseline.
  def test_the_default_prints_no_no_effect_line
    with_hidden_survivor_project do |proj|
      File.write(File.join(proj, "run.rb"), "ARGV.each { |f| require File.expand_path(f) }\n")
      base = ["run", "lib", "--since", "HEAD", "--operators", "arithmetic"]
      {
        "--test" => ["--test", "test"],
        "--test-command" => ["--test-command", "#{RbConfig.ruby} run.rb %{files}"],
        "--baseline" => ["--baseline", "base.json"]
      }.each do |label, extra|
        _out, err, = mutineer(*base, *extra, chdir: proj)
        refute_includes err, "has no effect", label
        refute_includes err, "--since: running", label
      end
    end
  end

  # #552 item 3: without --baseline, narrowing drops cart_test.rb and the
  # mutant hides as no_coverage. With --baseline (flag or file key), the run
  # keeps cart_test.rb, the mutant survives, the gate names it as new and
  # exits 1, and stderr says so once. The guarded run equals a run without
  # the setting.
  def test_since_paired_tests_keeps_every_test_under_baseline
    with_hidden_survivor_project do |proj|
      args = ["run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--format", "json"]
      cart_loaded = File.join(proj, "test/cart_loaded.txt")
      out, err, status = mutineer(*args, "--since-paired-tests", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes err, "--since: running 1 of 2 test files"
      refute_path_exists cart_loaded, "the narrowed run never loads cart_test.rb"
      hidden = JSON.parse(out)
      assert_empty hidden["survivors"]
      refute_empty hidden["no_coverage"]
      assert hidden["no_coverage"].all? { |m| m["file"] == "lib/price.rb" }, hidden["no_coverage"].inspect

      out, err, status = mutineer(*args, "--since-paired-tests", "--baseline", "base.json", chdir: proj)
      assert_equal 1, status.exitstatus, err
      assert_equal 1, err.scan(BASELINE_GUARD).size, err
      assert_equal "#{BASELINE_GUARD}\n", err.lines.grep(/has no effect/).join
      refute_includes err, "--since: running"
      assert_path_exists cart_loaded, "the guarded run captures cart_test.rb"
      guarded = JSON.parse(out)
      assert_equal [true, false], [hidden, guarded].map { |doc| doc["summary"]["tests_narrowed"] }
      assert_empty guarded["no_coverage"]
      ids = hidden["no_coverage"].map { |m| m["id"] }.sort
      assert_equal ids, guarded["survivors"].map { |m| m["id"] }.sort, "the hidden mutants now survive"
      assert_equal ids, guarded["baseline"]["new_survivors"].map { |m| m["id"] }.sort
      assert guarded["baseline"]["regressed"], guarded["baseline"].inspect

      out, err, status = mutineer(*args, "--baseline", "base.json", chdir: proj)
      assert_equal 1, status.exitstatus, err
      refute_includes err, "has no effect"
      no_timing = ->(doc) { doc["survivors"].map { |m| m.except("seconds") } }
      assert_equal no_timing.call(guarded), no_timing.call(JSON.parse(out))
    end

    with_hidden_survivor_project(yaml: "threshold: 0\nbaseline: base.json\nsince_paired_tests: true\n") do |proj|
      _out, err, status = mutineer("run", "lib", "--since", "HEAD", "--operators", "arithmetic", chdir: proj)
      assert_equal 1, status.exitstatus, err
      assert_equal 1, err.scan("[mutineer] since_paired_tests in .mutineer.yml has no effect when " \
                               "baseline in .mutineer.yml is given").size, err
      refute_includes err, "--since: running"

      # The note names the first reason that applies: --test and a reused
      # --coverage-from come before the baseline.
      _out, err, = mutineer("run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--test", "test", chdir: proj)
      assert_equal ["[mutineer] since_paired_tests in .mutineer.yml has no effect when --test is given\n"],
                   err.lines.grep(/has no effect when/), err
      File.write(File.join(proj, "cov.json"), "{}")
      _out, err, = mutineer("run", "lib", "--since", "HEAD", "--operators", "arithmetic", "--boot", "lib/price.rb",
                            "--coverage-from", "cov.json", chdir: proj)
      assert_equal ["[mutineer] since_paired_tests in .mutineer.yml has no effect when --coverage-from is given\n"],
                   err.lines.grep(/has no effect when/), err
    end
  end

  # --- #494 Packwerk pairing --------------------------------------------------

  def with_packs_project
    Dir.mktmpdir("mutineer-packs") do |proj|
      FileUtils.cp_r(File.join(FIXTURES, "packs_layout", "."), proj)
      File.write(File.join(proj, ".mutineer.yml"), "threshold: 0\n")
      yield proj
    end
  end

  # AE7, AE11, R10, R11: a pack source pairs with its pack test, which kills
  # its mutants. A pack source with no test stays unpaired and counted, in the
  # real run and in the dry run.
  def test_pack_source_pairs_with_the_test_in_its_pack
    with_packs_project do |proj|
      out, err, status = mutineer("run", "packs/catalog/app", "packs/billing/app", "--format", "json", "--matrix",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal ["packs/catalog/app/models/item.rb"], doc["per_source"].map { |row| row["file"] }
      killers = doc["matrix"]["mutants"].flat_map { |m| m["killed_by"] }.map { |i| doc["matrix"]["tests"][i]["file"] }
      refute_empty killers
      assert_equal ["packs/catalog/test/models/item_test.rb"], killers.uniq
      assert_equal doc["summary"]["total"], doc["summary"]["killed"]
      assert_equal 1, doc["summary"]["unpaired_sources"]
      assert_equal [{ "file" => "packs/billing/app/models/invoice.rb", "mutants" => 1 }], doc["unpaired_sources"]
      assert_equal 1, err.scan("no test found by convention").size, err
      assert_includes err, "no test found by convention for packs/billing/app/models/invoice.rb"

      out, err, status = mutineer("run", "packs/catalog/app", "packs/billing/app", "--dry-run", "--operators",
                                  "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "1 unpaired (1 source has no paired test"
    end
  end

  # Devin on #557: a pack test that requires the app's root test/test_helper.rb
  # by name must load it. Without the root test/ on the load path, capture
  # fails and the pack source's mutants score uncapturable.
  def test_pack_test_loads_the_root_test_helper
    with_packs_project do |proj|
      FileUtils.mkdir_p(File.join(proj, "test"))
      File.write(File.join(proj, "test/test_helper.rb"), "require \"minitest/autorun\"\nPACKS_HELPER = true\n")
      test = File.join(proj, "packs/catalog/test/models/item_test.rb")
      File.write(test, File.read(test).sub('require "minitest/autorun"', 'require "test_helper"'))
      out, err, status = mutineer("run", "packs/catalog/app", "--format", "json", "--operators", "arithmetic",
                                  chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_operator doc["summary"]["total"], :>, 0
      assert_equal doc["summary"]["total"], doc["summary"]["killed"], err
      refute_includes err, "cannot load such file -- test_helper"
    end
  end

  # The load-root rule: a test under packs/ with no helper above it gets the
  # nearest ancestor's test/ or spec/ helper folder. Other tests do not.
  def test_test_load_roots_adds_the_root_helper_folder_for_a_pack_test
    Dir.mktmpdir do |dir|
      %w[test/test_helper.rb packs/a/test/models/x_test.rb packs/b/test/test_helper.rb packs/b/test/y_test.rb
         lone/z_test.rb spec/spec_helper.rb packs/c/spec/w_spec.rb].each do |rel|
        FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
        FileUtils.touch(File.join(dir, rel))
      end
      roots = ->(rel) { Mutineer::JobPlan.test_load_roots([File.join(dir, rel)], project_root: dir) }
      assert_equal [File.join(dir, "test"), File.join(dir, "packs/a/test/models")], roots.call("packs/a/test/models/x_test.rb")
      assert_equal [File.join(dir, "packs/b/test")], roots.call("packs/b/test/y_test.rb")
      assert_equal [File.join(dir, "lone")], roots.call("lone/z_test.rb"), "a test outside packs/ keeps the 1.9.0 roots"
      assert_includes roots.call("packs/c/spec/w_spec.rb"), File.join(dir, "spec")
      assert_equal [File.join(dir, "packs/a/test/models")],
                   Mutineer::JobPlan.test_load_roots([File.join(dir, "packs/a/test/models/x_test.rb")]),
                   "without a project root there is no pack rule"
    end
  end

  LEFT_OUT_ITEM = "[mutineer] folder sources: left out 1 file, such as packs/catalog/test/models/item_test.rb"

  # AE6 (#554): `run packs` leaves out the pack test folder and says so once.
  # Only the pack source with no test is unpaired.
  def test_packs_directory_source_leaves_out_the_pack_test_folder
    with_packs_project do |proj|
      out, err, status = mutineer("run", "packs", "--format", "json", "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      assert_equal %w[packs/billing/app/models/invoice.rb], doc["unpaired_sources"].map { |row| row["file"] }
      assert_equal 1, err.scan("no test found by convention").size, err
      assert_equal 1, err.scan(LEFT_OUT_ITEM).size, err
      assert_includes err, "; type a test folder to keep its files)"
      assert_equal ["packs/catalog/app/models/item.rb"], doc["per_source"].map { |row| row["file"] }
    end
  end

  # AE7 (P5): with --test, the pack test is no longer scored as a source, and
  # stdout is one JSON document (no Minitest output after it).
  def test_packs_directory_source_with_test_folder_reports_one_json_document
    with_packs_project do |proj|
      out, err, status = mutineer("run", "packs", "--test", "packs/catalog/test", "--format", "json",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      refute doc["per_source"].any? { |row| row["file"].start_with?("packs/catalog/test") }, doc["per_source"].inspect
      item = doc["per_source"].find { |row| row["file"] == "packs/catalog/app/models/item.rb" }
      assert item["killed"].positive?, item.inspect
      assert_equal 0, item["survived"], item.inspect
    end
  end

  # AE14, AE15: a typed test folder keeps its file; a typed pack folder does
  # not; a run whose only source is in the --test list exits 2.
  def test_typed_folders_and_the_test_list_decide_the_left_out_count
    with_packs_project do |proj|
      dry = ["--dry-run", "--operators", "arithmetic"]
      _out, err, = mutineer("run", "packs", "packs/catalog/test", *dry, chdir: proj)
      refute_includes err, "left out", err
      _out, err, = mutineer("run", "packs", "packs/catalog", *dry, chdir: proj)
      assert_equal 1, err.scan(LEFT_OUT_ITEM).size, err

      _out, err, status = mutineer("run", "packs/catalog/test", "--test", "packs/catalog/test", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_operator err.index(LEFT_OUT_ITEM), :<, err.index("run requires at least one source file"), err
    end
  end

  # AE9 (U4): a test_*.rb file typed as a source inside a pack test folder is
  # caught by the guard.
  def test_test_prefixed_file_in_a_pack_test_folder_is_refused_as_a_source
    with_packs_project do |proj|
      File.write(File.join(proj, "packs/catalog/test/models/test_item_extra.rb"), "# a test\n")
      _out, err, status = mutineer("run", "packs/catalog/test/models/test_item_extra.rb",
                                   "--test", "packs/catalog/test/models/item_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "looks like a test file, not a source"
    end
  end

  # A gem-shaped project: lib/calc.rb, a killing test at <test_dir>/<test_name>.
  def with_calc_gem(lib_dir, test_rel)
    Dir.mktmpdir("mutineer-gem") do |proj|
      FileUtils.mkdir_p(File.join(proj, lib_dir))
      File.write(File.join(proj, lib_dir, "calc.rb"), "class Calc\n  def add(a, b) = a + b\nend\n")
      test_abs = File.join(proj, test_rel)
      FileUtils.mkdir_p(File.dirname(test_abs))
      calc = Pathname(File.join(proj, lib_dir, "calc.rb")).relative_path_from(File.dirname(test_abs))
      File.write(test_abs, <<~RUBY)
        require "minitest/autorun"
        require_relative "#{calc.to_s.delete_suffix('.rb')}"
        class CalcTest < Minitest::Test
          def test_add = assert_equal(5, Calc.new.add(2, 3))
        end
      RUBY
      yield proj
    end
  end

  # One JSON document on stdout, and the files of its per_source[].
  def json_sources(*args, chdir:)
    out, err, status = mutineer(*args, "--format", "json", "--operators", "arithmetic", chdir: chdir)
    assert_equal 0, status.exitstatus, err
    doc = JSON.parse(out)
    assert doc["per_source"].all? { |row| row["survived"].zero? && row["killed"].positive? }, doc["per_source"].inspect
    [doc["per_source"].map { |row| row["file"] }, err]
  end

  # AE11 (P6, P10): the same rule outside packs/, and at the project root.
  def test_gem_and_root_folder_sources_leave_out_their_test_folder
    with_calc_gem("gems/calc/lib", "gems/calc/test/calc_test.rb") do |proj|
      files, = json_sources("run", "gems", "--test", "gems/calc/test", chdir: proj)
      assert_equal ["gems/calc/lib/calc.rb"], files
      files, = json_sources("run", ".", "--test", "test", chdir: File.join(proj, "gems/calc"))
      assert_equal ["lib/calc.rb"], files
    end
  end

  # AE12 (P9), AE13: a test beside its source leaves through the --test list,
  # and a run with nothing to leave out prints no line.
  def test_a_test_beside_its_source_leaves_through_the_test_list
    with_calc_gem("lib", "lib/calc_test.rb") do |proj|
      files, err = json_sources("run", "lib", "--test", "lib", chdir: proj)
      assert_equal ["lib/calc.rb"], files
      assert_equal 1, err.scan("[mutineer] folder sources: left out 1 file, such as lib/calc_test.rb").size, err
      refute_includes err, "type a test folder", "typing a folder does not keep a --test list file"
    end
    # Another spelling of the test, and a symlink to its folder, still match (Devin on #601).
    with_calc_gem("lib", "lib/calc_test.rb") do |proj|
      File.symlink(File.join(proj, "lib"), File.join(proj, "link"))
      ["./lib/calc_test.rb", "link/calc_test.rb"].each do |test|
        files, = json_sources("run", "lib", "--test", test, chdir: proj)
        assert_equal ["lib/calc.rb"], files, test
      end
    end
    with_calc_gem("lib", "test/calc_test.rb") do |proj|
      _files, err = json_sources("run", "lib", chdir: proj)
      refute_includes err, "left out"
    end
  end

  # --- #638: a written --jobs has no effect under --fail-fast -------------

  FAIL_FAST_JOBS = "has no effect"

  # Resolves the two layers as the CLI does, then prints its two jobs lines.
  def fail_fast_jobs_warning(cli, file = {})
    config = nil
    _, resolve_err = capture_io { config = Mutineer::Config.resolve({ sources: ["a.rb"] }.merge(cli), file) }
    _, err = capture_io do
      Mutineer::CLI.warn_in_process_rails_jobs(config)
      Mutineer::CLI.warn_fail_fast_jobs(config)
    end
    resolve_err + err
  end

  def test_jobs_with_fail_fast_prints_one_line
    err = fail_fast_jobs_warning({ jobs: 4, fail_fast: true })
    assert_equal 1, err.scan(FAIL_FAST_JOBS).size
    assert_includes err, "--jobs has no effect: --fail-fast stops at the first survivor"
  end

  def test_no_fail_fast_jobs_line_without_a_written_count_above_one
    refute_includes fail_fast_jobs_warning({ fail_fast: true }), FAIL_FAST_JOBS
    refute_includes fail_fast_jobs_warning({ jobs: 1, fail_fast: true }), FAIL_FAST_JOBS
    refute_includes fail_fast_jobs_warning({ jobs: 4, fail_fast: true, dry_run: true }), FAIL_FAST_JOBS
    refute_includes fail_fast_jobs_warning({ jobs: 4 }), FAIL_FAST_JOBS
  end

  def test_fail_fast_jobs_line_names_the_config_file
    err = fail_fast_jobs_warning({ fail_fast: true }, { jobs: 4 })
    assert_includes err, "jobs in .mutineer.yml has no effect: --fail-fast"
    err = fail_fast_jobs_warning({ jobs: 4 }, { fail_fast: true })
    assert_includes err, "--jobs has no effect: fail_fast in .mutineer.yml"
  end

  # An in-process --rails run already runs one worker and says so.
  def test_in_process_rails_prints_only_its_own_jobs_line
    err = fail_fast_jobs_warning({ rails: true, daemon: false, jobs: 4, fail_fast: true })
    assert_equal 1, err.scan(FAIL_FAST_JOBS).size
    assert_includes err, "--jobs has no effect: this --rails run is in-process (--no-daemon) and runs one worker"
  end

  # The daemon keeps the written count, so only the --fail-fast line prints.
  def test_rails_on_the_daemon_prints_the_fail_fast_jobs_line
    err = fail_fast_jobs_warning({ rails: true, jobs: 4, fail_fast: true })
    assert_equal 1, err.scan(FAIL_FAST_JOBS).size
    assert_includes err, "--jobs has no effect: --fail-fast stops at the first survivor"
  end

  # The probe of #638, end to end: one line, and the exit code of the same
  # run without --jobs.
  def test_fail_fast_jobs_run_prints_the_line_once_and_keeps_its_exit_code
    with_project do |proj|
      run = ["run", "calculator.rb", "--test", "calculator_weak_test.rb", "--fail-fast"]
      _, plain_err, plain = mutineer(*run, chdir: proj)
      _, err, status = mutineer(*run, "--jobs", "4", chdir: proj)
      refute_includes plain_err, FAIL_FAST_JOBS
      assert_equal 1, err.scan(FAIL_FAST_JOBS).size
      assert_equal plain.exitstatus, status.exitstatus
    end
  end

  # --- #599 a --test path names its test folders -----------------------------

  # The project of #599: a tests/ folder with a helper that holds code.
  def with_tests_folder_project(&)
    with_calc_gem("lib", "tests/calc_test.rb") do |proj|
      File.write(File.join(proj, "tests/test_helper.rb"), "module Support\n  def self.two = 1 + 1\nend\n")
      yield proj
    end
  end

  # A --test-command runner that takes files and folders, kept outside the
  # project so a folder source does not read it.
  def with_folder_runner
    Dir.mktmpdir("mutineer-runner") do |dir|
      runner = File.join(dir, "runner.rb")
      File.write(runner, <<~RUBY)
        files = ARGV.flat_map { |p| File.directory?(p) ? Dir[File.join(p, "**/*_test.rb")] : [p] }
        files.each { |f| require File.expand_path(f) }
      RUBY
      yield %(#{RbConfig.ruby} #{runner} %{files})
    end
  end

  def assert_tests_folder_left_out(files, err)
    assert_equal ["lib/calc.rb"], files
    assert_includes err, "[mutineer] folder sources: left out 2 files, such as tests/calc_test.rb"
    assert_includes err, "tests folder that a --test path goes through"
    assert_includes err, "type a test folder to keep its files"
  end

  def test_a_tests_folder_of_the_test_list_is_not_a_source
    with_tests_folder_project do |proj|
      files, err = json_sources("run", ".", "--test", "tests", chdir: proj)
      assert_tests_folder_left_out(files, err)
      files, err = json_sources("run", ".", "--test", "tests/calc_test.rb", chdir: proj)
      assert_tests_folder_left_out(files, err)
    end
  end

  def test_a_tests_folder_of_the_test_list_is_not_a_source_under_test_command
    with_tests_folder_project do |proj|
      with_folder_runner do |command|
        files, err = json_sources("run", ".", "--test", "tests", "--test-command", command, chdir: proj)
        assert_tests_folder_left_out(files, err)
        files, err = json_sources("run", ".", "--test", "tests/calc_test.rb", "--test-command", command, chdir: proj)
        assert_tests_folder_left_out(files, err)
      end
    end
  end

  # The sibling of test_a_test_beside_its_source_leaves_through_the_test_list.
  def test_a_test_beside_its_source_leaves_through_a_test_folder_list_under_test_command
    with_calc_gem("lib", "lib/calc_test.rb") do |proj|
      with_folder_runner do |command|
        files, err = json_sources("run", "lib", "--test", "lib", "--test-command", command, chdir: proj)
        assert_equal ["lib/calc.rb"], files
        assert_includes err, "left out 1 file, such as lib/calc_test.rb"
      end
    end
  end

  # --test lib names no folder: a test folder inside lib is not a test folder.
  def test_a_source_in_a_test_folder_inside_lib_stays_when_the_list_names_lib
    with_calc_gem("lib", "lib/calc_test.rb") do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib/foo/test"))
      File.write(File.join(proj, "lib/foo/test/runner.rb"), "class Runner\n  def sum(a, b) = a + b\nend\n")
      File.write(File.join(proj, "lib/foo/test/test_app.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "runner"
        class AppTest < Minitest::Test
          def test_sum = assert_equal(5, Runner.new.sum(2, 3))
        end
      RUBY
      # The verdicts can differ between the modes: this test is about the source list.
      sources = lambda do |*extra|
        out, err, status = mutineer("run", "lib", "--test", "lib", *extra, "--format", "json",
                                    "--operators", "arithmetic", chdir: proj)
        assert_equal 0, status.exitstatus, err
        JSON.parse(out)["per_source"].map { |row| row["file"] }
      end
      in_process = sources.call
      with_folder_runner { |command| assert_equal in_process, sources.call("--test-command", command) }
      assert_includes in_process, "lib/foo/test/runner.rb"
    end
  end

  def test_a_typed_tests_folder_keeps_its_helper
    with_tests_folder_project do |proj|
      out, err, status = mutineer("run", "lib", "tests", "--test", "tests/calc_test.rb", "--format", "json",
                                  "--operators", "arithmetic", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal %w[lib/calc.rb tests/test_helper.rb], JSON.parse(out)["per_source"].map { |row| row["file"] }.sort
      assert_includes err, "left out 1 file, such as tests/calc_test.rb"
    end
  end

  def test_a_missing_test_path_outside_the_root_is_still_a_usage_error
    with_tests_folder_project do |proj|
      _, err, status = mutineer("run", "lib", "--test", "../nope/test/a_test.rb", chdir: proj)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "no such file"
    end
  end

  # --- #599 a loaded project file that requires minitest/autorun ------------

  # A gem whose test/test_helper.rb requires minitest/autorun and holds code.
  def with_autorun_helper_project(&)
    with_calc_gem("lib", "test/calc_test.rb") do |proj|
      File.write(File.join(proj, "test/test_helper.rb"),
                 "require \"minitest/autorun\"\nmodule Support\n  def self.two = 1 + 1\nend\n")
      yield proj
    end
  end

  def assert_one_json_document(out, err, status)
    assert_equal 0, status.exitstatus, err
    JSON.parse(out)
    refute_includes out, "Run options"
  end

  def test_a_typed_helper_that_requires_autorun_keeps_stdout_one_json_document
    skip "needs bundle exec" unless ENV["BUNDLE_GEMFILE"]
    with_autorun_helper_project do |proj|
      assert_one_json_document(*mutineer("run", "lib/calc.rb", "test/test_helper.rb", "--test", "test/calc_test.rb",
                                         "--format", "json", "--operators", "arithmetic", chdir: proj))
    end
  end

  def test_a_require_file_that_requires_autorun_keeps_stdout_one_json_document
    skip "needs bundle exec" unless ENV["BUNDLE_GEMFILE"]
    with_autorun_helper_project do |proj|
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - test/test_helper.rb\n")
      assert_one_json_document(*mutineer("run", "lib/calc.rb", "--test", "test/calc_test.rb",
                                         "--format", "json", "--operators", "arithmetic", chdir: proj))
    end
  end

  def test_a_boot_file_that_requires_autorun_keeps_stdout_one_json_document
    skip "needs bundle exec" unless ENV["BUNDLE_GEMFILE"]
    with_autorun_helper_project do |proj|
      assert_one_json_document(*mutineer("run", "lib", "--boot", "test/test_helper.rb", "--test", "test/calc_test.rb",
                                         "--format", "json", "--operators", "arithmetic", chdir: proj))
    end
  end

  # With no Bundler the guard must not load Minitest: a later bundler/setup
  # could then reject the version it picked. The tool process prints nil; a
  # child that loads the file later prints "constant", so that is not refuted.
  def test_the_autorun_guard_loads_no_minitest_in_a_run_without_bundler
    skip "needs Bundler" unless defined?(::Bundler)
    with_autorun_helper_project do |proj|
      File.write(File.join(proj, "probe.rb"), "warn \"minitest-loaded=\#{defined?(::Minitest).inspect}\"\n")
      File.write(File.join(proj, ".mutineer.yml"), "require:\n  - probe.rb\n")
      _, err, status = Bundler.with_unbundled_env do
        mutineer("run", "lib/calc.rb", "--test", "test/calc_test.rb", "--format", "json", "--operators", "arithmetic",
                 chdir: proj)
      end
      assert_equal 0, status.exitstatus, err
      assert_includes err, "minitest-loaded=nil"
    end
  end
end
