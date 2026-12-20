# frozen_string_literal: true

require_relative "result"
require_relative "redaction"
require_relative "isolation"

module Mutineer
  # Fixed-size fork pool. `run` forks up to `size` children at once; each child
  # runs the block on one work item, marshals its Result to a private pipe, and
  # exits. The parent drains pipes with IO.select and reaps each finished child
  # by known pid (never wait2(-1), which would steal the host suite's children),
  # opening exactly one slot per reap, then refills. Results are returned in the
  # SAME ORDER as `items` regardless of finish order, so verdicts are identical
  # to a serial run and downstream output is stable.
  #
  # The block is run inside the child via `yield(*items[i])`; whatever it
  # returns (a Result) is the marshaled payload. Per-mutant timeout is handled
  # one level down by Isolation. The pool's own `deadline` only bounds a worker
  # that hangs outside that timeout.
  class WorkerPool
    # Longest wait in seconds for pipe data before the parent looks at worker
    # exits and deadlines again. A finished worker's EOF ends the wait at once.
    POLL_INTERVAL = 0.05

    # Seconds a worker gets to end after SIGTERM, and again after SIGKILL.
    STOP_GRACE = 2

    # Builds a pool.
    #
    # @param size [Integer] desired pool size.
    def initialize(size)
      @size = [size.to_i, 1].max
    end

    # Runs the work items through the pool.
    #
    # @param items [Array<Array>] work items.
    # @param stop_when [Proc, nil] called with each collected Result; when it
    #   returns truthy, no further items are scheduled and the run drains and
    #   returns early (--fail-fast). Unscheduled slots stay nil.
    # @param on_result [Proc, nil] called in the parent with each collected
    #   Result as it is reaped, in finish order (progress reporting); its
    #   return value is ignored. Must be fast and non-blocking: it runs on the
    #   pool's single reap thread, so a slow callback stalls draining the other
    #   in-flight children's pipes (the #4 deadlock discipline).
    # @param deadline [Numeric, nil] seconds one worker may run. A worker past it
    #   is stopped and its item becomes a timeout Result. Nil sets no limit. It
    #   must be longer than any timeout the block enforces itself.
    # @param label [Proc, nil] names an item, given as the block gets it, in the
    #   line that says its worker was stopped.
    # @yieldparam item [Array] one work item.
    # @return [Array<Mutineer::Result>] results in input order (nil for any item
    #   left unscheduled by an early stop).
    def run(items, stop_when: nil, on_result: nil, deadline: nil, label: nil)
      results  = Array.new(items.size)
      queue    = (0...items.size).to_a
      running  = {} # pid => [index, read_io, buffer, start time]
      stopping = false

      until queue.empty? && running.empty?
        fill(items, queue, running) { |*args| yield(*args) } unless stopping
        result = reap(results, running, deadline) { |idx| label&.call(*items[idx]) }
        on_result&.call(result) if result
        if !stopping && stop_when && result && stop_when.call(result)
          stopping = true
          queue.clear # schedule no more; let in-flight workers drain
        end
      end

      results
    ensure
      # Empty after a normal run. After an interrupt, or an error in the parent
      # or a callback, no worker may outlive the pool.
      stop_workers(running) if running&.any?
    end

    private

    # The child must ALWAYS hard-exit. If yield raises, marshal an error Result
    # and exit! in `ensure`. Otherwise the child unwinds normally and our
    # Minitest at_exit autorun re-runs the parent suite inside the worker,
    # losing the real error.
    def fill(items, queue, running)
      while running.size < @size && !queue.empty?
        idx = queue.shift
        rd, wr = IO.pipe
        rd.binmode # Marshal output is binary: keep the pipe byte-exact
        wr.binmode
        begin
          pid = fork do
            payload =
              begin
                rd.close
                yield(*items[idx])
              rescue Exception => e # rubocop:disable Lint/RescueException
                Result.error("worker crashed: #{Redaction.describe(e)}")
              end
            wr.write(Marshal.dump(payload))
          rescue Exception # rubocop:disable Lint/RescueException, Lint/SuppressedException
            # Pipe gone, or a second stop signal; parent will record "no result"
          ensure
            exit!(0)
          end
        rescue Errno::EAGAIN
          # Process table is full. Put the item back and reap before retrying;
          # if nothing is running we cannot make progress, so re-raise.
          rd.close
          wr.close
          raise if running.empty?

          queue.unshift(idx)
          return
        end
        wr.close
        running[pid] = [idx, rd, +"", now]
      end
    end

    # Drains pipes with IO.select until one worker is done, then returns its
    # Result. Draining while a worker still runs matters: a payload larger than
    # the OS pipe buffer (~64KB) blocks the worker's `write` until it is read.
    #
    # A worker is done at EOF, or when it has exited. EOF alone is not enough: a
    # process that a test forked and left running inherits the write end and
    # holds it open, so EOF comes only when that process ends (#774). An exited
    # worker has written all it had, so its payload is complete without EOF.
    #
    # We waitpid only OUR known pids (never wait2(-1), which would steal the host
    # suite's children).
    def reap(results, running, deadline)
      return if running.empty?

      loop do
        ready, = IO.select(running.values.map { |v| v[1] }, nil, nil, POLL_INTERVAL)
        running.each do |pid, (idx, rd, buf, started)|
          open = ready&.include?(rd) ? Isolation.drain(rd, buf) : true
          # At EOF the worker is in `exit!`, so this wait is short.
          exited = Process.waitpid(pid, open ? Process::WNOHANG : 0)
          if exited
            warn_left_running if open && Isolation.drain(rd, buf)
            rd.close
            running.delete(pid)
            # Return the collected Result so the caller's stop_when can see it.
            return results[idx] = decode(buf)
          elsif deadline && now - started >= deadline
            name = yield(idx)
            warn "[mutineer] a worker hung outside the test run and was stopped after #{deadline}s; " \
                 "its mutant#{" of #{name}" if name} scores timeout."
            # Removed only after the stop: an interrupt here must still find it.
            stop_workers({ pid => [idx, rd] })
            running.delete(pid)
            return results[idx] = Result.timeout
          end
        end
      end
    end

    # Stops and reaps workers, and closes their pipes. SIGTERM first: it raises in
    # the worker, so {Isolation.run} can kill the test process, which leads its
    # own group. A worker that does not end in time is killed with its children.
    # Only pids this pool forked and has not reaped are signalled, and the
    # children they have at that moment. A second interrupt does not cut the stop
    # short or make it longer: it is raised at the end.
    #
    # @param workers [Hash{Integer => Array}] entries of `running`; emptied.
    # @return [void]
    def stop_workers(workers)
      Isolation.uninterrupted do
        workers.each_value { |_, rd| rd.close unless rd.closed? }
        signal_workers(workers, :TERM)
        kill_with_children(workers) if workers.any?
      end
    end

    # Kills workers that did not end on SIGTERM, and their children when those can
    # be listed.
    #
    # @param workers [Hash{Integer => Array}] reaped workers are removed.
    # @return [void]
    def kill_with_children(workers)
      names = workers.keys.join(", ")
      # A stopped worker starts no child and reaps none, so no listed pid can
      # pass to another process before it is signalled.
      workers.each_key { |pid| Process.kill(:STOP, pid) }
      children = children_of(workers.keys)
      # Only signals them: they are not ours to reap.
      children&.each { |pid| Isolation.kill_child(pid) }
      signal_workers(workers, :KILL)
      warn "[mutineer] worker #{names} did not end on SIGTERM and got SIGKILL." \
           "#{' A test process it started may still be running.' unless children}"
      warn "[mutineer] worker #{workers.keys.join(', ')} is still running after SIGKILL." if workers.any?
    end

    # Signals the workers, then reaps them for up to {STOP_GRACE} seconds.
    #
    # @param workers [Hash{Integer => Array}] reaped workers are removed.
    # @param signal [Symbol]
    # @return [void]
    def signal_workers(workers, signal)
      limit = now + STOP_GRACE
      workers.each_key { |pid| Process.kill(signal, pid) unless reap_if_exited(pid) }
      loop do
        workers.delete_if { |pid, _| reap_if_exited(pid) }
        break if workers.empty? || now >= limit

        sleep Isolation::POLL_INTERVAL
      end
    end

    # The running children of `parents`, read from /proc, or from `ps` where there
    # is no /proc (macOS). Slim Linux images have no `ps`.
    #
    # @param parents [Array<Integer>]
    # @return [Array<Integer>, nil] nil when neither can be read.
    def children_of(parents)
      rows = if File.exist?("/proc/self/stat")
               Dir.glob("/proc/[0-9]*/stat").filter_map do |path|
                 # "pid (command) state ppid ..."; the command can hold any byte.
                 [path[/\d+/].to_i, File.binread(path)[/.*\) \S (\d+)/m, 1].to_i]
               rescue SystemCallError
                 nil # it ended meanwhile
               end
             else
               # Its own group, so a terminal Ctrl-C does not end it.
               lines = IO.popen(%w[ps -A -o pid= -o ppid=], pgroup: true, &:readlines)
               return unless $?.success?

               lines.map { |line| line.split.map(&:to_i) }
             end
      rows.filter_map { |pid, ppid| pid if parents.include?(ppid) }
    rescue SystemCallError
      nil
    end

    # Reaps the worker if it has exited. An interrupt can land between a reap and
    # the removal from `running`, so a pid that is no longer ours counts as done.
    #
    # @param pid [Integer] a worker's pid.
    # @return [Boolean]
    def reap_if_exited(pid)
      !Process.waitpid(pid, Process::WNOHANG).nil?
    rescue Errno::ECHILD
      true
    end

    # Says once per pool that a test left a process behind. Its mutant keeps
    # its verdict, and the process is not ours to kill.
    #
    # @return [void]
    def warn_left_running
      return if @warned_left_running

      @warned_left_running = true
      warn "[mutineer] a test left a process running after its mutant finished; Mutineer does not stop it."
    end

    # @return [Float] monotonic seconds.
    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # A partial/garbage Marshal stream (dead worker) must not crash the pool.
    # Degrade to an error Result. The payload loads frozen, which also shares
    # equal strings across payloads (the test names of a --matrix run repeat
    # in every row).
    # @param data [String] marshaled payload.
    # @return [Mutineer::Result] decoded result or error result.
    def decode(data)
      return Result.error("worker produced no result") if data.empty?

      Marshal.load(data, freeze: true)
    rescue StandardError => e
      Result.error("worker result unreadable: #{e.class}: #{e.message}")
    end
  end
end
