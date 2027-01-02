# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "tmpdir"
require "fileutils"
require "json"
require "shellwords"

# #27 (U4/U5): end-to-end for the external --test-command backend. Drives the real
# bin against copied fixtures, using `ruby <test_file>` as the app's suite (the
# fixture tests `require "minitest/autorun"`, so they exit 0 on pass / 1 on fail —
# exactly the external contract). No real Rails app needed in CI.
class RunnerExternalTest < Minitest::Test
  ROOT     = File.expand_path("..", __dir__)
  BIN      = File.join(ROOT, "bin", "mutineer")
  FIXTURES = File.expand_path("fixtures", __dir__)
  RUBY     = RbConfig.ruby

  def mutineer(*args, chdir:, env: {})
    Open3.capture3(env, RUBY, "-I#{File.join(ROOT, 'lib')}", BIN, *args, chdir: chdir)
  end

  def with_project(test_file)
    Dir.mktmpdir("mutineer-ext-proj") do |proj|
      %w[calculator.rb].each { |f| FileUtils.cp(File.join(FIXTURES, f), File.join(proj, f)) }
      FileUtils.cp(File.join(FIXTURES, test_file), File.join(proj, test_file))
      yield proj
    end
  end

  # Strong suite kills all 6 arithmetic mutants -> 100%, exit 0. Confirms no
  # in-process boot happened and the upper-bound disclosure is printed.
  def test_strong_suite_scores_100
    with_project("calculator_strong_test.rb") do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, "stdout:#{out}\nstderr:#{err}"
      assert_match(/100(\.0)?%/, out)
      assert_match(/upper bound/, err)
      assert_includes err, "Only exit 1 counts as a kill"
      refute_includes err, "no Minitest or RSpec summary line"
      assert_match(%r{\[mutineer\] \d+/\d+ mutants \(\d+%\)}, err,
                   "external backend must emit progress on stderr")
    end
  end

  # #616: the command runs one at a time, so it is always worker 0.
  def test_the_command_sees_worker_0
    with_project("calculator_strong_test.rb") do |proj|
      code = 'File.write("worker.log", ENV["MUTINEER_WORKER"].inspect + "\\n", mode: "a")'
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--threshold", "0",
                                   "--test-command", "#{RUBY} -e #{Shellwords.escape(code)} %{files}",
                                   chdir: proj, env: { "MUTINEER_WORKER" => "7" })
      assert_equal 0, status.exitstatus, err
      assert_equal ['"0"'], File.readlines(File.join(proj, "worker.log"), chomp: true).uniq
    end
  end

  # #495: --test-command has no boot and no coverage phase. The clean run is
  # the clean check, and each mutant's seconds is its command run.
  def test_timing_has_no_boot_or_coverage_phase
    with_project("calculator_strong_test.rb") do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json",
                                  "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, err
      doc = JSON.parse(out)
      timing = doc.fetch("timing")
      # Hash equality also fails when a key is missing: a null phase stays a key.
      assert_equal({ "boot_seconds" => nil, "coverage_seconds" => nil }, timing.slice("boot_seconds", "coverage_seconds"))
      %w[clean_check_seconds mutants_seconds total_seconds].each { |k| assert_kind_of Numeric, timing[k], k }
      assert_operator timing["total_seconds"], :>=, timing["mutants_seconds"]
      refute_empty doc["killed"]
      doc["killed"].each { |entry| assert_kind_of Numeric, entry["seconds"], entry["id"] }
    end
  end

  # Weak suite: 2 of 6 arithmetic mutants survive -> 66.7%. Threshold defaults to
  # 0 so exit stays 0; survivors are reported.
  def test_weak_suite_reports_survivors
    with_project("calculator_weak_test.rb") do |proj|
      out, _err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_match(/66\.7%/, out)
    end
  end

  # #303: with LC_ALL=C Ruby reads the source as US-ASCII. A non-ASCII line
  # must still be mutated and scored through --test-command.
  def test_non_ascii_source_scores_under_an_ascii_locale
    with_project("calculator_weak_test.rb") do |proj|
      path = File.join(proj, "calculator.rb")
      File.write(path, File.read(path).sub("    a + b\n", "    a + b # caf\u00e9\n"))
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_weak_test.rb",
                                  "--test-command", "#{RUBY} %{files}", chdir: proj,
                                  env: { "LC_ALL" => "C", "LANG" => nil })
      assert_equal 0, status.exitstatus, err.b
      assert_includes out.b, "66.7%"
    end
  end

  def test_external_runner_writes_the_mutant_with_the_declared_source_encoding
    Dir.mktmpdir("mutineer-latin1-external") do |dir|
      src = File.join(dir, "encoding_calc.rb")
      File.binwrite(src, <<~RUBY.encode(Encoding::ISO_8859_1))
        # encoding: ISO-8859-1
        class Latin1ExternalEncodingExample
          def value
            # caf\u00E9
            'caf\u00E9'.upcase
          end
        end
      RUBY

      original = File.binread(src)
      parsed_source = Mutineer::Parser.parse_file(src).source.source
      subject = Mutineer::Project.discover([src]).first
      mutation = Mutineer::Mutators::CallToReceiver.new.mutations_for(subject, parsed_source).first
      expected = mutation.apply(parsed_source).b
      external_run = lambda do |*_args, **_kwargs|
        assert_equal expected, File.binread(src)
        Mutineer::Result.killed
      end

      result = Mutineer::ExternalBackend.stub(:run, external_run) do
        Mutineer::Runner.run_external(subject, mutation, "unused", [],
                                      timeout: 30, verbose: false, check_summary: false)
      end

      assert_predicate result, :killed?
      assert_equal original, File.binread(src), "external execution must restore the source bytes"
    end
  end

  def test_latin1_source_mutation_runs_through_external_backend
    skip "external process groups are unavailable on Windows" if Gem.win_platform?

    Dir.mktmpdir("mutineer-latin1-external") do |dir|
      src = File.join(dir, "encoding_calc.rb")
      test = File.join(dir, "encoding_calc_test.rb")
      File.binwrite(src, <<~RUBY.encode(Encoding::ISO_8859_1))
        # encoding: ISO-8859-1
        class Latin1ExternalEncodingExample
          def value
            # caf\u00E9
            'caf\u00E9'.upcase
          end
        end
      RUBY
      File.write(test, <<~RUBY)
        require "minitest/autorun"
        require_relative "encoding_calc"

        class Latin1ExternalEncodingExampleTest < Minitest::Test
          def test_value
            assert_equal "CAF\u00C9", Latin1ExternalEncodingExample.new.value.encode(Encoding::UTF_8)
          end
        end
      RUBY

      parsed_source = Mutineer::Parser.parse_file(src).source.source
      subject = Mutineer::Project.discover([src]).first
      mutation = Mutineer::Mutators::CallToReceiver.new.mutations_for(subject, parsed_source).first

      result = Mutineer::Runner.run_external(subject, mutation, "#{RUBY} %{files}", [test],
                                             timeout: 30, verbose: false, check_summary: true)

      assert_predicate result, :killed?, "expected killed, got #{result.status} (#{result.details})"
      assert_equal parsed_source, Mutineer::Parser.parse_file(src).source.source,
                   "external execution must restore the original source bytes"
    end
  end

  # The working tree is intact after a run — no mutated bytes, no leftover backup.
  def test_source_restored_after_run
    with_project("calculator_strong_test.rb") do |proj|
      original = File.binread(File.join(proj, "calculator.rb"))
      mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
               "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal original, File.binread(File.join(proj, "calculator.rb"))
      assert_empty Dir.glob(File.join(proj, "*.mutineer-backup"))
    end
  end

  # #99: a second external run must refuse while the first owns the source.
  def test_second_run_refuses_while_first_owns_source
    with_project("calculator_strong_test.rb") do |proj|
      path = File.join(proj, "calculator.rb")
      original = File.binread(path)
      rd_ready, wr_ready = IO.pipe
      rd_resume, wr_resume = IO.pipe
      pid = fork do
        rd_ready.close
        wr_resume.close
        Mutineer::FileSwap.with(path, original) do
          wr_ready.write("1")
          wr_ready.close
          rd_resume.read(1)
        end
        exit! 0
      end
      wr_ready.close
      rd_resume.close
      rd_ready.read(1)
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj)
      wr_resume.write("1")
      wr_resume.close
      wait_child(pid)
      assert_equal 3, status.exitstatus, err
      assert_match(/another mutineer run owns/, err)
      assert_equal original, File.binread(path)
    end
  end

  # A command that fails on the UNMUTATED tree is a broken environment: abort
  # before scoring (exit 3), name the diagnosis, run zero mutants.
  def test_smoke_failure_aborts
    with_project("calculator_strong_test.rb") do |proj|
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                  "--test-command", "#{RUBY} -e exit(1) %{files}", chdir: proj)
      assert_equal 3, status.exitstatus
      assert_match(/unmutated suite is not green/, err)
      refute_match(/mutation score/i, out)
    end
  end

  # #292: the clean run prints a Minitest summary, so a mutant run that exits 1
  # with no summary (the mutant crashed the suite at load) scores error, not
  # killed. The wrapper runs the suite on the clean tree and crashes otherwise.
  def test_exit_one_without_summary_scores_error_after_summary_smoke
    with_project("calculator_strong_test.rb") do |proj|
      original = File.read(File.join(proj, "calculator.rb"))
      wrapper = File.join(proj, "wrapper.rb")
      File.write(wrapper, <<~RUBY)
        exit 1 unless File.read(#{File.join(proj, 'calculator.rb').dump}) == #{original.dump}
        load ARGV.fetch(0)
      RUBY
      out, err, = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json",
                           "--test-command", "#{RUBY} #{wrapper} %{files}", chdir: proj)
      summary = JSON.parse(out).fetch("summary")
      assert_equal 0, summary.fetch("killed"), err
      assert_equal 6, summary.fetch("errored"), err
      refute_includes err, "no Minitest or RSpec summary line"
    end
  end

  # #515, AE1: the clean run prints its summary at a line start, so each
  # mutant run needs one there. A mutant run whose only failing summary is in
  # a Minitest -v test name scores error, with the reason, not killed.
  def test_failing_summary_away_from_a_line_start_scores_error
    with_project("calculator_strong_test.rb") do |proj|
      original = File.read(File.join(proj, "calculator.rb"))
      wrapper = File.join(proj, "wrapper.rb")
      File.write(wrapper, <<~RUBY)
        unless File.read(#{File.join(proj, 'calculator.rb').dump}) == #{original.dump}
          puts "FakeTest#test_x = 9 runs, 9 assertions, 1 failures, 0 errors, 0 skips = 0.00 s = ."
          puts "2 runs, 2 assertions, 0 failures, 0 errors, 0 skips"
          exit 1
        end
        load ARGV.fetch(0)
      RUBY
      out, err, = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json",
                           "--test-command", "#{RUBY} #{wrapper} %{files}", chdir: proj)
      doc = JSON.parse(out)
      assert_equal 0, doc.dig("summary", "killed"), err
      assert_equal 6, doc.dig("summary", "errored"), err
      doc.fetch("no_verdict").each { |row| assert_includes row["details"], "not at the start of a line" }
    end
  end

  # #515, AE2: a wrapper that puts a prefix before each line leaves no
  # summary at a line start, so matching stays at any position and each
  # failing test still kills.
  def test_wrapper_that_prefixes_each_line_still_kills
    with_project("calculator_strong_test.rb") do |proj|
      wrapper = File.join(proj, "prefix.rb")
      File.write(wrapper, <<~RUBY)
        require "open3"
        out, status = Open3.capture2e(RbConfig.ruby, *ARGV)
        out.each_line { |line| print "app | \#{line}" }
        exit status.exitstatus
      RUBY
      out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json",
                                  "--test-command", "#{RUBY} #{wrapper} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 6, JSON.parse(out).dig("summary", "killed"), err
      refute_includes err, "no Minitest or RSpec summary line"
    end
  end

  # #516, AE3: a real chain, `weak suite && strong suite`. A stand-in for
  # SimpleCov's minimum_coverage gate runs after the first suite: on a
  # mutated tree it prints SimpleCov's gate message and exits 2, as SimpleCov
  # does in Minitest.after_run. The weak suite kills 4 of the 6 mutants. The
  # other 2 pass it, the gate stops the chain, and the strong suite, which
  # would kill them, never runs: error, not survived.
  def test_simplecov_gate_that_stops_a_chain_of_suites_scores_error
    with_project("calculator_strong_test.rb") do |proj|
      FileUtils.cp(File.join(FIXTURES, "calculator_weak_test.rb"), proj)
      calc = File.join(proj, "calculator.rb")
      gate = File.join(proj, "coverage_gate.rb")
      File.write(gate, <<~RUBY)
        require "minitest"
        Minitest.after_run do
          next if File.read(#{calc.dump}) == #{File.read(calc).dump}

          puts "SimpleCov failed with exit 2 due to a coverage related error"
          exit 2
        end
      RUBY
      chain = File.join(proj, "chain.rb")
      File.write(chain, <<~RUBY)
        system(RbConfig.ruby, "-r", #{gate.dump}, #{File.join(proj, 'calculator_weak_test.rb').dump}) || exit($?.exitstatus)
        system(RbConfig.ruby, #{File.join(proj, 'calculator_strong_test.rb').dump}) || exit($?.exitstatus)
      RUBY
      out, err, = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "--format", "json",
                           "--test-command", "#{RUBY} #{chain} %{files}", chdir: proj)
      doc = JSON.parse(out)
      assert_equal 4, doc.dig("summary", "killed"), err
      assert_equal 0, doc.dig("summary", "survived"), err
      assert_equal 2, doc.dig("summary", "errored"), err
      doc.fetch("no_verdict").each do |row|
        assert_includes row["details"], "printed 1 summary line where the clean run printed 2, after a SimpleCov coverage gate"
      end
    end
  end

  # #292: a clean run with no summary line keeps the exit-code rule and says so once.
  def test_no_summary_on_clean_run_warns_once
    with_project("calculator_strong_test.rb") do |proj|
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} -e exit(0) %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.scan("no Minitest or RSpec summary line").size, err
    end
  end

  # #338: an order-dependent suite (fixtures/order_dependent) under a command
  # with no fixed seed. Mutineer cannot see the fixture's own default seed, so
  # it warns once, names the seed, and still scores the run.
  def test_random_order_on_clean_run_warns_once
    with_order_dependent_project do |proj|
      out, err, status = mutineer("run", "ledger.rb", "--test", "ledger_test.rb", "--format", "json",
                                  "--test-command", "#{RUBY} %{files}", chdir: proj, env: { "SEED" => nil, "TESTOPTS" => nil })
      assert_equal 0, status.exitstatus, err
      assert_equal 1, err.scan("printed a Minitest seed (1)").size, err
      assert_includes err, "set SEED=1 before the mutineer command"
      assert_equal 1, JSON.parse(out).dig("summary", "killed"), err
    end
  end

  # #338: SEED in Mutineer's environment fixes the order for the clean run and
  # every mutant run, so no warning prints and the verdict is the same.
  def test_fixed_seed_on_clean_run_does_not_warn
    with_order_dependent_project do |proj|
      out, err, status = mutineer("run", "ledger.rb", "--test", "ledger_test.rb", "--format", "json",
                                  "--test-command", "#{RUBY} %{files}", chdir: proj, env: { "SEED" => "1", "TESTOPTS" => nil })
      assert_equal 0, status.exitstatus, err
      refute_includes err, "seed (1)"
      assert_equal 1, JSON.parse(out).dig("summary", "killed"), err
    end
  end

  # #338: the fixture really depends on order. Seed 2 runs test_total first,
  # so the clean run fails and the run stops before scoring.
  def test_order_dependent_fixture_fails_in_another_order
    with_order_dependent_project do |proj|
      _out, err, status = mutineer("run", "ledger.rb", "--test", "ledger_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: { "SEED" => "2", "TESTOPTS" => nil })
      assert_equal 3, status.exitstatus, err
      assert_match(/unmutated suite is not green/, err)
    end
  end

  # Copies the order-dependent fixture into a temp project.
  def with_order_dependent_project
    Dir.mktmpdir("mutineer-ext-order") do |proj|
      FileUtils.cp(Dir.glob(File.join(FIXTURES, "order_dependent", "*.rb")), proj)
      yield proj
    end
  end

  # PR #183 review: --test-command never reads --timeout, so it says so.
  def test_timeout_flag_warns_that_it_has_no_effect
    with_project("calculator_strong_test.rb") do |proj|
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--timeout", "30", "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_includes err, "--timeout has no effect with --test-command"
      refute_includes err, "--capture-timeout"

      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--cache-dir", "tmp/c", "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_includes err, "--cache-dir has no effect with --test-command"
    end
  end

  # The environment of a `mutineer` command where the user set no load
  # variable. Under `bundle exec rake`, Bundler's own values are in ENV.
  NO_LOAD_ENV = { "RUBYLIB" => nil, "RUBYOPT" => nil, "BUNDLER_ORIG_RUBYLIB" => nil,
                  "BUNDLER_ORIG_RUBYOPT" => nil }.freeze

  # A project whose test requires `probe_helper`, a file only in support/.
  # The test appends its RUBYLIB to rubylib.log on every spawn (#535).
  def with_load_path_project
    with_project("calculator_strong_test.rb") do |proj|
      FileUtils.mkdir_p(File.join(proj, "support"))
      File.write(File.join(proj, "support", "probe_helper.rb"), "PROBE_HELPER = true\n")
      log = File.join(proj, "rubylib.log")
      test = File.join(proj, "calculator_strong_test.rb")
      File.write(test, "File.open(#{log.dump}, \"a\") { |f| f.puts(ENV[\"RUBYLIB\"].to_s) }\n" \
                       "require \"probe_helper\"\n#{File.read(test)}")
      yield proj, log
    end
  end

  # The RUBYLIB entries each spawn saw, one list per spawn.
  def rubylib_entries(log)
    File.readlines(log).map { |line| line.chomp.split(File::PATH_SEPARATOR) }
  end

  # #535: --test-command gets the load_path directories in RUBYLIB, for the
  # smoke run and every mutant run, from the flag and from the file key.
  def test_load_path_reaches_the_test_command_in_rubylib
    [["-I", "support"], []].each do |flag|
      with_load_path_project do |proj, log|
        File.write(File.join(proj, ".mutineer.yml"), "load_path: support\n") if flag.empty?
        out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", *flag,
                                    "--format", "json", "--test-command", "#{RUBY} %{files}", chdir: proj,
                                    env: NO_LOAD_ENV)
        assert_equal 0, status.exitstatus, err
        refute_includes err, "has no effect with --test-command"
        doc = JSON.parse(out)
        assert_equal 6, doc.dig("summary", "killed"), err
        assert_equal 0, doc.dig("summary", "survived"), err
        spawns = rubylib_entries(log)
        assert_equal 7, spawns.size, "the smoke run and six mutant runs"
        support = File.realpath(File.join(proj, "support"))
        spawns.each do |entries|
          assert(entries.any? { |e| File.realpath(e) == support }, entries.inspect)
        end
      end
    end
  end

  # #535: the first directory written wins, as with -I.
  def test_load_path_order_is_kept_in_rubylib
    with_project("calculator_strong_test.rb") do |proj|
      %w[a b].each do |dir|
        FileUtils.mkdir_p(File.join(proj, dir))
        File.write(File.join(proj, dir, "shared_name.rb"), "SHARED_FROM = #{dir.dump}\n")
      end
      log = File.join(proj, "from.log")
      test = File.join(proj, "calculator_strong_test.rb")
      File.write(test, "require \"shared_name\"\nFile.write(#{log.dump}, SHARED_FROM)\n#{File.read(test)}")
      [%w[a b], %w[b a]].each do |first, second|
        _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                     "-I", first, "-I", second, "--test-command", "#{RUBY} %{files}",
                                     chdir: proj, env: NO_LOAD_ENV)
        assert_equal 0, status.exitstatus, err
        assert_equal first, File.read(log)
      end
    end
  end

  # #535: RUBYLIB takes a directory with a space in its name.
  def test_load_path_with_a_space_reaches_the_test_command
    with_load_path_project do |proj, log|
      FileUtils.mv(File.join(proj, "support"), File.join(proj, "my support"))
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "-I", "my support",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: NO_LOAD_ENV)
      assert_equal 0, status.exitstatus, err
      assert(rubylib_entries(log).all? { |entries| entries.any? { |e| e.end_with?("/my support") } })
    end
  end

  # #535, #100: the tool's and the user's RUBYLIB and RUBYOPT never reach the
  # command, with and without load_path.
  def test_parent_load_variables_do_not_reach_the_test_command
    with_load_path_project do |proj, log|
      opt_log = File.join(proj, "rubyopt.log")
      test = File.join(proj, "calculator_strong_test.rb")
      File.write(test, "File.open(#{opt_log.dump}, \"a\") { |f| f.puts(ENV[\"RUBYOPT\"].to_s) }\n#{File.read(test)}")
      env = NO_LOAD_ENV.merge("RUBYLIB" => "/tool/lib", "RUBYOPT" => "-I/tool/opt")
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "-I", "support",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: env)
      assert_equal 0, status.exitstatus, err
      rubylib_entries(log).each do |entries|
        assert(entries.any? { |e| e.end_with?("/support") }, entries.inspect)
        refute_includes entries, "/tool/lib"
      end
      File.readlines(opt_log).each { |line| refute_includes line, "/tool/opt" }

      File.write(log, "")
      File.write(test,
                 File.read(test).sub("require \"probe_helper\"\n", ""))
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: env)
      assert_equal 0, status.exitstatus, err
      rubylib_entries(log).each { |entries| refute_includes entries, "/tool/lib" }
    end
  end

  # The exit-2 line for entries --test-command cannot use (#581).
  def unusable_load_path_line(entries, origin)
    "mutineer: --test-command cannot use these load_path entries: #{entries} (#{origin}). " \
      "Each must be a directory with no \"#{File::PATH_SEPARATOR}\" in its path: fix a mistyped path, " \
      "and pass -I inside the test command for a path RUBYLIB cannot hold."
  end

  # True when no test command ran: the test appends to the log on each spawn.
  def no_spawn?(log)
    !File.exist?(log) || File.empty?(log)
  end

  # #581: an entry --test-command cannot use exits 2 before the command runs,
  # also under --dry-run. The other backends still exit 2 for a missing directory.
  def test_unusable_load_path_entry_exits_two
    with_load_path_project do |proj, log|
      File.write(File.join(proj, ".mutineer.yml"), "load_path: [no/such/dir, support]\n")
      missing = File.join(File.realpath(proj), "no/such/dir")
      [[], ["--dry-run"]].each do |extra|
        _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", *extra,
                                     "--test-command", "#{RUBY} %{files}", chdir: proj, env: NO_LOAD_ENV)
        assert_equal 2, status.exitstatus, err
        assert_includes err, unusable_load_path_line(missing, "load_path in .mutineer.yml")
        refute_includes err, "Mutineer 2.0"
        assert no_spawn?(log), "the test command must not run"
      end

      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", chdir: proj,
                                   env: NO_LOAD_ENV)
      assert_equal 2, status.exitstatus, err
      assert_includes err, "mutineer: not a directory: #{missing}"
    end
  end

  # #581: RUBYLIB cannot hold a path with the separator in it, so
  # --test-command exits 2. An in-process run takes the directory.
  def test_load_path_with_the_path_separator_exits_two
    with_load_path_project do |proj, log|
      odd = "a#{File::PATH_SEPARATOR}b"
      FileUtils.mkdir_p(File.join(proj, odd))
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "-I", "support", "-I", odd,
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: NO_LOAD_ENV)
      assert_equal 2, status.exitstatus, err
      assert_includes err, unusable_load_path_line(File.join(File.realpath(proj), odd), "--load-path")
      assert no_spawn?(log), "the test command must not run"

      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "-I", "support", "-I", odd, chdir: proj, env: NO_LOAD_ENV)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "cannot use these load_path entries"
    end
  end

  # #581: each kind of unusable entry exits 2 under --test-command, in a run
  # and a dry run, names the entry, and starts no command. A directory with a
  # space is usable, so the rule is the kind, not any odd path.
  def test_each_unusable_load_path_kind_exits_two_before_the_command_runs
    with_load_path_project do |proj, log|
      root = File.realpath(proj)
      odd = "a#{File::PATH_SEPARATOR}b"
      FileUtils.mkdir_p(File.join(proj, odd))
      FileUtils.mkdir_p(File.join(proj, "my dir"))
      kinds = {
        "no/such/dir" => File.join(root, "no/such/dir"),
        "calculator.rb" => File.join(root, "calculator.rb"),
        odd => File.join(root, odd),
        "~nosuchuser581/lib" => "~nosuchuser581/lib"
      }
      kinds.each do |entry, shown|
        [[], ["--dry-run"]].each do |extra|
          _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                       "-I", "support", "-I", entry, *extra,
                                       "--test-command", "#{RUBY} %{files}", chdir: proj, env: NO_LOAD_ENV)
          assert_equal 2, status.exitstatus, "#{entry} #{extra}: #{err}"
          assert_includes err, unusable_load_path_line(shown, "--load-path"), entry
          assert no_spawn?(log), "#{entry} #{extra}: the test command must not run"
        end
      end

      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "-I", "support", "-I", "my dir", "--dry-run",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: NO_LOAD_ENV)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "cannot use these load_path entries"
    end
  end

  # #645: a library call skips CLI.validate_paths!, so Runner.execute raises
  # for an unusable entry before the command runs, not run with fewer paths.
  def test_a_library_call_with_an_unusable_load_path_raises
    with_load_path_project do |proj, log|
      config = Mutineer::Config.new(sources: [File.join(proj, "calculator.rb")], tests: [File.join(proj, "calculator_strong_test.rb")],
                                    project_root: proj, test_command: "#{RUBY} %{files}",
                                    extra_load_paths: ["support", "no/such/dir"])
      error = assert_raises(ArgumentError) { capture_subprocess_io { Mutineer::Runner.execute(config) } }
      assert_includes error.message, "--test-command cannot use these load_path entries: "
      assert error.message.end_with?("/no/such/dir"), error.message
      assert no_spawn?(log), "the test command must not run"
    end
  end

  # A test file that requires a missing file, for the smoke-check hints.
  def with_missing_file_project(body = "require \"nope_535\"\n")
    with_project("calculator_strong_test.rb") do |proj|
      test = File.join(proj, "calculator_strong_test.rb")
      File.write(test, body + File.read(test))
      yield proj
    end
  end

  # #535: a missing file names the dropped load variable in the first
  # sentence of the smoke error, never its value.
  def test_smoke_check_names_a_missing_file_and_a_dropped_rubylib
    with_missing_file_project do |proj|
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj,
                                   env: NO_LOAD_ENV.merge("RUBYLIB" => "test/support"))
      assert_equal 3, status.exitstatus, err
      first = err.split("--- last output ---").first
      assert_includes first, "the suite could not load a file (cannot load such file -- nope_535); " \
                             "--test-command does not pass your RUBYLIB to the command; if the missing file is in a " \
                             "directory set there, add that directory to load_path: in .mutineer.yml, or pass " \
                             "-I DIR to mutineer (it replaces that list), see #{Mutineer::DaemonClient::LOAD_PATH_GUIDE}; " \
                             "the unmutated suite is not green"
      refute_includes err, "test/support"

      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj, env: NO_LOAD_ENV)
      assert_equal 3, status.exitstatus, err
      assert_includes err, "UNMUTATED source — the suite could not load a file (cannot load such file -- nope_535); " \
                           "the unmutated suite is not green"
    end
  end

  # #535: a red smoke check for another reason keeps the generic hint.
  def test_smoke_check_without_a_missing_file_keeps_the_generic_hint
    with_project("calculator_strong_test.rb") do |proj|
      test = File.join(proj, "calculator_strong_test.rb")
      File.write(test, File.read(test).sub("assert_equal 5,", "assert_equal 6,"))
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj,
                                   env: NO_LOAD_ENV.merge("RUBYLIB" => "test/support"))
      assert_equal 3, status.exitstatus, err
      assert_includes err, "the unmutated suite is not green"
      refute_includes err, "could not load a file"
    end
  end

  # #535: the check reads the full output, so a LoadError above the last
  # 40 output lines still names the file.
  def test_smoke_check_finds_a_missing_file_above_the_output_tail
    deep = "def deep_535(n) = n.zero? ? require(\"nope_535\") : deep_535(n - 1)\ndeep_535(60)\n"
    with_missing_file_project(deep) do |proj|
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj,
                                   env: NO_LOAD_ENV.merge("RUBYLIB" => "test/support"))
      assert_equal 3, status.exitstatus, err
      first, tail = err.split("--- last output ---")
      refute_includes tail, "cannot load such file", "the LoadError line must be above the tail"
      assert_includes first, "the suite could not load a file (cannot load such file -- nope_535); " \
                             "--test-command does not pass your RUBYLIB to the command;"
    end
  end

  # #535: a wrapper that unsets RUBYLIB drops the load_path directories, and
  # the smoke error says so.
  def test_smoke_check_names_a_wrapper_that_drops_rubylib
    with_load_path_project do |proj, _log|
      wrapper = "sh -c #{Shellwords.escape("unset RUBYLIB; exec #{RUBY} \"$@\"")} sh %{files}"
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb", "-I", "support",
                                   "--test-command", wrapper, chdir: proj, env: NO_LOAD_ENV)
      assert_equal 3, status.exitstatus, err
      first = err.split("--- last output ---").first
      assert_includes first, "the suite could not load a file (cannot load such file -- probe_helper); " \
                             "if it is in a load_path directory: Mutineer passes those directories to the command " \
                             "in RUBYLIB, and a wrapper that unsets RUBYLIB, or a Ruby that the command starts in a " \
                             "container, does not get them (pass -I inside the test command there); the unmutated suite is not green"
    end
  end

  # The child sees PARALLEL_WORKERS=1, DISABLE_SPRING=1 and
  # DISABLE_BOOTSNAP_COMPILE_CACHE=1 on every spawn.
  # A user value is replaced once, not once per mutant.
  def test_test_command_replaces_parallel_workers_and_disables_spring_and_bootsnap_cache
    with_project("calculator_strong_test.rb") do |proj|
      log = File.join(proj, "child-env.log")
      probe = File.join(proj, "probe.rb")
      File.write(probe, <<~RUBY)
        File.open(#{log.dump}, "a") do |file|
          file.puts([ENV["PARALLEL_WORKERS"], ENV["DISABLE_SPRING"], ENV["DISABLE_BOOTSNAP_COMPILE_CACHE"]].inspect)
        end
      RUBY
      _out, err, status = mutineer(
        "run", "calculator.rb", "--test", "calculator_strong_test.rb",
        "--test-command", "#{RUBY} #{probe} %{files}",
        chdir: proj, env: { "PARALLEL_WORKERS" => "8" }
      )
      assert_equal 0, status.exitstatus, "stdout:#{_out}\nstderr:#{err}"
      assert_equal ['["1", "1", "1"]'], File.readlines(log).map(&:strip).uniq
      assert_equal 1, err.scan('PARALLEL_WORKERS was "8"').size
    end
  end

  # KTD-5: --jobs > 1 is forced to 1 with a notice (no per-worker DB isolation yet).
  def test_jobs_forced_to_one
    with_project("calculator_strong_test.rb") do |proj|
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--jobs", "4", "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus
      assert_match(/forcing --jobs 1/, err)
    end
  end

  # #288: --verbose prints the test command's output, which can quote
  # DATABASE_URL.
  def test_verbose_output_hides_the_password
    url = "postgres://u:s3cret@ho st/db"
    saved = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = url
    command = "#{RUBY} -e #{Shellwords.escape('puts ENV.fetch("DATABASE_URL"); exit 1')} %{files}"

    _, err = capture_io { Mutineer::ExternalBackend.run(command, [], timeout: 30, verbose: true) }

    assert_includes err, "[REDACTED]"
    refute_includes err, "s3cret"
  ensure
    ENV["DATABASE_URL"] = saved
  end

  # #392: a mutant that Ruby cannot load is skipped before the file swap, so
  # the command never runs and the source file keeps its text.
  def test_a_mutant_ruby_cannot_load_is_skipped_without_running_the_command
    with_project("calculator_strong_test.rb") do |proj|
      path = File.join(proj, "calculator.rb")
      source = File.read(path)
      subject = Mutineer::Project.discover([path]).find { |s| Mutineer::Mutators::Arithmetic.new.mutations_for(s, source).any? }
      broken = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first.with(replacement: "(")
      marker = File.join(proj, "command_ran")
      command = "#{RUBY} -e #{Shellwords.escape("File.write(#{marker.inspect}, 1)")}"
      result = Mutineer::Runner.run_external(subject, broken, command, [], timeout: 30, verbose: false, check_summary: false)
      assert_predicate result, :skipped?
      refute_path_exists marker, "the command must not run for an invalid mutant"
      assert_equal source, File.read(path)
    end
  end

  MACRO_OPERATORS = %w[macro_removal macro_option_removal].freeze

  # Copies the #397 repro fixture (class_macros.rb) and the given test files.
  def with_class_macros(*test_files)
    Dir.mktmpdir("mutineer-macros") do |proj|
      ["class_macros.rb", *test_files].each { |f| FileUtils.cp(File.join(FIXTURES, f), File.join(proj, f)) }
      yield proj
    end
  end

  def macro_jobs(proj, **options)
    path = File.join(proj, "class_macros.rb")
    config = Mutineer::Config.new(sources: [path], project_root: proj, operators: MACRO_OPERATORS, **options)
    jobs, ignored, source_map, = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(MACRO_OPERATORS))
    [jobs, ignored, source_map, config]
  end

  def class_macro_rows(proj)
    source = File.read(File.join(proj, "class_macros.rb"))
    macro_jobs(proj).first.map do |subject, mutation, id|
      token = source.byteslice(mutation.start_offset...mutation.end_offset).gsub(/\s+/, " ").strip
      { "id" => id, "subject" => subject.qualified_name, "operator" => mutation.operator.to_s, "token" => token }
    end
  end

  def run_class_macros(proj, *tests, command: "#{RUBY} %{files}")
    mutineer("run", "class_macros.rb", *tests.flat_map { |t| ["--test", t] },
             "--operators", MACRO_OPERATORS.join(","), "--test-command", command,
             "--format", "json", "--jobs", "1", chdir: proj)
  end

  def test_macro_mutants_are_killed_by_a_checking_test
    with_class_macros("class_macros_strong_test.rb") do |proj|
      identity = class_macro_rows(proj).map { |row| [row["subject"], row["operator"], row["token"]] }
      assert_equal [
        ["Widget.has_many(:parts)", "macro_option_removal", "dependent: :destroy"],
        ["Widget.has_many(:parts)", "macro_removal", "has_many :parts, dependent: :destroy"],
        ["Widget.validates(:name)", "macro_removal", "validates :name, presence: true"]
      ], identity.sort

      out, err, status = run_class_macros(proj, "class_macros_strong_test.rb")
      assert_equal 0, status.exitstatus, err
      report = JSON.parse(out)
      assert_equal 3, report.dig("summary", "killed")
      assert_equal 0, report.dig("summary", "survived")
      assert_in_delta 100.0, report.dig("summary", "score"), 0.001
      assert_empty report["survivors"]
    end
  end

  def test_macro_mutants_survive_an_unchecking_test
    with_class_macros("class_macros_weak_test.rb") do |proj|
      expected = class_macro_rows(proj)
      out, err, status = run_class_macros(proj, "class_macros_weak_test.rb")
      assert_equal 0, status.exitstatus, err
      report = JSON.parse(out)
      assert_equal 0, report.dig("summary", "killed")
      assert_equal 3, report.dig("summary", "survived")
      assert_in_delta 0.0, report.dig("summary", "score"), 0.001
      actual = report["survivors"].map { |row| row.slice("id", "subject", "operator", "token") }
      assert_equal expected.sort_by { |row| row["id"] }, actual.sort_by { |row| row["id"] }
    end
  end

  # R22: one line names the macro mutant count and the test file count.
  def test_the_macro_notice_prints_once_on_test_command
    with_class_macros("class_macros_strong_test.rb", "class_macros_weak_test.rb") do |proj|
      _out, err, status = run_class_macros(proj, "class_macros_strong_test.rb", "class_macros_weak_test.rb")
      assert_equal 0, status.exitstatus, err
      line = "[mutineer] 3 macro mutants (macro_removal, macro_option_removal): only the 2 test files " \
             "of the run judge them. A test file that is not in the run cannot kill a macro mutant, so keep --test wide."
      assert_equal 1, err.scan(line).size, err
    end

    job = [nil, Mutineer::Mutation.new(0, 1, "nil", :macro_removal), "id"]
    assert_equal "[mutineer] 1 macro mutant (macro_removal): only the 1 test file of the run judges it. " \
                 "A test file that is not in the run cannot kill a macro mutant, so keep --test wide.",
                 Mutineer::JobPlan.macro_notice([job], ["a_test.rb"], project_root: Dir.pwd)

    # --test-command keeps a --test directory as typed: the notice counts its files.
    Dir.mktmpdir("mutineer-notice") do |root|
      FileUtils.mkdir_p(File.join(root, "test/models"))
      %w[a_test.rb b_test.rb].each { |f| File.write(File.join(root, "test/models", f), "") }
      assert_includes Mutineer::JobPlan.macro_notice([job], [File.join(root, "test/models")], project_root: root),
                      "only the 2 test files of the run judge it."
      # A file named twice, once in its directory and once by path, counts once.
      assert_includes Mutineer::JobPlan.macro_notice([job], %w[test/models test/models/a_test.rb test/models/b_test.rb],
                                                                 project_root: root),
                      "only the 2 test files of the run judge it."
    end

    with_project("calculator_strong_test.rb") do |proj|
      _out, err, status = mutineer("run", "calculator.rb", "--test", "calculator_strong_test.rb",
                                   "--test-command", "#{RUBY} %{files}", chdir: proj)
      assert_equal 0, status.exitstatus, err
      refute_includes err, "macro mutant"
    end
  end

  # Each macro mutant's command gets every --test file of the run.
  def test_a_macro_mutant_on_test_command_runs_the_whole_test_list
    with_class_macros("class_macros_strong_test.rb", "class_macros_weak_test.rb") do |proj|
      File.write(File.join(proj, "log_args.rb"), <<~RUBY)
        File.open(File.join(__dir__, "args.log"), "a") { |f| f.puts ARGV.map { |a| File.basename(a) }.sort.join(" ") }
        ARGV.each { |file| require File.expand_path(file) }
      RUBY
      _out, err, status = run_class_macros(proj, "class_macros_strong_test.rb", "class_macros_weak_test.rb",
                                           command: "#{RUBY} log_args.rb %{files}")
      assert_equal 0, status.exitstatus, err
      runs = File.readlines(File.join(proj, "args.log"), chomp: true)
      assert_operator runs.size, :>=, 4, "the clean run and 3 mutant runs"
      assert_equal ["class_macros_strong_test.rb class_macros_weak_test.rb"], runs.uniq
    end
  end

  # R8: --only, disable-line and --since reach macro mutants.
  def test_since_only_and_disable_line_reach_macro_mutants
    with_class_macros do |proj|
      jobs, = macro_jobs(proj, only: "Widget.has_many(:parts)")
      assert_equal 2, jobs.size
      assert(jobs.all? { |subject, _m, _id| subject.qualified_name == "Widget.has_many(:parts)" })

      path = File.join(proj, "class_macros.rb")
      original = File.read(path)
      File.write(path, original.sub("validates :name, presence: true",
                                    "validates :name, presence: true # mutineer:disable-line macro_removal"))
      jobs, ignored, = macro_jobs(proj)
      assert_equal ["Widget.validates(:name)"], ignored.map { |r| r.subject.qualified_name }
      assert_equal 2, jobs.size

      File.write(path, original)
      jobs, _ignored, source_map, config = macro_jobs(proj)
      has_many_line = original.lines.index { |l| l.include?("has_many :parts") } + 1
      kept = Mutineer::JobPlan.filter_since(jobs, source_map, config, changed: { path => Set[has_many_line] })
      assert_equal 2, kept.size
      assert(kept.all? { |subject, _m, _id| subject.qualified_name == "Widget.has_many(:parts)" })

      File.write(path, original.sub("has_many :parts, dependent: :destroy",
                                    "has_many :parts, # mutineer:disable-line macro_removal\n" \
                                    "           # cascade\n           dependent: :destroy"))
      jobs, ignored, source_map, = macro_jobs(proj)
      source = source_map.values.first
      first = original.lines.index { |l| l.include?("has_many :parts") } + 1
      hidden = ignored.select { |r| r.subject.qualified_name == "Widget.has_many(:parts)" }
      assert_equal ["macro_removal"], hidden.map { |r| r.mutation.operator.to_s }
      assert_equal first, Mutineer::Parser.line_at(source, hidden.first.mutation.start_offset), "the call's line"
      option = jobs.select { |subject, m, _id| subject.qualified_name == "Widget.has_many(:parts)" && m.operator.to_s == "macro_option_removal" }
      assert_equal [first + 2], option.map { |_s, m, _id| Mutineer::Parser.line_at(source, m.start_offset) }, "the pair's line"
    end
  end
end
