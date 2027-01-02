# frozen_string_literal: true

require_relative "test_helper"

class WorkerPoolTest < Minitest::Test
  # #4 regression: a result larger than the OS pipe buffer (~64KB) used to
  # deadlock — the child blocked writing before it could exit, so it was never
  # reaped and the parent never read. Timeout-guarded so a regression fails
  # loudly instead of hanging the suite.
  def test_large_result_does_not_deadlock
    require "timeout"
    big = "x" * 500_000 # ~500KB, well over the pipe buffer
    results = Timeout.timeout(30) do
      Mutineer::WorkerPool.new(2).run([[1], [2]]) do |_|
        Mutineer::Result.skipped(big)
      end
    end
    assert_equal [big.bytesize, big.bytesize], results.map { |r| r.details.bytesize }
  end

  # #21: stop_when halts scheduling after the first matching result; later items
  # are left unscheduled (nil). jobs=1 makes the order deterministic.
  def test_stop_when_halts_after_match
    items = (0...10).map { |i| [i] }
    results = Mutineer::WorkerPool.new(1).run(items, stop_when: ->(r) { r.survived? }) do |i|
      i == 2 ? Mutineer::Result.survived : Mutineer::Result.killed
    end
    assert_predicate results[2], :survived?
    assert(results[5..].all?(&:nil?), "items after the first survivor should be unscheduled (nil)")
  end

  def test_no_stop_when_runs_everything
    items = (0...5).map { |i| [i] }
    results = Mutineer::WorkerPool.new(2).run(items) { |_| Mutineer::Result.survived }
    assert_equal 5, results.compact.size, "without stop_when every item runs"
  end

  def test_returns_one_result_per_item_in_input_order
    items = (0...10).map { |i| [i] }
    results = Mutineer::WorkerPool.new(3).run(items) do |i|
      Mutineer::Result.skipped(i.to_s) # details carries the index
    end
    assert_equal 10, results.size
    assert_equal (0...10).map(&:to_s), results.map(&:details)
  end

  def test_single_slot_matches_input_order
    items = (0...5).map { |i| [i] }
    results = Mutineer::WorkerPool.new(1).run(items) { |i| Mutineer::Result.skipped(i.to_s) }
    assert_equal %w[0 1 2 3 4], results.map(&:details)
  end

  def test_mixed_verdicts_counted_correctly
    items = [[:killed], [:survived], [:killed], [:survived]]
    results = Mutineer::WorkerPool.new(2).run(items) do |verdict|
      verdict == :killed ? Mutineer::Result.killed : Mutineer::Result.survived
    end
    agg = Mutineer::AggregateResult.new(results)
    assert_equal 2, agg.killed_count
    assert_equal 2, agg.survived_count
  end

  def test_crashing_child_becomes_error_not_a_parent_crash
    capture_subprocess_io do
      results = Mutineer::WorkerPool.new(2).run([[1], [2]]) do |n|
        raise "boom" if n == 1

        Mutineer::Result.killed
      end
      assert_equal 2, results.size
      assert_predicate results[0], :error?  # the crashed child
      assert_predicate results[1], :killed?
    end
  end

  # L1: replaces the flaky wall-clock `parallel < 4*sleep` assertion. Each worker
  # records its CLOCK_MONOTONIC start/finish (system-wide, comparable across
  # processes); with size 4 and 4 jobs the intervals MUST overlap. A serial run
  # would have zero overlap, so this is deterministic, not timing-threshold luck.
  def test_workers_run_concurrently
    items = Array.new(4) { [0.2] }
    results = Mutineer::WorkerPool.new(4).run(items) do |s|
      a = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep s
      b = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Mutineer::Result.skipped("#{a} #{b}")
    end
    intervals = results.map { |r| r.details.split.map(&:to_f) }
    overlap = intervals.combination(2).any? { |(a1, a2), (b1, b2)| a1 < b2 && b1 < a2 }
    assert overlap, "expected at least two workers to run concurrently"
  end

  def test_each_pool_child_gets_a_free_worker_number
    { 3 => %w[0 1 2], 1 => %w[0] }.each do |size, numbers|
      results = Mutineer::WorkerPool.new(size).run(Array.new(9) { [] }) { Mutineer::Result.skipped(ENV["MUTINEER_WORKER"]) }
      assert_empty results.map(&:details) - numbers, "pool of #{size}"
    end
  end

  # A store named after the number is private only when no two live children share it (#616).
  def test_children_alive_at_the_same_time_hold_different_numbers
    # One slow child, so the others reuse numbers while it lives.
    results = Mutineer::WorkerPool.new(3).run([[0.6], *Array.new(5) { [0.1] }]) do |seconds|
      a = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep seconds
      b = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Mutineer::Result.skipped("#{ENV['MUTINEER_WORKER']} #{a} #{b}")
    end
    children = results.map { |r| r.details.split.then { |n, a, b| [n, a.to_f, b.to_f] } }
    together = children.combination(2).select { |(_, a1, a2), (_, b1, b2)| a1 < b2 && b1 < a2 }
    refute_empty together, "expected at least two workers to run concurrently"
    together.each { |one, other| refute_equal one.first, other.first }
  end

  def test_empty_items_returns_empty
    assert_empty Mutineer::WorkerPool.new(2).run([]) { Mutineer::Result.killed }
  end

  # on_result fires in the parent once per reaped result (progress reporting),
  # including the result that trips stop_when; unscheduled items never fire it.
  def test_on_result_fires_once_per_reaped_result
    seen = []
    items = (0...6).map { |i| [i] }
    Mutineer::WorkerPool.new(2).run(items, on_result: ->(r) { seen << r }) { |_| Mutineer::Result.killed }
    assert_equal 6, seen.size
    assert seen.all?(&:killed?)

    seen = []
    Mutineer::WorkerPool.new(1).run(items, stop_when: ->(r) { r.survived? },
                                           on_result: ->(r) { seen << r }) do |i|
      i == 2 ? Mutineer::Result.survived : Mutineer::Result.killed
    end
    assert_equal 3, seen.size, "on_result sees exactly the reaped results, stopping one included"
  end

  # R6: a fork failure with nothing running cannot make progress -> re-raise
  # (rather than spin forever). Singleton `fork` shadows Kernel#fork in the pool.
  def test_eagain_with_nothing_running_reraises
    pool = Mutineer::WorkerPool.new(1)
    def pool.fork(*) = raise Errno::EAGAIN

    assert_raises(Errno::EAGAIN) { pool.run([[1]]) { Mutineer::Result.killed } }
  end

  # R6: a partial/garbage Marshal stream from a dead worker degrades to an error
  # Result instead of crashing the whole pool; an empty stream too.
  def test_partial_marshal_stream_becomes_error
    pool = Mutineer::WorkerPool.new(1)
    assert_predicate pool.send(:decode, "\x04\x08not-a-valid-marshal-payload"), :error?
    assert_predicate pool.send(:decode, ""), :error?
  end

  # Results load frozen, which shares equal strings across payloads: the test
  # names of a --matrix run repeat in every row.
  def test_results_load_frozen_with_shared_strings
    results = Mutineer::WorkerPool.new(2).run([[1], [2]]) do |_|
      Mutineer::Result.error(+"same details")
    end
    assert(results.all? { |r| r.details.frozen? })
    assert_same results[0].details, results[1].details
  end

  # #774: a test that forks and does not wait leaves a process that holds the
  # pool's pipe open, so EOF comes late. The finished worker's Result must not
  # wait for it, whatever its size.
  def test_a_process_left_running_does_not_hold_the_pool
    with_pid_file do |pids|
      results = nil
      _, err = capture_subprocess_io do
        seconds = elapsed do
          results = Mutineer::WorkerPool.new(2).run([[10], [500_000]]) do |size|
            verdict = Mutineer::Isolation.run(timeout: 10) do
              log_pid(pids, fork { sleep 30 })
              0
            end
            verdict.with(details: "x" * size)
          end
        end
        assert_operator seconds, :<, 15
      end
      assert results.all?(&:survived?)
      assert_equal [10, 500_000], results.map { |r| r.details.bytesize }
      assert_equal 1, err.scan("left a process running").size
    end
  end

  # #774: a worker that hangs outside Isolation ends at the pool deadline. The
  # other results stay, and the items after it still run.
  def test_deadline_stops_a_stalled_worker_and_keeps_the_rest
    with_pid_file do |pids|
      results = nil
      _, err = capture_subprocess_io do
        results = Mutineer::WorkerPool.new(2).run([[0], [60], [0], [0.5]], deadline: 3, label: ->(s) { "Nap##{s}" }) do |seconds|
          log_pid(pids, Process.pid)
          sleep seconds
          Mutineer::Result.killed
        end
      end
      assert_equal %i[killed timeout killed killed], results.map(&:status)
      assert_includes err, "stopped after 3s; its mutant of Nap#60 scores timeout"
      assert_equal 4, logged(pids).size
      assert_empty alive(pids)
    end
  end

  # #774: a worker that ignores SIGTERM still ends, and so does the test process
  # it runs, which the worker can no longer stop.
  def test_a_worker_that_ignores_sigterm_is_killed
    with_pid_file do |pids|
      results = nil
      _, err = capture_subprocess_io do
        results = Mutineer::WorkerPool.new(1).run([[1]], deadline: 1) do |_|
          trap(:TERM, "IGNORE")
          log_pid(pids, Process.pid)
          Mutineer::Isolation.run(timeout: 60) do
            log_pid(pids, Process.pid)
            sleep 60
          end
        end
      end
      assert_predicate results[0], :timeout?
      assert_includes err, "did not end on SIGTERM and got SIGKILL."
      assert_equal 2, logged(pids).size
      assert_gone pids
    end
  end

  # #774: an impatient second Ctrl-C must not leave the workers it finds.
  def test_a_second_interrupt_does_not_cut_the_stop_short
    with_pid_file do |pids|
      capture_subprocess_io do
        assert_raises(Interrupt) do
          interrupter = Thread.new(Thread.current) do |main|
            sleep 0.02 until logged(pids).size == 4
            # The stop waits for workers that ignore SIGTERM. Interrupts that
            # come faster than its grace must not put off the SIGKILL.
            until alive(pids).empty?
              main.raise(Interrupt)
              sleep 0.3
            end
          end
          Mutineer::WorkerPool.new(2).run([[1], [2]]) do |_|
            trap(:TERM, "IGNORE")
            log_pid(pids, Process.pid)
            Mutineer::Isolation.run(timeout: 60) do
              log_pid(pids, Process.pid)
              sleep 60
            end
          end
        ensure
          interrupter&.kill
        end
      end
      assert_gone pids
    end
  end

  # #774: an interrupt in the parent ends the workers and the test process each
  # one runs. That process leads its own group, so only its worker can stop it.
  # A child the pool did not fork stays.
  def test_interrupt_leaves_no_worker_or_test_process
    other = Process.spawn("sleep 60")
    with_pid_file do |pids|
      assert_raises(Interrupt) do
        interrupter = Thread.new(Thread.current) do |main|
          sleep 0.02 until logged(pids).size == 4
          main.raise(Interrupt)
        end
        Mutineer::WorkerPool.new(2).run([[1], [2], [3]]) do |_|
          log_pid(pids, Process.pid)
          Mutineer::Isolation.run(timeout: 60) do
            log_pid(pids, Process.pid)
            sleep 60
          end
        end
      ensure
        interrupter&.kill
      end
      assert_equal 4, logged(pids).size, "the third item must not start"
      assert_empty alive(pids)
      assert_nil Process.waitpid(other, Process::WNOHANG), "an unrelated child must survive"
    end
  ensure
    Process.kill(:KILL, other)
    Process.waitpid(other)
  end

  # #288: the crash text reaches the JSON report, so it must not quote the
  # DATABASE_URL password.
  def test_worker_crash_details_hide_the_password
    url = "postgres://u:s3cret@ho st/db"
    saved = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = url

    results = Mutineer::WorkerPool.new(1).run([[1]]) { |_| raise "boom #{url}" }

    assert_includes results[0].details, "[REDACTED]"
    refute_includes results[0].details, "s3cret"
  ensure
    ENV["DATABASE_URL"] = saved
  end

  private

  # Yields a file that forked processes log their pids to, and kills what is
  # left of them after the block.
  def with_pid_file
    Tempfile.create("pids") do |file|
      yield file.path
    ensure
      alive(file.path).each { |pid| Process.kill(:KILL, pid) }
    end
  end

  def log_pid(path, pid) = File.write(path, "#{pid}\n", mode: "a")

  def logged(path) = File.readlines(path).map(&:to_i)

  def alive(path)
    logged(path).select { |pid| process_alive?(pid) }
  end

  # Init reaps a process whose worker was killed, so it can be a zombie for a
  # moment.
  def assert_gone(path)
    limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    sleep 0.02 while alive(path).any? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < limit
    assert_empty alive(path)
  end

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end
end
