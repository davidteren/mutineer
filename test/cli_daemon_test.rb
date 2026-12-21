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

  def test_daemon_with_rspec_is_a_usage_error
    _, err, status = mutineer("run", "x.rb", "--test", "t_spec.rb", "--daemon", "--rails",
                              "--framework", "rspec")
    assert_equal 2, status.exitstatus
    assert_includes err, "supports only --framework minitest"
  end

  # Framework re-detect after autopair: auto-inferred *_spec.rb tests must not
  # bypass the daemon RSpec guard when the user never passed --framework.
  def test_daemon_rejects_auto_detected_rspec_after_autopair
    require "fileutils"
    Dir.mktmpdir("mutineer-rspec-auto") do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "spec"))
      File.write(File.join(dir, "lib", "widget.rb"), "class Widget; def x; 1; end; end\n")
      File.write(File.join(dir, "spec", "widget_spec.rb"),
                 "RSpec.describe(Widget) { it('x') { expect(1).to eq(1) } }\n")
      _, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN,
        "run", "lib/widget.rb", "--daemon", "--boot", "lib/widget.rb",
        chdir: dir
      )
      assert_equal 2, status.exitstatus, err
      assert_includes err, "supports only --framework minitest"
    end
  end

  # PR #183 review: the daemon never reads the in-process time limits, so a
  # value the user set says it is ignored instead of doing nothing silently.
  def test_daemon_warns_that_timeout_flags_have_no_effect
    _, err, = mutineer("run", "x.rb", "--test", "t.rb", "--daemon", "--rails", "--timeout", "30",
                       "--capture-timeout", "300")
    assert_includes err, "--timeout has no effect with --daemon (it applies to in-process runs only); ignoring it."
    refute_includes err, "--capture-timeout has no effect", "the daemon's coverage capture reads it"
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

  # #380: a spec directory is expanded before the daemon check, so the RSpec
  # rejection fires. The check exits before a daemon starts.
  def test_daemon_rejects_a_spec_directory_before_startup
    Dir.mktmpdir("mutineer-daemon-spec") do |proj|
      FileUtils.mkdir_p(File.join(proj, "lib"))
      FileUtils.mkdir_p(File.join(proj, "spec"))
      File.write(File.join(proj, "lib", "calc.rb"), "class Calc; def n(a); a + 1; end; end\n")
      File.write(File.join(proj, "spec", "calc_spec.rb"), "RSpec.describe(Calc) { it('ok') { } }\n")
      out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(ROOT, 'lib')}", BIN,
        "run", "lib/calc.rb", "--rails", "--daemon", "--test", "spec", chdir: proj
      )
      assert_equal 2, status.exitstatus, err
      assert_includes err, "--daemon supports only --framework minitest"
      assert_empty out
    end
  end
end
