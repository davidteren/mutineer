# frozen_string_literal: true

require "json"
require "minitest/mock"
require "open3"
require "rbconfig"
require "shellwords"
require "stringio"
require "tmpdir"
require_relative "test_helper"
require "mutineer/output_filter"
require "mutineer/cli"

# The copier is the mechanism: a line written to the real descriptor comes
# back redacted, with the words around the password still there. Dropping the
# line, or hiding only a URL, would fail these.
class OutputFilterTest < Minitest::Test
  BIN = File.expand_path("../bin/mutineer", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  def setup
    @saved_url = ENV.fetch("DATABASE_URL", nil)
    ENV.delete("DATABASE_URL")
    Mutineer::Redaction.extra_urls = []
  end

  def teardown
    Mutineer::OutputFilter.uninstall
    @saved_url ? ENV["DATABASE_URL"] = @saved_url : ENV.delete("DATABASE_URL")
    Mutineer::Redaction.extra_urls = []
  end

  # Both read loops: the one that runs until the pipe closes, and the last
  # read after {OutputFilter.uninstall}.
  def test_the_copier_goes_on_after_a_signal
    [false, true].each do |stopping|
      rd, wr = IO.pipe
      wr.write("a line\n")
      wr.close
      out = +""
      filter = Mutineer::OutputFilter
      saved = %i[@readers @stopping].to_h { |name| [name, filter.instance_variable_get(name)] }
      filter.instance_variable_set(:@readers, { interrupt_first_read(rd) => :stderr })
      filter.instance_variable_set(:@stopping, stopping)
      filter.stub(:emit, ->(_stream, text) { out << text }) { filter.send(:drain) }
      assert_equal "a line\n", out, "stopping: #{stopping}"
    ensure
      saved&.each { |name, value| filter.instance_variable_set(name, value) }
      rd&.close
    end
  end

  def test_copies_stdio_and_a_fork_child_through_redaction
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    out, err = captured do
      Mutineer::OutputFilter.install
      STDOUT.puts "boot-out s3cret tail"
      STDERR.puts "boot-err s3cret tail"
      STDOUT.print "partial s3cret"
      pid = fork do
        STDERR.puts "child-err s3cret tail"
        exit!(0)
      end
      Process.waitpid(pid)
    end

    assert_equal "boot-out [REDACTED] tail\npartial [REDACTED]", out
    assert_includes err, "boot-err [REDACTED] tail"
    assert_includes err, "child-err [REDACTED] tail"
    refute_includes out + err, "s3cret"
  end

  def test_a_line_without_a_password_keeps_its_bytes
    out, err = captured do
      Mutineer::OutputFilter.install
      STDOUT.puts "hello"
      STDERR.print "no newline"
    end

    assert_equal "hello\n", out
    assert_equal "no newline", err
  end

  def test_a_fork_that_sets_the_url_hides_the_bare_password
    out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      pid = fork do
        ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
        STDERR.puts "child s3cret end"
        exit!(0)
      end
      Process.waitpid(pid)
    end

    assert_includes err, "child [REDACTED] end"
    refute_includes err, "s3cret"
    assert_empty out

    # Kernel.fork is a separate singleton method and is wrapped too.
    _out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      pid = Kernel.fork do
        ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
        STDERR.puts "kfork s3cret end"
        exit!(0)
      end
      Process.waitpid(pid)
    end

    assert_includes err, "kfork [REDACTED] end"
    refute_includes err, "s3cret"
  end

  def test_a_password_with_a_newline_is_not_split
    ENV["DATABASE_URL"] = "postgres://u:#{["foo", "\n", "bar"].join}@h/db"
    _out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      STDERR.puts "leak foo\nbar end"
    end

    assert_includes err, "leak [REDACTED] end"
    refute_includes err, "foo"
    refute_includes err, "bar"

    secret = ["foo", "\n", "bar"].join
    _out, bare = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      STDERR.print secret
    end

    assert_equal "[REDACTED]", bare
    refute_includes bare, "foo"
    refute_includes bare, "bar"
  end

  def test_a_fork_child_that_cannot_start_its_copier_prints_nothing
    secret = ["s3", "cret"].join
    out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      Mutineer::OutputFilter.stub(:stream_io, ->(*) { raise IOError, "closed" }) do
        pid = fork do
          ENV["DATABASE_URL"] = "postgres://u:#{secret}@h/db"
          STDOUT.puts "child-out #{secret} end"
          STDERR.puts "child #{secret} end"
          exit!(0)
        end
        Process.waitpid(pid)
      end
    end

    refute_includes out + err, secret
    refute_includes out + err, "child"
  end

  # A fork child's copier does not survive exec. The program writes to the
  # parent's pipe, and the parent redacts it with the parent's environment.
  def test_a_fork_child_that_execs_still_reaches_the_parent_pipe
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    script = "STDERR.puts %(execd s3cret end)"
    # Kernel#exec, Kernel.exec, and Process.exec are three separate methods.
    [
      -> { exec(RbConfig.ruby, "-e", script) },
      -> { Kernel.exec(RbConfig.ruby, "-e", script) },
      -> { Process.exec(RbConfig.ruby, "-e", script) }
    ].each_with_index do |child, index|
      _out, err = captured do
        Mutineer::OutputFilter.install(streams: [:stderr])
        pid = fork { child.call }
        Process.waitpid(pid)
      end

      assert_includes err, "execd [REDACTED] end", "exec form #{index}"
      refute_includes err, "s3cret"
    end
  end

  # The parent's copier cannot hide a password only the child knows. A child
  # that execs with its own DATABASE_URL, in ENV or in exec's env hash, writes
  # nothing to the parent's pipe.
  def test_a_fork_child_that_execs_with_its_own_url_prints_nothing
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    secret = ["child", "only", "pw"].join
    child_url = "postgres://u:#{secret}@h/db"
    script = "STDOUT.puts %(execd-out #{secret}); STDERR.puts %(execd-err #{secret})"
    [
      -> { ENV["DATABASE_URL"] = child_url; exec(RbConfig.ruby, "-e", script) },
      -> { Process.exec({ "DATABASE_URL" => child_url }, RbConfig.ruby, "-e", script) },
      -> { Kernel.exec({ "DATABASE_URL" => child_url }, RbConfig.ruby, "-e", script) }
    ].each do |child|
      status = nil
      out, err = captured do
        Mutineer::OutputFilter.install
        pid = fork { child.call }
        _, status = Process.waitpid2(pid)
      end

      # The program ran and exited cleanly; only its output was dropped.
      assert_predicate status, :success?
      refute_includes out + err, secret
      refute_includes out + err, "execd"
    end
  end

  # `unsetenv_others` clears ENV for the program, so a URL only in this
  # process's ENV does not reach it and its output is kept.
  def test_exec_with_unsetenv_others_ignores_the_childs_env_url
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    status = nil
    _out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      pid = fork do
        ENV["DATABASE_URL"] = "postgres://u:#{["child", "only", "pw"].join}@h/db"
        exec({}, RbConfig.ruby, "-e", "STDERR.puts %(clean line)", unsetenv_others: true)
      end
      _, status = Process.waitpid2(pid)
    end

    assert_predicate status, :success?
    assert_includes err, "clean line"
  end

  # spawn and system read ENV through this process's copier, but an env hash
  # URL is unknown to it. That program's output is dropped; a plain one is
  # still shown and redacted.
  def test_spawn_and_system_with_an_unknown_url_print_nothing
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    secret = ["child", "only", "pw"].join
    env = { "DATABASE_URL" => "postgres://u:#{secret}@h/db" }
    script = "STDOUT.puts %(spawned-out #{secret}); STDERR.puts %(spawned-err #{secret})"
    results = []
    out, err = captured do
      Mutineer::OutputFilter.install
      results << system(env, RbConfig.ruby, "-e", script)
      results << Kernel.system(env, RbConfig.ruby, "-e", script)
      results << Process.wait2(Process.spawn(env, RbConfig.ruby, "-e", script)).last.success?
      results << Process.wait2(Kernel.spawn(env, RbConfig.ruby, "-e", script)).last.success?
      pid = fork { exit!(system(env, RbConfig.ruby, "-e", script) ? 0 : 1) }
      results << Process.waitpid2(pid).last.success?
      # A caller redirect whose target is a standard stream still reaches
      # the pipe, so it is replaced too.
      [{ err: STDOUT }, { err: :out }, { err: 1 }, { out: [:child, :err] },
       { %i[out err] => STDOUT }].each do |redirect|
        results << system(env, RbConfig.ruby, "-e", script, **redirect)
      end
      results << system(RbConfig.ruby, "-e", "STDERR.puts %(plain s3cret end)")
    end

    assert_equal [true] * 11, results
    refute_includes out + err, secret
    refute_includes out + err, "spawned"
    assert_includes err, "plain [REDACTED] end"
  end

  def test_exit_bang_preserves_native_exit_status
    cases = {
      "exit!" => [-> { exit! }, 1],
      "Kernel.exit!" => [-> { Kernel.exit! }, 1],
      "Process.exit!" => [-> { Process.exit! }, 1],
      "exit!(0)" => [-> { exit!(0) }, 0],
      "exit!(true)" => [-> { exit!(true) }, 0],
      "exit!(false)" => [-> { exit!(false) }, 1],
      "exit!(2)" => [-> { exit!(2) }, 2],
      "Kernel.exit!(0)" => [-> { Kernel.exit!(0) }, 0],
      "Kernel.exit!(2)" => [-> { Kernel.exit!(2) }, 2],
      "Process.exit!(0)" => [-> { Process.exit!(0) }, 0],
      "Process.exit!(2)" => [-> { Process.exit!(2) }, 2]
    }
    actual = cases.transform_values do |action, _|
      status = nil
      captured do
        Mutineer::OutputFilter.install
        pid = fork { action.call }
        _, status = Process.waitpid2(pid)
      end
      status.exitstatus
    end

    assert_equal cases.transform_values(&:last), actual
  end

  def test_exit_bang_in_another_ractor_keeps_its_status
    code = 'Mutineer::OutputFilter.install(streams: [:stderr]); Ractor.new { Process.exit!(3) }; sleep 10'
    out, status = Open3.capture2e(RbConfig.ruby, "-W0", "-I", LIB, "-rmutineer/output_filter", "-e", code)

    assert_equal 3, status.exitstatus, out
  end

  def test_all_exit_bang_forms_flush_buffered_redacted_stdio
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    forms = {
      "exit!(0)" => -> { exit!(0) },
      "Kernel.exit!(0)" => -> { Kernel.exit!(0) },
      "Process.exit!(0)" => -> { Process.exit!(0) }
    }
    results = forms.transform_values do |action|
      status = nil
      out, err = captured do
        Mutineer::OutputFilter.install
        pid = fork do
          STDOUT.print "child-out s3cret tail"
          STDERR.print "child-err s3cret tail"
          action.call
        end
        _, status = Process.waitpid2(pid)
      end
      [status.exitstatus, out, err]
    end

    expected = forms.transform_values { [0, "child-out [REDACTED] tail", "child-err [REDACTED] tail"] }
    assert_equal expected, results
    results.each do |label, (_code, out, err)|
      refute_includes out + err, "s3cret", label
    end
  end

  # The report is larger than a pipe buffer and the reader waits longer than
  # the old shutdown kill. Every byte still arrives.
  def test_uninstall_writes_a_report_a_slow_reader_has_not_taken
    real = STDOUT.dup
    read, write = IO.pipe
    write.sync = true
    STDOUT.reopen(write)
    payload = ("A" * 200_000) + "\n"
    got = +""
    reader = Thread.new do
      sleep 0.3
      loop do
        chunk = read.read_nonblock(65_536, exception: false)
        break if chunk.nil?
        if chunk == :wait_readable
          break unless read.wait_readable(1)

          next
        end
        got << chunk
      end
    end
    Mutineer::OutputFilter.install(streams: [:stdout])
    STDOUT.write(payload)
    Mutineer::OutputFilter.uninstall
    write.close unless write.closed?
    reader.join(2)

    assert_equal payload, got
  ensure
    STDOUT.reopen(real) if real && !real.closed?
    real&.close
    write&.close unless write&.closed?
    read&.close unless read&.closed?
    Mutineer::OutputFilter.uninstall
  end

  def test_a_replaced_stderr_receives_the_redacted_line
    ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
    assert_equal :started, Mutineer::OutputFilter.install(streams: [:stderr])
    captured = StringIO.new
    previous = $stderr
    begin
      $stderr = captured
      STDERR.puts "leak s3cret done"
      Mutineer::OutputFilter.uninstall
    ensure
      $stderr = previous
    end

    assert_equal "leak [REDACTED] done\n", captured.string
  end

  # A fork child's copier runs late. Before #579 it wrote a line from the
  # real descriptor into whatever `$stderr` held then, such as a later
  # test's capture, which failed that test: a false kill. The child drops
  # those bytes instead.
  def test_a_fork_child_does_not_copy_into_a_stream_it_replaced
    report_r, report_w = IO.pipe
    out, err = captured do
      Mutineer::OutputFilter.install
      pid = fork do
        report_r.close
        $stdout = StringIO.new
        $stderr = StringIO.new
        STDOUT.puts "late out"
        STDERR.puts "late err"
        Mutineer::OutputFilter.uninstall
        report_w.write("#{$stdout.string}|#{$stderr.string}")
        report_w.close
        exit!(0)
      end
      report_w.close
      Process.waitpid(pid)
    end

    assert_equal "|", report_r.read
    refute_includes out, "late out"
    refute_includes err, "late err"
  ensure
    [report_r, report_w].each { |io| io.close unless io.closed? }
  end

  # The fork child drops bytes from a `$stderr` it replaced, but Mutineer's
  # own error line must still reach the parent (cubic review of #579).
  def test_a_child_error_line_reaches_the_parent_after_the_block_swaps_stderr
    result = nil
    _, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      result = Mutineer::Isolation.run do
        $stderr = StringIO.new
        raise "boom"
      end
      Mutineer::OutputFilter.uninstall
    end
    assert_predicate result, :error?
    assert_includes err, "[mutineer-child] RuntimeError: boom"
  end

  # The error line skips the child's copier, so it must redact by itself: a
  # password in a URL, and the password of the DATABASE_URL set at that time.
  def test_a_child_error_line_is_redacted_without_the_copier
    result = nil
    _, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      result = Mutineer::Isolation.run do
        $stderr = StringIO.new
        ENV["DATABASE_URL"] = "postgres://u:Qw3rTy9Zx@h/db"
        raise "bad postgres://v:Pa55Wx7q@h/db and Qw3rTy9Zx"
      end
      Mutineer::OutputFilter.uninstall
    end
    assert_predicate result, :error?
    assert_includes err, "[mutineer-child] RuntimeError: bad"
    refute_includes err, "Pa55Wx7q"
    refute_includes err, "Qw3rTy9Zx"
  end

  # A child sets DATABASE_URL, deletes it, then raises with the bare password.
  # The error line still hides it: the copier keeps every URL the child set.
  def test_a_child_error_line_hides_a_password_whose_url_was_deleted
    result = nil
    out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      result = Mutineer::Isolation.run do
        $stderr = StringIO.new
        ENV["DATABASE_URL"] = "postgres://u:Zq7xK9wPlm@h/db"
        message = "connect failed Zq7xK9wPlm"
        ENV.delete("DATABASE_URL")
        raise message
      end
      Mutineer::OutputFilter.uninstall
    end
    assert_predicate result, :error?
    assert_includes err, "[mutineer-child] RuntimeError: connect failed"
    refute_includes out + err, "Zq7xK9wPlm"
  end

  # The URL the process had when it started the copier stays hidden after a
  # test deletes it.
  def test_the_installer_hides_a_url_it_had_at_install_after_a_delete
    saved = ENV.fetch("DATABASE_URL", nil)
    _, err = captured do
      ENV["DATABASE_URL"] = "postgres://u:Hk4mPq8Vz@h/db"
      Mutineer::OutputFilter.install(streams: [:stderr])
      ENV.delete("DATABASE_URL")
      STDERR.puts "diag Hk4mPq8Vz end"
      Mutineer::OutputFilter.uninstall
    end
    assert_includes err, "diag "
    refute_includes err, "Hk4mPq8Vz"
  ensure
    saved ? ENV["DATABASE_URL"] = saved : ENV.delete("DATABASE_URL")
  end

  # A child that replaced `$stderr` drops its descriptor bytes, so a
  # password it set and removed before the copier read the line never
  # reaches the parent.
  def test_a_fork_child_with_a_replaced_stderr_does_not_forward_a_password
    out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      pid = fork do
        $stderr = StringIO.new
        ENV["DATABASE_URL"] = "postgres://u:Zq7xK9wPlm@h/db"
        STDERR.puts "diag Zq7xK9wPlm end"
        ENV.delete("DATABASE_URL")
        Mutineer::OutputFilter.uninstall
        exit!(0)
      end
      Process.waitpid(pid)
      Mutineer::OutputFilter.uninstall
    end

    refute_includes out + err, "Zq7xK9wPlm"
  end

  # The fixture of #579: a test writes to the real descriptor, then captures
  # `$stderr` and asserts it is empty. In a plain run it passes, so every
  # covered mutant survives. Before the fix, the mutant child's copier wrote
  # the line into the capture, and each mutant was a false kill.
  def test_a_line_on_the_real_stderr_does_not_kill_a_surviving_mutant
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "calc.rb"), "class Calc; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "calc_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calc"
        class CalcTest < Minitest::Test
          def test_add
            Calc.new.add(1, 2)
            _out, err = capture_io do
              STDERR.puts "to the real descriptor" # the constant, not $stderr
              sleep 0.3
            end
            assert_empty err
          end
        end
      RUBY
      out, err, status = mutineer("run", "calc.rb", "--test", "calc_test.rb", "--jobs", "1", "--format", "json",
                                  chdir: proj, env: {})

      summary = JSON.parse(out).fetch("summary")
      assert_equal 0, summary.fetch("killed"), "#{out}\n#{err}\nexit #{status.exitstatus}"
      assert_operator summary.fetch("survived"), :>, 0
    end
  end

  # A grandchild that inherits the pipe must not make uninstall wait the way
  # the old daemon drain waited out DRAIN_GRACE (#341).
  def test_uninstall_does_not_wait_on_a_pipe_a_grandchild_holds
    Mutineer::OutputFilter.install(streams: [:stderr])
    pid = fork { sleep 30 }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Mutineer::OutputFilter.uninstall
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 0.5
  ensure
    if pid
      Process.kill(:KILL, pid) rescue nil
      Process.waitpid(pid) rescue nil
    end
  end

  def test_a_failed_install_closes_the_pipes_it_opened
    opened = []
    pipe = IO.method(:pipe)
    IO.stub(:pipe, ->(*args) {
      pair = pipe.call(*args)
      opened.concat(pair)
      pair
    }) do
      Mutineer::OutputFilter.stub(:stream_io, lambda { |name|
        raise IOError, "closed" if name == :stdout

        STDERR
      }) do
        assert_equal :failed, Mutineer::OutputFilter.install(streams: [:stderr, :stdout])
      end
    end

    refute_empty opened
    opened.each { |io| assert_predicate io, :closed? }
    refute Mutineer::OutputFilter.installed?
  end

  def test_install_twice_starts_one_copier
    assert_equal :started, Mutineer::OutputFilter.install
    assert_equal :already, Mutineer::OutputFilter.install
  ensure
    Mutineer::OutputFilter.uninstall
    refute Mutineer::OutputFilter.installed?
  end

  def test_cli_redacts_boot_stdio_a_fork_and_a_spawned_child
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "calc.rb"), "class Calc; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "calc_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calc"
        class CalcTest < Minitest::Test
          def test_add
            STDERR.puts "child-err s3cret tail"
            system(#{RbConfig.ruby.inspect}, "-e", 'STDERR.puts "spawn-err s3cret tail"')
            assert_equal 3, Calc.new.add(1, 2)
          end
        end
      RUBY
      File.write(File.join(proj, "boot.rb"), <<~RUBY)
        STDERR.puts "boot-err s3cret tail"
        STDOUT.puts "boot-out s3cret tail"
      RUBY
      out, err, status = mutineer("run", "calc.rb", "--test", "calc_test.rb", "--boot", "boot.rb", "--jobs", "1",
                                  chdir: proj, env: { "DATABASE_URL" => "postgres://u:s3cret@h/db" })

      assert_equal 0, status.exitstatus, err
      %w[boot-err boot-out child-err spawn-err].each do |marker|
        assert_includes out + err, "#{marker} [REDACTED] tail", "#{marker} missing from:\n#{out}\n#{err}"
      end
      refute_includes out + err, "s3cret"
    end
  end

  def test_cli_redacts_an_abort_in_the_boot_file
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "calc.rb"), "class Calc; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "calc_test.rb"), "require \"minitest/autorun\"\n")
      File.write(File.join(proj, "boot.rb"), "abort \"aborted s3cret now\"\n")
      _out, err, status = mutineer("run", "calc.rb", "--test", "calc_test.rb", "--boot", "boot.rb",
                                   chdir: proj, env: { "DATABASE_URL" => "postgres://u:s3cret@h/db" })

      refute_equal 0, status.exitstatus
      assert_includes err, "aborted [REDACTED] now"
      refute_includes err, "s3cret"
    end
  end

  def test_cli_redacts_a_password_the_boot_file_assigns
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "calc.rb"), "class Calc; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "calc_test.rb"), <<~RUBY)
        require "minitest/autorun"
        require_relative "calc"
        class CalcTest < Minitest::Test
          def test_add = assert_equal(3, Calc.new.add(1, 2))
        end
      RUBY
      File.write(File.join(proj, "boot.rb"), <<~RUBY)
        ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
        STDERR.puts "assigned s3cret tail"
      RUBY
      _out, err, status = mutineer("run", "calc.rb", "--test", "calc_test.rb", "--boot", "boot.rb", "--jobs", "1",
                                   chdir: proj, env: { "DATABASE_URL" => nil })

      assert_equal 0, status.exitstatus, err
      assert_includes err, "assigned [REDACTED] tail"
      refute_includes err, "s3cret"
    end
  end

  def test_test_command_hides_a_bare_password_from_a_dotenv_file
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, ".env"), "DATABASE_URL=postgres://u:s3cret@h/db\n")
      # An arithmetic mutant, so the run reaches the test command. With no
      # mutant the smoke check is skipped and the command never prints.
      File.write(File.join(proj, "a.rb"), "class A; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "a_test.rb"), "def test_a = 1\n")
      command = "#{RbConfig.ruby} -e 'STDERR.puts %{cmd s3cret tail}; exit 1' %{files}"
      _out, err, status = mutineer("run", "a.rb", "--test", "a_test.rb", "--test-command", command,
                                   chdir: proj, env: { "DATABASE_URL" => nil })

      assert_equal 1, status.exitstatus
      assert_includes err, "cmd [REDACTED] tail"
      refute_includes err, "s3cret"
    end
  end

  # The command's Ruby process assigns the password itself. The tool
  # environment and the dotenv files do not have it. The copier in that
  # process still hides the bare word (#457).
  def test_test_command_hides_a_bare_password_set_only_inside_the_command
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "a.rb"), "class A; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "a_test.rb"), "def test_a = 1\n")
      left = "in"
      right = "command"
      word = left + right
      command = "#{RbConfig.ruby} -e 'ENV[%{DATABASE_URL}] = %{postgres://u:} + %{#{left}} + %{#{right}} + %{@h/db}; STDERR.puts %{only #{word} tail}; exit 1' %{files}"
      _out, err, status = mutineer("run", "a.rb", "--test", "a_test.rb", "--test-command", command,
                                   chdir: proj, env: { "DATABASE_URL" => nil, "RUBYOPT" => nil })

      assert_equal 1, status.exitstatus, err
      assert_includes err, "only [REDACTED] tail"
      refute_includes err, word
    end
  end

  # exec replaces the process. The next Ruby still loads the copier, so a
  # password assigned only there is hidden, and the run finishes.
  def test_test_command_hides_a_password_set_after_exec
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "a.rb"), "class A; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "a_test.rb"), "def test_a = 1\n")
      word = ["ex", "ecuted"].join
      script = File.join(proj, "print_pw.rb")
      File.write(script, [
        'ENV["DATABASE_URL"] = ["postgres://u:", "ex", "ecuted", "@h/db"].join',
        'STDERR.puts "saw " + ["ex", "ecuted"].join + " tail"',
        "exit 1\n"
      ].join("\n"))
      command = "#{RbConfig.ruby} -e 'exec(RbConfig.ruby, ARGV.shift)' #{Shellwords.escape(script)} %{files}"
      _out, err, status = mutineer("run", "a.rb", "--test", "a_test.rb", "--test-command", command,
                                   chdir: proj, env: { "DATABASE_URL" => nil, "RUBYOPT" => nil })

      assert_equal 1, status.exitstatus, err
      assert_includes err, "saw [REDACTED] tail"
      refute_includes err, word
    end
  end

  # The command's Ruby sets a URL the tool does not know, then execs a program
  # that is not Ruby. That program has no copier, so its output is dropped.
  def test_test_command_drops_output_of_a_non_ruby_exec_with_an_unknown_url
    Dir.mktmpdir do |proj|
      File.write(File.join(proj, "a.rb"), "class A; def add(a, b) = a + b; end\n")
      File.write(File.join(proj, "a_test.rb"), "def test_a = 1\n")
      word = ["ex", "ecuted"].join
      code = 'ENV["DATABASE_URL"] = ["postgres://u:", "ex", "ecuted", "@h/db"].join; ' \
             'exec("/bin/sh", "-c", "echo ran > $MARKER; echo saw " + ["ex", "ecuted"].join + " tail >&2; exit 1")'
      command = "#{Shellwords.escape(RbConfig.ruby)} -e #{Shellwords.escape(code)} %{files}"
      marker = File.join(proj, "ran.txt")
      _out, err, status = mutineer("run", "a.rb", "--test", "a_test.rb", "--test-command", command,
                                   chdir: proj, env: { "DATABASE_URL" => nil, "RUBYOPT" => nil, "MARKER" => marker })

      # The program ran (the marker is written before its output) and failed.
      assert_path_exists marker
      assert_equal 1, status.exitstatus, err
      refute_includes err, word
      refute_includes err, "saw"
    end
  end

  # child_env clears every RUBY* key. The copier flag must not bring the
  # tool's own RUBYOPT (`-rbundler/setup` under `bundle exec`) back.
  def test_command_rubyopt_leaves_out_the_tools_rubyopt
    saved = ENV.fetch("RUBYOPT", nil)
    ENV["RUBYOPT"] = "-rbundler/setup -W0"
    rubyopt = Mutineer::ExternalBackend.command_rubyopt

    assert_match(%r{\A-r\S*command_redact\.rb\z}, rubyopt)
    refute_includes rubyopt, "bundler"
  ensure
    saved ? ENV["RUBYOPT"] = saved : ENV.delete("RUBYOPT")
  end

  # Ruby splits RUBYOPT at whitespace and has no escape. A copier path with a
  # space is reached through a symlink, and a Ruby child still loads it.
  def test_command_rubyopt_reaches_a_copier_path_with_a_space
    Dir.mktmpdir do |tmp|
      dir = File.join(tmp, "has space")
      Dir.mkdir(dir)
      File.write(File.join(dir, "command_redact.rb"), "puts 'copier loaded'\n")
      rubyopt = Mutineer::ExternalBackend.command_rubyopt(dir)

      refute_match(/\s/, rubyopt)
      out, status = Open3.capture2e({ "RUBYOPT" => rubyopt }, RbConfig.ruby, "-e", "1")
      assert_predicate status, :success?, out
      assert_includes out, "copier loaded"
    end
  end

  # Each ENV method that can set a URL records it, in this process and in a
  # fork child that did not replace $stderr (#727).
  def test_a_url_set_and_removed_through_any_env_method_is_hidden
    setters = {
      store: ->(url) { ENV.store("DATABASE_URL", url) },
      update: ->(url) { ENV.update("DATABASE_URL" => url) },
      merge: ->(url) { ENV.merge!("DATABASE_URL" => url) },
      replace: ->(url) { ENV.replace(ENV.to_h.merge("DATABASE_URL" => url)) }
    }
    print_removed = lambda do |name, set|
      set.call("postgres://u:#{name}Zq7xK9@h/db")
      ENV.delete("DATABASE_URL")
      STDERR.puts "#{name} #{name}Zq7xK9 tail"
    end
    _out, err = captured do
      Mutineer::OutputFilter.install(streams: [:stderr])
      setters.each { |name, set| print_removed.call(name, set) }
      Process.wait(fork do
        print_removed.call(:child, setters[:store])
        exit!(0)
      end)
    end

    [*setters.keys, :child].each { |name| assert_includes err, "#{name} [REDACTED] tail" }
    refute_includes err, "Zq7xK9"
  end

  def test_a_ractor_can_set_a_database_url
    out, status = run_with_copier(<<~RUBY)
      ractor = Ractor.new { ENV["DATABASE_URL"] = "postgres://u:pw@h/db" }
      puts ractor.respond_to?(:value) ? ractor.value : ractor.take
    RUBY

    assert_predicate status, :success?, out
    assert_includes out, "postgres://u:pw@h/db"
  end

  # The handler runs between any two steps of the main thread's own recording.
  def test_a_url_set_in_a_signal_handler_is_recorded
    out, status = run_with_copier(<<~RUBY)
      set = []
      trap("USR1") { set << (ENV["DATABASE_URL"] = "postgres://u:trap\#{set.size}@h/db") }
      sender = fork { loop { sleep 0.0005; Process.kill("USR1", Process.ppid) } }
      count = 0
      ENV["DATABASE_URL"] = "postgres://u:main\#{count += 1}@h/db" until set.size >= 300
      Process.kill("KILL", sender)
      Process.wait(sender)
      trap("USR1", "IGNORE")
      puts "lost: \#{(set - Mutineer::OutputFilter.seen_urls).size}"
    RUBY

    assert_predicate status, :success?, out
    assert_equal "lost: 0\n", out
  end

  # --test-command loads the copier in the app's Ruby. Before 3.4 that Ruby
  # has no Ractor.main?, and a failed install would print the password (#727).
  def test_command_redact_hides_a_password_on_a_ruby_without_ractor_main_predicate
    code = <<~RUBY
      Ractor.singleton_class.send(:undef_method, :main?) if Ractor.respond_to?(:main?)
      require #{File.join(LIB, "mutineer", "command_redact.rb").dump}
      ENV["DATABASE_URL"] = "postgres://u:s3cret@h/db"
      puts "saw s3cret tail"
    RUBY
    out, status = Open3.capture2e({ "DATABASE_URL" => nil, "RUBYOPT" => nil }, RbConfig.ruby, "-e", code)

    assert_predicate status, :success?, out
    assert_includes out, "saw [REDACTED] tail"
  end

  # A command started from a deleted directory must still start.
  def test_command_redact_starts_when_the_working_directory_is_gone
    Dir.mktmpdir do |tmp|
      gone = File.join(tmp, "gone")
      Dir.mkdir(gone)
      code = "Dir.rmdir(Dir.pwd); require #{File.join(LIB, 'mutineer', 'command_redact.rb').dump}; puts :started"
      out, status = Open3.capture2e(RbConfig.ruby, "-e", code, chdir: gone)

      assert_predicate status, :success?, out
      assert_includes out, "started"
    end
  end

  # Runs `code` in a new Ruby with the copier on stderr.
  def run_with_copier(code)
    start = "Mutineer::OutputFilter.install(streams: [:stderr])\n"
    Open3.capture2e(RbConfig.ruby, "-W0", "-I", LIB, "-rmutineer/output_filter", "-e", start + code)
  end

  def captured
    real_out = STDOUT.dup
    real_err = STDERR.dup
    out_r, out_w = IO.pipe
    err_r, err_w = IO.pipe
    out_w.sync = true
    err_w.sync = true
    STDOUT.reopen(out_w)
    STDERR.reopen(err_w)
    yield
    Mutineer::OutputFilter.uninstall
    [read_ready(out_r), read_ready(err_r)]
  ensure
    Mutineer::OutputFilter.uninstall
    STDOUT.reopen(real_out) if real_out && !real_out.closed?
    STDERR.reopen(real_err) if real_err && !real_err.closed?
    [real_out, real_err, out_w, err_w, out_r, err_r].compact.each do |io|
      io.close unless io.closed?
    end
  end

  def read_ready(io)
    return "" if io.nil? || io.closed?

    got = +""
    loop do
      chunk = io.read_nonblock(4096, exception: false)
      break if chunk.nil? || chunk == :wait_readable

      got << chunk
    end
    got
  end

  def mutineer(*args, chdir:, env:)
    Open3.capture3(env, RbConfig.ruby, "-I#{LIB}", BIN, *args, chdir: chdir)
  end
end
