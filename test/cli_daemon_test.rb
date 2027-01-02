# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "minitest/mock"
require "mutineer/config"
require "mutineer/cli"

# #26/#27 Phase 2 (U8): the --daemon opt-in flag + its usage guards. Drives the real
# binary so flag parsing + validation exit codes are exercised end to end; the two
# usage errors fire during validation, before any daemon boots, so this stays in the
# Rails-free suite (no fixture app bundle needed).
class CliDaemonTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  BIN  = File.join(ROOT, "bin", "mutineer")

  def mutineer(*args)
    Open3.capture3(RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN, *args, chdir: Dir.tmpdir)
  end

  # KTD-10: --daemon and --test-command are two backends; combining them is a usage
  # error (exit 2), never a silent pick.
  def test_daemon_with_test_command_is_a_usage_error
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--test-command", "run %{files}")
    assert_equal 2, status.exitstatus
    assert_includes err, "choose one backend"
  end

  # The daemon must boot an app; --daemon with neither --rails nor --boot is a usage
  # error (exit 2).
  def test_daemon_without_rails_or_boot_is_a_usage_error
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--daemon")
    assert_equal 2, status.exitstatus
    assert_includes err, "needs an app to boot"
  end

  # --daemon --rails clears the daemon usage checks; the run still fails later (the
  # fixture app isn't present in the tmp dir), but NOT with a daemon usage error —
  # proving the guard accepts the valid combo rather than rejecting it.
  def test_daemon_with_rails_passes_daemon_validation
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails")
    refute_includes err, "needs an app to boot"
    refute_includes err, "choose one backend"
    refute_equal 0, status.exitstatus
  end

  def test_daemon_with_rspec_passes_daemon_validation
    _, err, status = mutineer("run", "x.rb", "--test", "t_spec.rb", "--daemon", "--rails",
                              "--framework", "rspec")
    assert_equal 2, status.exitstatus
    assert_includes err, "mutineer: no such file: x.rb", "the run stops at the path check, after the daemon checks"
  end

  # #745: RSpec alone runs in-process; a written --daemon keeps the daemon.
  def test_a_written_daemon_keeps_an_rspec_run_on_the_daemon
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      %w[a.rb a_spec.rb config/environment.rb].each { |f| File.write(File.join(dir, f), "") }
      paths = [{}, { daemon: true }].map do |written|
        config = Mutineer::Config.resolve({ sources: ["a.rb"], tests: ["a_spec.rb"], project_root: dir, rails: true,
                                            framework: "rspec", **written }, {})
        capture_io do
          Dir.chdir(dir) { Mutineer::CLI.stub(:execute, ->(_config) {}) { Mutineer::CLI.run(config) } }
        end
        [config.daemon, config.strategy]
      end
      assert_equal [[false, "redefine"], [true, "reload"]], paths
    end
  end

  # The same two paths when the spec and the framework come from pairing.
  def test_a_written_daemon_keeps_a_paired_rspec_run_on_the_daemon
    Dir.mktmpdir do |dir|
      %w[app/models/a.rb spec/models/a_spec.rb config/environment.rb].each do |f|
        FileUtils.mkdir_p(File.dirname(File.join(dir, f)))
        File.write(File.join(dir, f), "")
      end
      paths = [{}, { daemon: true }].map do |written|
        config = Mutineer::Config.resolve({ sources: ["app/models/a.rb"], project_root: dir, rails: true, **written }, {})
        capture_io do
          Dir.chdir(dir) { Mutineer::CLI.stub(:execute, ->(_config) {}) { Mutineer::CLI.run(config) } }
        end
        [config.framework, config.daemon, config.strategy]
      end
      assert_equal [["rspec", false, "redefine"], ["rspec", true, "reload"]], paths
    end
  end

  # #639: the daemon uses a written --timeout, but never less than 60 seconds.
  def test_daemon_warns_when_the_timeout_is_below_its_floor
    _, err, = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--timeout", "10",
                       "--capture-timeout", "300")
    assert_includes err, "--timeout is 10, but the daemon uses at least 60 seconds for each mutant. " \
                         "Set 60 or more, or remove it."
    refute_includes err, "--capture-timeout has no effect", "the daemon's coverage capture reads it"
  end

  def test_daemon_does_not_warn_for_a_timeout_of_60_or_more
    %w[60 90].each do |seconds|
      _, err, = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--timeout", seconds)
      assert_includes err, "no such file: x.rb", "the run got past the daemon checks"
      refute_includes err, "--timeout"
    end
  end

  # The default daemon: the warning names only what the user wrote.
  def test_daemon_warns_for_a_low_timeout_in_the_config_file
    err = stderr_with_config_file("timeout: 10")
    assert_match(/timeout in \.mutineer\.yml is 10, but the daemon uses at least 60 seconds/, err)
    refute_includes err, "--daemon"
    refute_includes err, "--timeout"
  end

  # A dry run runs no mutant, so the floor does not matter.
  def test_dry_daemon_run_prints_no_floor_warning
    _, err, = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--dry-run", "--timeout", "10")
    assert_includes err, "no such file: x.rb", "the run got past the daemon checks"
    refute_includes err, "the daemon uses at least"
  end

  # A capture-only run runs no mutant either.
  def test_capture_only_daemon_run_prints_no_floor_warning
    _, err, = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--capture-only", "--timeout", "10")
    assert_includes err, "--timeout has no effect with --capture-only"
    refute_includes err, "the daemon uses at least"

    err = stderr_with_config_file("timeout: 10", "--capture-only")
    assert_includes err, "no such file: x.rb", "the run got past the daemon checks"
    refute_includes err, "the daemon uses at least"
  end

  # The default daemon gives way to --coverage-from. A daemon that the user wrote does not.
  def test_coverage_from_with_a_written_daemon_warns_and_does_not_stop
    flag = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--coverage-from", "c.json")[1]
    key = stderr_with_config_file("daemon: true", "--coverage-from", "c.json")
    [flag, key].each do |err|
      assert_includes err, "--coverage-from has no effect with --daemon"
      refute_includes err, "cannot be combined"
      assert_includes err, "no such file: x.rb", "the run got past the daemon checks"
    end
  end

  # @return [String] the stderr of a default --rails run with `yaml` as its config file.
  def stderr_with_config_file(yaml, *flags)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, ".mutineer.yml"), "#{yaml}\n")
      _, err, = Open3.capture3(RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN, "run", "x.rb", "--test", "t.rb",
                               "--rails", *flags, chdir: dir)
      err
    end
  end

  def test_daemon_forces_reload_when_redefine_requested
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails",
                              "--strategy", "redefine")
    assert_includes err, "forcing reload"
    refute_includes err, "supports only --framework"
    # Still fails later (no real app in tmpdir), not as a strategy usage hard-exit.
    refute_equal 0, status.exitstatus
  end

  # --daemon is settable in .mutineer.yml (KNOWN_KEYS) with boolean coercion.
  def test_daemon_is_a_known_config_key_with_boolean_coercion
    assert_includes Mutineer::KNOWN_KEYS, "daemon"
    assert_equal true,  Mutineer::Config.parse(:daemon, true, file: "f")
    assert_equal true,  Mutineer::Config.parse(:daemon, "true", file: "f")
    assert_equal false, Mutineer::Config.parse(:daemon, false, file: "f")
  end

  # `shared_databases` naming the primary database is found only after the app
  # boots. The daemon backend raises ConfigError then, and the CLI must report
  # it as a usage error (exit 2), not a backtrace.
  def test_a_config_error_during_the_run_is_a_usage_error
    config = Mutineer::Config.new(sources: ["x.rb"], tests: [], project_root: Dir.tmpdir, framework: "minitest")
    status = nil
    _out, err = capture_io do
      Mutineer::CLI.stub(:validate!, nil) do
        Mutineer::CLI.stub(:execute, ->(_) { raise Mutineer::ConfigError, "shared_databases lists primary" }) do
          status = assert_raises(SystemExit) { Mutineer::CLI.run(config) }
        end
      end
    end

    assert_equal 2, status.status
    assert_includes err, "mutineer: shared_databases lists primary"
  end

  # --- 20-D2: the default daemon at the CLI ---

  def default_daemon_config(extra = {})
    Mutineer::Config.resolve({ rails: true, tests: ["test/order_test.rb"], jobs: 4 }.merge(extra), {})
  end

  # R13: an exit 3 of a default-daemon run names --no-daemon, except for a
  # held lock, whose message already says another run uses the database.
  def test_a_default_daemon_boot_failure_names_no_daemon
    hint = "the daemon is the default for a Minitest --rails run. Pass --no-daemon (or daemon: false) to run in-process."
    cases = [
      [default_daemon_config, Mutineer::DaemonBootError.new("daemon failed to boot"), true],
      [default_daemon_config, Mutineer::RunLockHeld.new("another Mutineer run is using db"), false],
      [default_daemon_config(daemon: true), Mutineer::DaemonBootError.new("daemon failed to boot"), false]
    ]
    cases.each do |config, error, named|
      config.sources = ["app/models/order.rb"]
      err = nil
      Mutineer::CLI.stub(:validate!, nil) do
        Mutineer::CLI.stub(:execute, ->(_config) { raise error }) do
          _out, err = capture_io do
            status = assert_raises(SystemExit) { Mutineer::CLI.run(config) }
            assert_equal 3, status.status
          end
        end
      end
      assert_equal named, err.include?(hint), "#{error.class} #{config.daemon_by_default?}: #{err}"
      assert_includes err, error.message
    end
  end

  # Runs CLI.run with the steps of `stubs` ({ validate!: callable or nil, ... })
  # replaced. Returns [exit status, stderr].
  def run_with_stubs(config, stubs)
    status = nil
    run = -> { status = assert_raises(SystemExit) { Mutineer::CLI.run(config) } }
    body = stubs.reduce(run) { |inner, (name, value)| -> { Mutineer::CLI.stub(name, value) { inner.call } } }
    _out, err = capture_io { body.call }
    [status.status, err]
  end

  # #631: for a system error the phase decides the exit code, not the message.
  def test_the_phase_decides_the_exit_code_of_a_system_error
    config = Mutineer::Config.new(sources: ["x.rb"], project_root: Dir.tmpdir)
    status, err = run_with_stubs(config, validate!: ->(_) { raise Errno::EACCES, "x.rb" })
    assert_equal 2, status
    assert_includes err, "mutineer: Permission denied - x.rb"
    refute_includes err, "the run stopped"

    status, err = run_with_stubs(config, validate!: nil, execute: ->(_) { raise Errno::ENOSPC })
    assert_equal 3, status
    assert_includes err, "the run stopped on a system error"

    config.dry_run = true
    status, err = run_with_stubs(config, validate!: nil, dry_run: ->(_) { raise Errno::ENOSPC })
    assert_equal 3, status
    assert_includes err, "the run stopped on a system error"
  end

  # It reaches the last-resort rescue of CLI.start, which exits 3.
  def test_an_argument_error_in_the_run_phase_is_not_a_usage_error
    Mutineer::CLI.stub(:validate!, nil) do
      Mutineer::CLI.stub(:execute, ->(_) { raise ArgumentError, "boom631" }) do
        status = nil
        _out, err = capture_io { status = assert_raises(SystemExit) { Mutineer::CLI.start(["run", "x.rb"]) } }
        assert_equal 3, status.status
        assert_includes err, "boom631"
      end
    end
  end

  # R13 for a system error: only a default-daemon run names --no-daemon.
  def test_a_system_error_of_a_default_daemon_run_names_no_daemon
    broken = ->(_) { raise Errno::EPIPE }
    [[{}, true], [{ daemon: true }, false], [{ dry_run: true }, false]].each do |extra, named|
      config = default_daemon_config(extra)
      config.sources = ["app/models/order.rb"]
      status, err = run_with_stubs(config, validate!: nil, execute: broken, dry_run: broken)
      assert_equal 3, status, extra.inspect
      assert_equal named, err.include?("Pass --no-daemon (or daemon: false) to run in-process."), "#{extra}: #{err}"
    end
  end

  # --matrix keeps a --rails run in-process, so its --capture-only run must
  # stay there too: a daemon map has another cache key, and the full run
  # would capture again. --matrix then has an effect, so no line says it is ignored.
  def test_capture_only_keeps_the_path_that_matrix_gives_the_full_run
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      %w[a.rb a_test.rb config/environment.rb].each { |f| File.write(File.join(dir, f), "") }
      paths, errs = [false, true].map do |capture_only|
        config = Mutineer::Config.resolve({ sources: ["a.rb"], tests: ["a_test.rb"], project_root: dir, rails: true,
                                            matrix: true, capture_only: capture_only }, {})
        _out, err = capture_io do
          Dir.chdir(dir) { Mutineer::CLI.stub(:execute, ->(_config) {}) { Mutineer::CLI.run(config) } }
        end
        [[config.daemon, config.strategy, config.jobs], err]
      end.transpose
      assert_equal [[false, "redefine", 1]] * 2, paths
      refute_includes errs.last, "has no effect with --capture-only"
    end
  end

  # A --test-command run neither reloads nor redefines, so the report names
  # no strategy and the baseline check stays quiet.
  def test_a_test_command_run_reports_no_strategy
    config = Mutineer::Config.new(test_command: "bin/rails test %{files}", strategy: "reload")
    assert_nil Mutineer::CLI.run_strategy(config)
    assert_equal "test_command", Mutineer::CLI.backend_name(config)
    baseline = Mutineer::Baseline.new("summary" => { "id_format" => 2, "strategy" => "redefine" })
    _out, err = capture_io { Mutineer::CLI.warn_baseline_strategy(baseline, config) }
    assert_empty err
  end

  # R17: a baseline from the other strategy can show a survivor that the
  # path made. A baseline with no recorded strategy (1.x) prints nothing.
  def test_a_baseline_from_another_strategy_warns
    config = default_daemon_config
    text = "the baseline was recorded with redefine and this run uses reload"
    { "redefine" => true, "reload" => false, nil => false }.each do |stored, warns|
      summary = { "id_format" => 2 }
      summary["strategy"] = stored if stored
      baseline = Mutineer::Baseline.new("summary" => summary)
      stored ? assert_equal(stored, baseline.strategy) : assert_nil(baseline.strategy)
      _out, err = capture_io { Mutineer::CLI.warn_baseline_strategy(baseline, config) }
      assert_equal warns, err.include?(text), stored.inspect
    end
  end

  def test_full_reload_with_the_daemon_is_kept
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--strategy", "full_reload")
    refute_includes err, "forcing reload"
    assert_equal 2, status.exitstatus
    assert_includes err, "mutineer: no such file: x.rb, t.rb"
  end

  def test_full_reload_without_the_daemon_exits_2
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--rails", "--no-daemon", "--strategy", "full_reload")
    assert_equal 2, status.exitstatus
    assert_equal 1, err.scan("mutineer:").size, err
    assert_includes err, "--strategy full_reload needs --daemon"
  end

  def test_full_reload_with_test_command_exits_2
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--strategy", "full_reload",
                              "--test-command", "ruby %{files}")
    assert_equal 2, status.exitstatus
    assert_includes err, "--test-command cannot be combined with --strategy full_reload"
  end

  def test_a_dry_run_checks_full_reload
    _, err, status = mutineer("run", "x.rb", "--strategy", "full_reload", "--no-daemon", "--dry-run")
    assert_equal 2, status.exitstatus
    assert_includes err, "--strategy full_reload needs --daemon"
  end

  # A dry run with --rails --strategy full_reload must keep the default daemon
  # path so the check matches a real run (phase-3 cubic). Fake paths still fail
  # later; the full_reload usage error must not fire.
  def test_a_rails_dry_run_with_full_reload_keeps_the_default_daemon
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--rails", "--strategy", "full_reload",
                              "--dry-run")
    assert_equal 2, status.exitstatus, err
    assert_includes err, "mutineer: no such file: x.rb, t.rb"
    refute_includes err, "--strategy full_reload needs --daemon"
  end

  # RSpec turns the daemon off before the full_reload check; name the framework,
  # not a missing --daemon that cannot fix the run.
  def test_full_reload_with_rspec_names_the_framework
    _, err, status = mutineer("run", "x.rb", "--test", "t_spec.rb", "--rails", "--strategy", "full_reload",
                              "--framework", "rspec")
    assert_equal 2, status.exitstatus, err
    assert_includes err, "--strategy full_reload supports only --framework minitest"
    refute_includes err, "--strategy full_reload needs --daemon"
  end

  # A dry run without --test must still detect a conventional *_spec.rb pair and
  # refuse full_reload the same way a real run does (Devin on #689).
  def test_a_full_reload_dry_run_detects_convention_rspec
    Dir.mktmpdir("mutineer-full-reload-dry-rspec") do |dir|
      FileUtils.mkdir_p(File.join(dir, "app/models"))
      FileUtils.mkdir_p(File.join(dir, "spec/models"))
      File.write(File.join(dir, "app/models/order.rb"), "class Order; def n; 1; end; end\n")
      File.write(File.join(dir, "spec/models/order_spec.rb"),
                 "RSpec.describe(Order) { it('n') { expect(1).to eq(1) } }\n")
      _, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN,
        "run", "app/models/order.rb", "--rails", "--strategy", "full_reload", "--dry-run",
        chdir: dir
      )
      assert_equal 2, status.exitstatus, err
      assert_includes err, "--strategy full_reload supports only --framework minitest"
      refute_includes err, "--strategy full_reload needs --daemon"
    end
  end

  def test_full_reload_without_the_daemon_and_with_a_macro_operator_gives_the_20_g_message
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--no-daemon", "--strategy", "full_reload",
                              "--operators", "macro_removal")
    assert_equal 2, status.exitstatus, err
    assert_equal 1, err.scan("mutineer:").size, err
    assert_includes err, "--strategy full_reload needs --daemon"
    refute_includes err, "macro_removal and macro_option_removal need"
  end

  def test_test_command_with_full_reload_and_a_macro_operator_gives_the_20_g_message
    _, err, status = mutineer("run", "x.rb", "--test", "t.rb", "--strategy", "full_reload",
                              "--operators", "macro_option_removal", "--test-command", "ruby %{files}")
    assert_equal 2, status.exitstatus, err
    assert_includes err, "--test-command cannot be combined with --strategy full_reload"
  end

  def test_full_reload_with_rspec_keeps_the_daemon_rejection
    _, err, status = mutineer("run", "x.rb", "--test", "t_spec.rb", "--daemon", "--rails",
                              "--framework", "rspec", "--strategy", "full_reload")
    assert_equal 2, status.exitstatus
    assert_includes err, "supports only --framework minitest"
  end
end
