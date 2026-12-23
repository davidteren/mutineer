# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"
require "mutineer"

# Whether the running Ruby loads a constant operator write (`T += 1`) in a
# method (#392). Ruby 3.4 and 4.0 do. Ruby 4.1 raises a SyntaxError (seen on
# 4.1.0-preview2, #777). It names versions instead of compiling the line, so
# the tests notice when a Ruby changes this.
RUBY_LOADS_CONSTANT_OP_WRITE = RUBY_VERSION < "4.1"

# A commit can start git's auto-maintenance as a detached background process.
# In a test's temp repo it can still write into .git while Dir.mktmpdir deletes
# the directory, which fails the test with ENOTEMPTY (#174). Turn it off for
# the git processes the suite starts, after any GIT_CONFIG_* entries already
# set. A push to a local bare repo drops this env on the receiving side, so a
# test that creates a bare repo sets maintenance.auto there as well.
git_config_count = ENV.fetch("GIT_CONFIG_COUNT", "0").to_i
ENV["GIT_CONFIG_KEY_#{git_config_count}"] = "maintenance.auto"
ENV["GIT_CONFIG_VALUE_#{git_config_count}"] = "false"
ENV["GIT_CONFIG_COUNT"] = (git_config_count + 1).to_s

# A trace2 consumer configured globally (for example a daemon on
# trace2.eventtarget) sees every git command and can write into a temp repo
# after the test ends, with the same ENOTEMPTY result (#174). The env setting
# overrides the config, so the suite's git processes send no trace2 events.
%w[GIT_TRACE2 GIT_TRACE2_EVENT GIT_TRACE2_PERF].each { |key| ENV[key] = "0" }

# Waits for a test's child process with a deadline, so a hung child fails the
# test instead of hanging the whole run (#132).
module ChildWait
  # Returns the Process::Status of +pid+. Past +timeout+ seconds it kills the
  # child (and its process group, if it leads one), reaps it, and fails.
  def wait_child(pid, timeout: 30)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      return status if status

      sleep 0.01
    end
    begin
      Process.kill(:KILL, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      Process.kill(:KILL, pid) rescue nil # rubocop:disable Style/RescueModifier
    end
    Process.waitpid(pid)
    flunk "child process #{pid} did not exit within #{timeout}s, so it was killed"
  end

  # A pid no process owns. Pid 1 is alive (launchd or init), and a sweep
  # leaves a live pid's mutant file in place.
  def unused_pid
    (100_000..100_500).find do |candidate|
      Process.kill(0, candidate)
      false
    rescue Errno::ESRCH
      true
    rescue Errno::EPERM
      false
    end || flunk("no unused pid")
  end

  # @return [Boolean] whether `pid` still runs. A zombie waiting for init to
  # reap it counts as gone, and so does one reaped before `ps` looks: `ps` then
  # prints nothing.
  def process_alive?(pid)
    Process.kill(0, pid)
    !`ps -o stat= -p #{pid}`.strip.match?(/\A(Z|\z)/)
  rescue Errno::ESRCH
    false
  end
end
Minitest::Test.include(ChildWait)

# A read end whose first read a signal cuts short (`Errno::EINTR`).
module InterruptedRead
  # @param io [IO]
  # @return [IO] `io`
  def interrupt_first_read(io)
    cut = false
    io.define_singleton_method(:read_nonblock) do |*args, **opts|
      next super(*args, **opts) if cut

      cut = true
      raise Errno::EINTR
    end
    io
  end
end
Minitest::Test.include(InterruptedRead)

# Runs a block as Ruby runs with LANG and LC_ALL unset: Encoding.default_external
# is US-ASCII, so a plain File.read tags non-ASCII bytes as invalid (#303).
module AsciiLocale
  # Yields with Encoding.default_external set to US-ASCII, then restores it.
  def with_ascii_default_external
    previous = Encoding.default_external
    swap_default_external(Encoding::US_ASCII)
    yield
  ensure
    swap_default_external(previous)
  end

  # Sets Encoding.default_external without the warning Ruby prints under -w.
  def swap_default_external(encoding)
    verbose = $VERBOSE
    $VERBOSE = nil
    Encoding.default_external = encoding
  ensure
    $VERBOSE = verbose
  end
  # Private in a test, and callable as AsciiLocale.swap_default_external below.
  module_function :swap_default_external
end
Minitest::Test.include(AsciiLocale)

# With LANG and LC_ALL unset (containers, agent sandboxes) Ruby reads files as
# US-ASCII, and the suite's own File.read calls fail on its UTF-8 fixtures and
# docs. The suite reads as UTF-8 in every shell. A test that needs the ASCII
# default asks for it with with_ascii_default_external.
AsciiLocale.swap_default_external(Encoding::UTF_8) unless Encoding.default_external == Encoding::UTF_8

# Sets environment variables for one block, then restores them.
module EnvOverride
  # Sets each key (nil unsets it) for the block, then restores the old values.
  def with_env(updates)
    prior = updates.each_key.to_h { |key| [key, ENV[key]] }
    updates.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    prior&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
Minitest::Test.include(EnvOverride)
