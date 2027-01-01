# frozen_string_literal: true

require_relative "test_helper"
require "stringio"
require "tmpdir"

class IsolationTest < Minitest::Test
  # #774: Ctrl-C reaches a pool worker from the terminal and again as the pool's
  # SIGTERM. The second signal must not stop the kill, and must not be lost.
  def test_kill_child_finishes_when_a_signal_lands_in_it
    pid = fork do
      Process.setpgid(0, 0)
      sleep 60
    end
    kill = Process.method(:kill)
    main = Thread.current
    interrupted = lambda do |*args|
      main.raise(Interrupt)
      sleep 0.1 # let it land before the kill
      kill.call(*args)
    end
    Process.stub(:kill, interrupted) do
      assert_raises(Interrupt) do
        Mutineer::Isolation.uninterrupted { Mutineer::Isolation.kill_child(pid) }
      end
    end
    assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
  ensure
    # Already stopped and reaped when the test passes.
    Mutineer::Isolation.kill_child(pid) if pid
  end

  def test_exit_zero_is_survived
    assert_predicate Mutineer::Isolation.run { 0 }, :survived?
  end

  def test_exit_one_is_killed
    assert_predicate Mutineer::Isolation.run { 1 }, :killed?
  end

  def test_exit_two_is_error
    assert_predicate Mutineer::Isolation.run { 2 }, :error?
  end

  def test_explicit_exit_is_honoured
    assert_predicate(Mutineer::Isolation.run { exit 1 }, :killed?)
  end

  def test_unhandled_exception_is_error
    # Child writes the cause to stderr then exits 2; silence it here.
    capture_subprocess_io do
      assert_predicate(Mutineer::Isolation.run { raise "boom" }, :error?)
    end
  end

  # #388: the cause reaches `details`, not only stderr.
  def test_unhandled_exception_names_its_cause
    result = nil
    capture_subprocess_io do
      result = Mutineer::Isolation.run { raise ArgumentError, "enum declared twice" }
    end

    assert_equal "ArgumentError: enum declared twice", result.details
  end

  def test_exit_two_without_a_cause_keeps_its_details
    assert_equal "child exited with status 2", Mutineer::Isolation.run { 2 }.details
  end

  # --- stdout silencing at the fork boundary ------------------------------
  # The test runners do not silence output; Isolation.run does it once, right
  # after fork. These cases replace the runner-level silencing tests.

  NOISY_MINITEST = File.expand_path("fixtures/noisy_minitest_test.rb", __dir__)

  def test_child_stdout_is_silenced
    out, = capture_subprocess_io do
      Mutineer::Isolation.run do
        puts "RUBY-LEVEL"
        STDOUT.write("FD-LEVEL\n")
        system("echo SUBPROCESS")
        0
      end
    end
    assert_empty out
  end

  def test_minitest_output_is_silenced
    result = nil
    out, = capture_subprocess_io do
      result = Mutineer::Isolation.run { Mutineer::TestRunners::Minitest.run([NOISY_MINITEST]) }
    end
    assert_predicate result, :survived?
    assert_empty out, "test output should be silenced"
  end

  # #248: the parent suspends Coverage after the map (#228). A test helper that
  # starts Coverage when it is off, as SimpleCov does, must not raise in the
  # mutant child. A child that starts nothing keeps Coverage suspended, so it
  # does not pay to stop it. The outer fork keeps the suspend out of this process.
  def test_a_helper_can_start_coverage_in_a_child_of_a_suspended_parent
    require "coverage"
    outer = Mutineer::Isolation.run do
      Coverage.start(lines: true) if Coverage.state == :idle
      Coverage.resume if Coverage.state == :suspended
      Coverage.suspend
      untouched = Mutineer::Isolation.run { Coverage.state == :suspended ? 0 : 1 }
      # SimpleCov passes its options as a positional hash.
      started = Mutineer::Isolation.run do
        Coverage.start({ lines: true }) unless Coverage.running?
        Coverage.running? ? 0 : 1
      end
      set_up = Mutineer::Isolation.run do
        Coverage.setup(lines: true)
        Coverage.resume
        Coverage.running? ? 0 : 1
      end
      parent_still_suspended = Coverage.state == :suspended
      [untouched, started, set_up].all?(&:survived?) && parent_still_suspended ? 0 : 1
    end
    assert_predicate outer, :survived?
  end

  # The parent may hold a StringIO in $stdout (here: capture_io). The child must
  # still give the test a real IO, or `$stdout.reopen` raises TypeError.
  def test_child_stdout_is_a_real_io_when_parent_stdout_is_a_stringio
    result = nil
    capture_io do
      result = Mutineer::Isolation.run do
        $stdout.reopen(File::NULL)
        $stdout.equal?(STDOUT) ? 0 : 1
      end
    end
    assert_predicate result, :survived?
  end

  # Nothing in the parent changes: its stdout still reaches fd 1 after the run.
  def test_parent_stdout_is_untouched
    out, = capture_subprocess_io do
      Mutineer::Isolation.run { puts "CHILD"; 0 }
      $stdout.puts "AFTER-RUN"
    end
    assert_equal "AFTER-RUN\n", out
  end

  # Stderr stays open in the child.
  def test_child_stderr_passes_through
    _, err = capture_subprocess_io { Mutineer::Isolation.run { STDERR.puts "CHILD-ERR"; 0 } }
    assert_includes err, "CHILD-ERR"
  end

  # The child's own diagnostic goes to fd 2, also when the block left $stderr
  # (and $stdout) as a StringIO.
  def test_error_diagnostic_reaches_stderr_after_block_swaps_streams
    result = nil
    _, err = capture_subprocess_io do
      result = Mutineer::Isolation.run do
        $stdout = StringIO.new
        $stderr = StringIO.new
        raise "boom"
      end
    end
    assert_predicate result, :error?
    assert_includes err, "[mutineer-child] RuntimeError: boom"
  end

  def test_runaway_child_times_out
    result = Mutineer::Isolation.run(timeout: 1) { sleep 30 }
    assert_predicate result, :timeout?
  end

  def test_drain_reads_again_after_a_signal
    rd, wr = IO.pipe
    wr.write("payload")
    wr.close
    buffer = +""
    refute Mutineer::Isolation.drain(interrupt_first_read(rd), buffer), "end of file"
    assert_equal "payload", buffer
  ensure
    rd&.close
  end

  # #784: a SIGKILL to the parent runs no cleanup there, so the child's own
  # watchdog must end its process group: the test and what the test started.
  def test_child_group_dies_when_the_parent_is_killed
    rd, wr = IO.pipe
    parent = fork do
      rd.close
      Mutineer::Isolation.run(timeout: 60) do
        helper = Process.spawn("sleep", "60")
        wr.puts("#{Process.pid} #{helper}")
        sleep
      end
    end
    wr.close
    group = rd.gets.split.map(&:to_i)
    Process.kill(:KILL, parent)
    Process.wait(parent)
    gone = 50.times.any? do
      sleep 0.1
      group.none? { |pid| process_alive?(pid) }
    end
    assert gone, "processes #{group} outlived the killed parent"
  ensure
    group&.each { |pid| Process.kill(:KILL, pid) rescue nil } # rubocop:disable Style/RescueModifier
    rd&.close
  end

  # Signal death (SIGSEGV/SIGKILL from the child itself, not our timeout) decodes
  # to error, NOT timeout — timeout is a parent-side deadline fact, not signaled?.
  def test_signal_death_is_error_not_timeout
    result = Mutineer::Isolation.run { Process.kill("KILL", Process.pid) }
    assert_predicate result, :error?
  end

  # #5: a compact namespace element "A::B" stays ONE wrapper `class A::B`
  # (nesting [A::B]) — not split into `module A; class B` (nesting [A::B, A]),
  # which would resolve an A-only constant under redefine but not reload.
  def test_nesting_keywords_keeps_compact_path_as_single_wrapper
    Object.const_set(:CmpKW, Module.new) unless Object.const_defined?(:CmpKW)
    CmpKW.const_set(:Leaf, Class.new) unless CmpKW.const_defined?(:Leaf)
    assert_equal [["class", "CmpKW::Leaf"]], Mutineer::Isolation.nesting_keywords(["CmpKW::Leaf"])
  end

  def test_nesting_keywords_mixed_simple_and_compact
    Object.const_set(:OuterNS, Module.new) unless Object.const_defined?(:OuterNS)
    OuterNS.const_set(:Mid, Module.new) unless OuterNS.const_defined?(:Mid)
    OuterNS::Mid.const_set(:Deep, Class.new) unless OuterNS::Mid.const_defined?(:Deep, false)
    assert_equal [["module", "OuterNS"], ["class", "Mid::Deep"]],
                 Mutineer::Isolation.nesting_keywords(["OuterNS", "Mid::Deep"])
  end

  # Checks only the child each run started: a child another test left behind
  # is not a fault in Isolation.
  def test_no_zombies_left_behind
    [false, true].each do |hang|
      IO.pipe do |rd, wr|
        result = Mutineer::Isolation.run(timeout: hang ? 2 : 10) do
          wr.syswrite("#{Process.pid}\n")
          sleep if hang
          0
        end
        wr.close
        # One line, not up to EOF: a child left alive holds the pipe open.
        pid = Integer(rd.gets)

        assert_predicate result, hang ? :timeout? : :survived?
        # An unreaped child is still ours, so waitpid would find it.
        assert_raises(Errno::ECHILD, "child left after #{hang ? 'a timeout' : 'a normal end'}") do
          Process.waitpid(pid, Process::WNOHANG)
        end
      end
    end
  end

  def test_apply_whole_file_loads_by_absolute_path
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) { Dir.mkdir("lib"); Mutineer::Isolation.apply_whole_file("$loaded_from = __FILE__\n", "lib/x.rb") }
      assert_equal File.join(File.realpath(dir), "lib"), File.dirname($loaded_from)
      # Hidden, so Zeitwerk never lists it as a constant file (#253).
      assert_match(/\A\.mutineer_mutant/, File.basename($loaded_from))
    end
  end

  # #364: each mutant load assigns the file's constants again. Ruby's
  # "already initialized constant" warning must not print, and the warning
  # level must be back before the tests run.
  def test_apply_whole_file_does_not_warn_about_reassigned_constants
    Dir.mktmpdir do |dir|
      code = "module Isolation364; LIMIT = 10; end\n"
      source = File.join(dir, "x.rb")
      verbose = $VERBOSE
      $VERBOSE = false
      _, err = capture_io { 2.times { Mutineer::Isolation.apply_whole_file(code, source) } }
      assert_equal false, $VERBOSE
      refute_match(/already initialized constant|previous definition/, err)
    ensure
      $VERBOSE = verbose
    end
  end

  # #295: another run's sweep can run while this mutant loads. The file is
  # locked and named for a live pid, so the sweep leaves it in place.
  def test_a_sweep_during_load_keeps_the_mutant_file
    Dir.mktmpdir do |dir|
      code = <<~RUBY
        $kept = Mutineer::JobPlan.sweep_orphans([File.dirname(__FILE__)]).include?(__FILE__) && File.exist?(__FILE__)
        $locked = File.open(__FILE__) { |f| f.flock(File::LOCK_EX | File::LOCK_NB) == false }
      RUBY
      Mutineer::Isolation.apply_whole_file(code, File.join(dir, "x.rb"))
      assert $kept, "the sweep must not delete a file that is loading"
      assert $locked, "the file is locked while it loads"
    end
  end

  # --- the --matrix channel ------------------------------------------------
  # With channel: true the block gets a pipe for KillChannel lines, and the
  # Result carries them as Kills. The verdict is the one a run without
  # --matrix gives; the row is complete only with `start`, `end`, no lost line,
  # and kills that agree with the verdict.

  KC = Mutineer::KillChannel
  T_A = ["/p/t_test.rb", "T#test_a", "T#test_a"].freeze
  T_B = ["/p/t_test.rb", "T#test_b", "T#test_b"].freeze

  def send_kill(io, name) = KC.write(io, KC::KILL, "/p/t_test.rb", name)
  def send_pass(io, name) = KC.write(io, KC::PASS, "/p/t_test.rb", name)
  def send_start(io) = KC.write_start(io)
  def send_parallel(io) = KC.write_parallel(io)
  def send_cleanup(io) = KC.write_cleanup(io)
  def send_end(io) = KC.write_end(io)
  def send_skip(io) = KC.write_skip(io)
  def send_unskip(io) = KC.write_unskip(io)

  def test_without_a_channel_the_block_gets_nil_and_the_result_no_row
    result = Mutineer::Isolation.run { |channel| channel.nil? ? 0 : 1 }
    assert_predicate result, :survived?
    assert_nil result.kills
  end

  def test_a_full_report_makes_a_complete_row
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_pass(io, "T#test_b")
      send_end(io)
      1
    end
    assert_predicate result, :killed?
    assert_equal [T_A], result.kills.killed_by
    assert_equal [T_A, T_B], result.kills.ran
    assert result.kills.complete
  end

  def test_a_full_survivor_report_is_complete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_pass(io, "T#test_a")
      send_end(io)
      0
    end
    assert_predicate result, :survived?
    assert result.kills.complete
  end

  # Without `end` nothing shows the suite finished: a pass then exit 0 is a
  # survivor, but its row cannot claim every test ran.
  def test_a_row_without_end_is_incomplete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_pass(io, "T#test_a")
      0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  # A recorder that never armed sends no `start`, so its row lists no tests
  # and must not read as a complete survivor.
  def test_a_row_without_start_is_incomplete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_end(io)
      0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  def test_a_lost_line_makes_the_row_incomplete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      io.write("not json\n")
      send_end(io)
      0
    end
    refute result.kills.complete
  end

  # The parent reads while it waits; a child with more to say than a pipe
  # buffer would otherwise block on write and be scored a timeout.
  def test_more_than_a_pipe_buffer_of_lines_does_not_stall_the_child
    result = Mutineer::Isolation.run(timeout: 5, channel: true) do |io|
      send_start(io)
      5_000.times { |i| send_kill(io, "T#test_#{i.to_s.rjust(40, "0")}") }
      send_end(io)
      1
    end
    assert_predicate result, :killed?
    assert_equal 5_000, result.kills.killed_by.size
    assert result.kills.complete
  end

  # The run without --matrix skips every later test after the first failure,
  # so an end inside a later test (a skip region) makes the mutant killed.
  def test_a_timeout_after_a_kill_is_killed_and_incomplete
    result = Mutineer::Isolation.run(timeout: 1, channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      sleep 30
    end
    assert_predicate result, :killed?
    assert_equal [T_A], result.kills.killed_by
    refute result.kills.complete
  end

  def test_an_exit_zero_after_a_kill_is_killed_and_incomplete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      exit 0
    end
    assert_predicate result, :killed?
    refute result.kills.complete
  end

  # #191 review: the code around the failing test (the rest of its Minitest
  # class wrapper, its RSpec group's after(:all) hooks) runs without --matrix
  # too, so an end there, outside every skip region, keeps the exit status.
  def test_an_exit_zero_after_a_kill_outside_a_skip_region_keeps_the_exit_status
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      send_pass(io, "T#test_b")
      send_unskip(io)
      exit 0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  def test_an_error_after_a_kill_outside_a_skip_region_keeps_the_error
    capture_subprocess_io do
      result = Mutineer::Isolation.run(channel: true) do |io|
        send_start(io)
        send_kill(io, "T#test_a")
        raise "boom"
      end
      assert_predicate result, :error?
    end
  end

  # Skip regions nest (a later class, then a test in it); one still open is enough.
  def test_an_exit_in_a_nested_skip_region_is_killed
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      send_skip(io)
      send_pass(io, "U#test_b")
      send_unskip(io)
      exit 0
    end
    assert_predicate result, :killed?
  end

  # An unskip without a skip is out of order: the stream is invalid, so it
  # promotes nothing and names no test.
  def test_an_unskip_without_a_skip_is_invalid
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_unskip(io)
      send_skip(io)
      exit 0
    end
    assert_predicate result, :survived?
    assert_empty result.kills.killed_by
    assert_empty result.kills.ran
  end

  def test_a_crash_after_a_kill_is_killed_and_incomplete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      Process.kill(:KILL, Process.pid)
    end
    assert_predicate result, :killed?
    refute result.kills.complete
  end

  def test_an_error_after_a_kill_is_killed_and_incomplete
    capture_subprocess_io do
      result = Mutineer::Isolation.run(channel: true) do |io|
        send_start(io)
        send_kill(io, "T#test_a")
        send_skip(io)
        raise "boom"
      end
      assert_predicate result, :killed?
      refute result.kills.complete
    end
  end

  # Under parallelize_me! the stop cannot skip queued tests, so a run without
  # --matrix still reaches the timeout; the matrix keeps that verdict.
  def test_a_kill_in_the_parallel_phase_keeps_its_timeout
    result = Mutineer::Isolation.run(timeout: 1, channel: true) do |io|
      send_start(io)
      send_parallel(io)
      send_kill(io, "T#test_a")
      sleep 30
    end
    assert_predicate result, :timeout?
    assert_equal [T_A], result.kills.killed_by
    refute result.kills.complete
  end

  # Kills without a `start` did not come from the armed recorder.
  def test_kills_without_start_are_not_promoted
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_kill(io, "T#test_a")
      0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  def test_a_timeout_without_a_kill_stays_a_timeout
    result = Mutineer::Isolation.run(timeout: 1, channel: true) do |io|
      send_start(io)
      send_pass(io, "T#test_a")
      sleep 30
    end
    assert_predicate result, :timeout?
    assert_equal [T_A], result.kills.ran
    refute result.kills.complete
  end

  def test_a_kill_with_no_named_test_is_incomplete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_end(io)
      1
    end
    assert_predicate result, :killed?
    assert_empty result.kills.killed_by
    refute result.kills.complete
  end

  # --- an envelope out of order ---------------------------------------------
  # `start` first, once; `end` last, once. Anything else is a stream the
  # recorder did not write, so it never promotes a verdict or completes a row.

  def raw(io, *lines) = lines.each { |fields| io.write("#{JSON.generate(fields)}\n") }

  def test_an_end_before_a_kill_and_a_late_start_is_not_a_complete_killed_row
    result = Mutineer::Isolation.run(channel: true) do |io|
      raw(io, ["end"], ["kill", "/p/t_test.rb", "T#test_a", "T#test_a"], ["start"])
      0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  def test_a_second_start_is_not_promoted
    result = Mutineer::Isolation.run(channel: true) do |io|
      raw(io, ["start"], ["parallel"], ["start"], ["kill", "/p/t_test.rb", "T#test_a", "T#test_a"])
      0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  def test_a_second_end_is_not_complete
    result = Mutineer::Isolation.run(channel: true) do |io|
      raw(io, ["start"], ["pass", "/p/t_test.rb", "T#test_a", "T#test_a"], ["end"], ["end"])
      0
    end
    refute result.kills.complete
  end

  # A serial kill, then a parallel kill and an exit: the serial kill alone
  # decides, since the stop would have skipped the parallel tests.
  def test_a_serial_kill_before_the_parallel_phase_is_promoted
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      send_parallel(io)
      send_pass(io, "T#test_b")
      exit 0
    end
    assert_predicate result, :killed?
    refute result.kills.complete
  end

  # The suite's cleanup runs in a run without --matrix too: an exit there is
  # the verdict, and a failed example before it does not override it.
  def test_an_exit_in_cleanup_after_a_kill_keeps_the_exit_status
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_cleanup(io)
      exit 0
    end
    assert_predicate result, :survived?
    refute result.kills.complete
  end

  def test_an_exit_during_later_tests_after_a_kill_is_still_promoted
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_kill(io, "T#test_a")
      send_skip(io)
      send_pass(io, "T#test_b")
      exit 0
    end
    assert_predicate result, :killed?
  end

  def test_a_test_line_after_end_is_not_complete
    result = Mutineer::Isolation.run(channel: true) do |io|
      send_start(io)
      send_pass(io, "T#test_a")
      send_end(io)
      send_pass(io, "T#test_b")
      0
    end
    refute result.kills.complete
  end

  # #288: the child's diagnostic line can quote DATABASE_URL.
  def test_error_diagnostic_hides_the_database_password
    url = "postgres://u:s3cret@ho st/db"
    saved = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = url
    result = nil
    _, err = capture_subprocess_io do
      result = Mutineer::Isolation.run { raise "no connection: #{url}" }
    end

    assert_predicate result, :error?
    assert_includes err, "[mutineer-child] RuntimeError: no connection: postgres://u:[REDACTED]@ho st/db"
    refute_includes err, "s3cret"
    assert_equal "RuntimeError: no connection: postgres://u:[REDACTED]@ho st/db", result.details
  ensure
    ENV["DATABASE_URL"] = saved
  end

  # #392: a redefine snippet that Ruby cannot load raises the guard's own error
  # before `load`, so the fork scores `error` and runs no test.
  def test_apply_surgical_rejects_a_snippet_ruby_cannot_load
    source = "def mutineer_surgical_probe(a)\n  a + 1\nend\n"
    Dir.mktmpdir("mutineer-surgical") do |dir|
      path = File.join(dir, "probe.rb")
      File.write(path, source)
      subject = Mutineer::Project.discover([path]).first
      mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first.with(replacement: "(")
      error = assert_raises(RuntimeError) { Mutineer::Isolation.apply_surgical(mutation, subject, source) }
      assert_equal "surgical snippet failed to reparse", error.message

      # In the fork, the raise stops the block before the tests would run.
      marker = File.join(dir, "tests_ran")
      result = nil
      capture_subprocess_io do
        result = Mutineer::Isolation.run do
          Mutineer::Isolation.apply_surgical(mutation, subject, source)
          File.write(marker, "1")
          0
        end
      end
      assert_predicate result, :error?
      refute_path_exists marker
    end
  end

  # #742: writes a source file with a file-level run counter and yields its
  # path and its one subject. Each test runs the call in a fork.
  def with_ensure_source(body = "")
    Dir.mktmpdir("mutineer-742") do |dir|
      path = File.join(dir, "ensure_loaded_742.rb")
      File.write(path, "$ensure_742_runs = ($ensure_742_runs || 0) + 1\n" \
                       "module Ensure742\n  def self.value = 1\nend\n#{body}")
      yield path, Mutineer::Project.discover([path]).first
    end
  end

  def test_ensure_source_loaded_requires_a_file_that_is_not_loaded
    with_ensure_source do |path, subject|
      result = Mutineer::Isolation.run do
        Mutineer::Isolation.ensure_source_loaded(subject)
        defined?(Ensure742) && $LOADED_FEATURES.count(File.realpath(path)) == 1 ? 0 : 1
      end
      assert_predicate result, :survived?, "the file is required and recorded once"
    end
  end

  def test_ensure_source_loaded_only_records_a_file_loaded_with_load
    with_ensure_source do |path, subject|
      result = Mutineer::Isolation.run do
        load path
        Mutineer::Isolation.ensure_source_loaded(subject)
        $ensure_742_runs == 1 && require(path) == false ? 0 : 1
      end
      assert_predicate result, :survived?, "file-level code does not run again"
    end
  end

  # A prepended module shadows the method: the owner's own method under it
  # still shows that the file ran.
  def test_ensure_source_loaded_only_records_a_loaded_file_whose_method_is_prepended
    with_ensure_source do |path, subject|
      result = Mutineer::Isolation.run do
        load path
        Ensure742.singleton_class.prepend(Module.new { def value = super })
        Mutineer::Isolation.ensure_source_loaded(subject)
        $ensure_742_runs == 1 && require(path) == false ? 0 : 1
      end
      assert_predicate result, :survived?, "file-level code does not run again"
    end
  end

  # The decision is per file: another method of the file shows that it ran.
  def test_ensure_source_loaded_only_records_a_loaded_file_when_another_method_is_defined
    with_ensure_source("module Ensure742\n  def self.other = 2\nend\n") do |path, subject|
      result = Mutineer::Isolation.run do
        load path
        Ensure742.singleton_class.remove_method(:value)
        Mutineer::Isolation.ensure_source_loaded(subject)
        $ensure_742_runs == 1 && require(path) == false ? 0 : 1
      end
      assert_predicate result, :survived?, "file-level code does not run again"
    end
  end

  # apply_surgical loads the source first, so the test's own require does
  # not load the original over the mutant (#742).
  def test_apply_surgical_loads_the_source_before_the_mutant
    source = "module Surgical742\n  def self.sum(a)\n    a + 1\n  end\nend\n"
    Dir.mktmpdir("mutineer-742") do |dir|
      path = File.join(dir, "surgical_742.rb")
      File.write(path, source)
      subject = Mutineer::Project.discover([path]).first
      mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
      result = Mutineer::Isolation.run do
        Mutineer::Isolation.apply_surgical(mutation, subject, source)
        require(path) == false && Surgical742.sum(1) == 0 ? 0 : 1
      end
      assert_predicate result, :survived?, "the mutant stays after the test requires the source"
    end
  end

  # A file that loads now is not held to an error recorded before.
  def test_ensure_source_loaded_ignores_an_old_error_of_a_loaded_file
    with_ensure_source do |path, subject|
      result = Mutineer::Isolation.run do
        Mutineer::Isolation::FAILED_SOURCE_LOADS[File.realpath(path)] = RuntimeError.new("old run")
        require path
        Mutineer::Isolation.ensure_source_loaded(subject)
        0
      end
      assert_predicate result, :survived?, "the old error is not raised"
    end
  end

  def test_ensure_source_loaded_leaves_a_file_that_is_not_on_disk
    with_ensure_source do |path, subject|
      File.delete(path)
      result = Mutineer::Isolation.run do
        before = $LOADED_FEATURES.dup
        Mutineer::Isolation.ensure_source_loaded(subject)
        $LOADED_FEATURES == before ? 0 : 1
      end
      assert_predicate result, :survived?, "a missing file is left alone"
    end
  end

  def test_ensure_source_loaded_raises_the_error_of_the_file
    with_ensure_source("raise 'file-level failure 742'\n") do |_path, subject|
      result = Mutineer::Isolation.run do
        Mutineer::Isolation.ensure_source_loaded(subject)
        1
      rescue RuntimeError => e
        e.message == "file-level failure 742" ? 0 : 1
      end
      assert_predicate result, :survived?, "the caller gets the file's own error"
    end
  end
end
