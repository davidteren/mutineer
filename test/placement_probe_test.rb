# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "mutineer"
require "tempfile"
require "tmpdir"

# #712: the run-time placement check of the reload strategy. The reload text
# records that it loaded and that the mutated `def` ran. The parent reads the
# record and takes the verdict away when the `def` never ran.
class PlacementProbeTest < Minitest::Test
  Subject = Struct.new(:def_node, :reload_hook_call)
  # Only text: no test here writes this file.
  PATH = "/tmp/mutineer-placement"
  HEAD = "::Mutineer::ReloadGuards.mark_placement(#{PATH.dump}, \"l\"); ".freeze
  OPEN = "(begin; ::Mutineer::ReloadGuards.mark_placement(#{PATH.dump}, \"d\"); ".freeze
  CLOSE = "; end)"

  # Each text mutates its last `foo`.
  SHAPES = [
    "class A\n  def foo(v) = v > 1\nend\n",
    "class A\n  private def foo(v)\n    v > 1\n  end\nend\n",
    "class A\n  private(def foo(v) = v > 1)\nend\n",
    "class A\n  private def foo(v) = v > 1, :to_s\nend\n",
    "class A\n  def self.memo(n) = n\n  memo def foo(v) = v > 1\nend\n",
    "class A\n  X = def foo(v) = v > 1\nend\n",
    "class A\n  X = [def foo(v) = v > 1]\nend\n",
    "class A\n  X = !def foo(v) = v > 1\nend\n",
    "class A\n  X = :foo == def foo(v) = v > 1\nend\n",
    "class A\n  X = def foo(v)\n    v > 1\n  end.to_s\nend\n",
    "class A\n  X = nil || def foo(v) = v > 1\nend\n",
    "class A\n  !method_defined?(:foo) && def foo(v) = v > 1\nend\n",
    "class A\n  true ? def foo(v) = v > 1 : nil\nend\n",
    "class A\n  def foo(v) = v > 1 unless method_defined?(:foo)\nend\n",
    "class A\n  def foo(v)\n    v > 1\n  end while !method_defined?(:foo)\nend\n",
    "class A\n  def foo(v) = format \"%s\", v > 1\nend\n",
    "class A\n  def foo(v) = format \"%s\", v > 1 unless method_defined?(:foo)\nend\n",
    "class A\n  def foo(v) = v > 1 rescue nil\nend\n",
    "class A\n  def foo(v) = [v > 1, <<~T]\n    text\n  T\nend\n",
    "class A\n  def self.foo(v) = v > 1\nend\n",
    "class A\n  class << self\n    def foo(v) = v > 1\n  end\nend\n",
    "class A; def bar = 1; def foo(v) = v > 1; end\n",
    "class A\n  def outer\n    def foo(v) = v > 1\n  end\nend\n",
    "class A\n  def foo(v) = 0\n  def foo(v) = v > 1\nend\n",
    "A = Struct.new(:a) do\n  def foo(v) = v > 1\nend\n",
    "# frozen_string_literal: true\n\ndef foo(v) = v > 1\n",
    "# encoding: ISO-8859-1\nX = '\xE9'\ndef foo(v) = v > 1\n".b.force_encoding("ISO-8859-1"),
    "b = Object.new\ndef b.foo(v) = v > 1\n"
  ].freeze

  # @return [Array(String, Prism::DefNode)] the text {Mutineer::JobPlan.def_probe}
  #   gives for the last `foo` of `source`, and that def.
  def probe(source, path: PATH, code: source)
    program = Mutineer::Parser.parse_string(source).value
    target = Mutineer::JobPlan.def_nodes(program).reverse.find { |node| node.name == :foo }
    [Mutineer::JobPlan.def_probe(code, program, Subject.new(target), path), target]
  end

  # R7, assert the mechanism: the probe is directly around the mutated def,
  # and the "l" call is the first statement. Without the inserted strings the
  # text is the input, so no line moves.
  def test_the_probe_goes_around_the_mutated_def
    SHAPES.each do |source|
      text, target = probe(source)
      refute Mutineer::Parser.invalid?(text), source
      assert_equal source.lines.size, text.lines.size, source
      assert_includes text, "#{OPEN}#{target.slice}#{CLOSE}", source
      assert_equal source, text.sub(HEAD, "").sub(OPEN, "").sub(CLOSE, ""), source
      assert_equal :mark_placement, Mutineer::Parser.parse_string(text).value.statements.body.first.name, source
    end
  end

  # The probe adds no Ruby warning (`ruby -w` prints one for a mismatched `end`, for example).
  def test_the_probe_adds_no_warning
    SHAPES.each do |source|
      before, after = [source, probe(source).first].map { |text| Prism.parse(text).warnings.map(&:message) }
      assert_equal before, after, source
    end
  end

  def test_no_probe_without_a_path_or_a_subject_or_for_a_hook_def
    assert_equal SHAPES.first, probe(SHAPES.first, path: nil).first
    assert_nil Mutineer::JobPlan.placement_record(nil, Dir.tmpdir)
    assert_nil Mutineer::JobPlan.placement_record(Subject.new(nil, :included), Dir.tmpdir)
  end

  # A record in the temp folder, or an open file, would fail a test that looks
  # for leftover files, and so kill mutants falsely. The temp folder is only
  # for a cache folder that takes no file.
  def test_the_record_is_a_closed_file_in_the_cache_folder
    Dir.mktmpdir do |dir|
      cache = File.join(dir, "new", "cache")
      path = Mutineer::JobPlan.placement_record(Subject.new, cache)
      assert_match Mutineer::CoverageMap::WorkTreeCheck::PLACEMENT_RECORD, File.basename(path)
      assert_equal [cache, "", 0], [File.dirname(path), File.read(path), ObjectSpace.each_object(File).count { |f| !f.closed? && f.path == path }]
      File.write(File.join(dir, "file"), "")
      [File.join(dir, "file"), nil].each do |unusable|
        path = Mutineer::JobPlan.placement_record(Subject.new, unusable)
        assert_equal File.expand_path(Dir.tmpdir), File.dirname(path)
        File.delete(path)
      end
    end
  end

  # A splice that adds a def, or moves the line, would put another def at the
  # mutated def's position. Then there is no probe, not one on the wrong def.
  def test_no_probe_when_another_def_is_at_that_position
    source = "class A\n  def foo(v) = v > 1\nend\n"
    ["class A\n  def bar = 1\n  def foo(v) = v > 1\nend\n", "class A; def bar = 1\n  def foo(v) = v > 1\nend\n",
     "class A\n\n  def foo(v) = v > 1\nend\n", "class A\nend\n"].each do |code|
      assert_equal code, probe(source, code: code).first
    end
    assert_equal "class A\n  def foo(\nend\n", probe(source, code: "class A\n  def foo(\nend\n").first, "code that does not parse"
  end

  # @return [String] the record after `source`, with the probe in it, loaded.
  def record_of(source)
    file = Tempfile.new("mutineer-placement")
    Dir.mktmpdir do |dir|
      path = File.join(dir, "placed.rb")
      File.binwrite(path, probe(source, path: file.path).first)
      load path
      yield if block_given?
    end
    File.read(file.path)
  ensure
    file&.close!
  end

  # The probed text behaves as the input, and records whether the def ran.
  def test_the_record_shows_if_the_def_ran
    assert_equal "ld", record_of("class PlacementLoaded\n  private def foo(v) = v > 1\n  def shown(v) = foo(v)\nend\n")
    assert PlacementLoaded.private_method_defined?(:foo)
    assert PlacementLoaded.new.shown(2)
    skipped = "class PlacementLoaded\n  %s\nend\n"
    ["unless method_defined?(:shown)\n def foo(v) = v > 1\n end", "def foo(v) = v > 1 if method_defined?(:none)",
     "method_defined?(:none) && def foo(v) = v > 1",
     "def foo(v)\n v > 1\n end while method_defined?(:none)"].each do |body|
      assert_equal "l", record_of(format(skipped, body)), body
    end
  end

  # A def that runs only in a test, twice, is one "d" for each process, here two
  # forked workers. In a Ractor the record goes away, which is no evidence.
  def test_a_def_that_runs_in_a_test_is_recorded_once
    source = "class PlacementLater\n  def outer\n    def foo(v) = v > 1\n  end\nend\n"
    twice = -> { 2.times { PlacementLater.new.outer } }
    assert_equal "ldd", record_of(source) { 2.times { Process.wait(fork { twice.call; exit!(0) }) } }
    script = "require 'mutineer/reload_guards'; Warning[:experimental] = false; Mutineer::ReloadGuards.mark_placement(ARGV[0], 'l'); " \
             "r = Ractor.new(ARGV[0]) { |path| Mutineer::ReloadGuards.mark_placement(path, 'd') }; r.respond_to?(:value) ? r.value : r.take"
    Dir.mktmpdir do |dir|
      path = File.join(dir, "record").tap { |file| File.write(file, "") }
      assert system(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script, path)
      refute File.exist?(path)
    end
  end

  # A write that fails must not raise in the app's file: that would be a kill.
  # The "l" that is there already must not then say that the def never ran.
  def test_a_failed_write_never_raises_and_leaves_no_evidence
    [RuntimeError, NoMemoryError].each do |error|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "record").tap { |file| File.write(file, "") }
        Mutineer::ReloadGuards.mark_placement(path, "l")
        assert_equal "l", File.read(path)
        IO.stub(:sysopen, ->(*) { raise error }) { Mutineer::ReloadGuards.mark_placement(path, "d") }
        refute File.exist?(path)
        Mutineer::ReloadGuards.mark_placement(path, "d") # the file is gone already
        refute File.exist?(path)
      end
    end
  end

  # A signal or an exit that arrives in the write is not a write error: the
  # record goes away, and the test run still stops.
  def test_a_signal_or_an_exit_in_the_write_is_raised_again
    [Interrupt.new("stop"), SignalException.new("TERM"), SystemExit.new(3)].each do |error|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "record").tap { |file| File.write(file, "") }
        raised = assert_raises(error.class) do
          IO.stub(:sysopen, ->(*) { raise error }) { Mutineer::ReloadGuards.mark_placement(path, "l") }
        end
        assert_same error, raised
        refute File.exist?(path)
      end
    end
  end

  # R9, test the rule: each record, status and selection kind.
  def test_placement_verdict
    subject = Struct.new(:reload_hook_call).new(nil)
    verdict = lambda do |kind, status, marks|
      Tempfile.create("mutineer-placement") do |file|
        File.write(file.path, marks.to_s)
        path = marks && (marks == :gone ? "#{file.path}-gone" : file.path)
        path = Dir.tmpdir if marks == :unreadable # a folder: File.read raises on it, also for root
        result = Mutineer::JobPlan.placement_verdict(kind, Mutineer::Result.new(status: status, kills: ["row"]), subject, path)
        [result.status, result.kills, result.placement_unknown]
      end
    end
    %i[killed survived].each do |status|
      # No record, or a text that never loaded: no evidence, and the result says so.
      [nil, :gone, :unreadable, ""].each { |marks| assert_equal [status, ["row"], true], verdict.call(:run, status, marks) }
      # The def ran.
      %w[d ld dl].each { |marks| assert_equal [status, ["row"], nil], verdict.call(:run, status, marks) }
      assert_equal [:unplaceable, nil, nil], verdict.call(:run, status, "l")
      assert_equal [:unplaceable, nil, nil], verdict.call(nil, status, "l")
      assert_equal [:no_coverage, nil, nil], verdict.call(:maybe, status, "l")
    end
    # Any other verdict stays.
    %i[error timeout no_coverage ran_at_load].each do |status|
      ["l", nil].each { |marks| assert_equal [status, ["row"], nil], verdict.call(:run, status, marks) }
    end
    # A hook-block def has no record by design, so there is nothing to report.
    hook = Struct.new(:reload_hook_call).new(:included)
    assert_nil Mutineer::JobPlan.placement_verdict(:run, Mutineer::Result.survived, hook, nil).placement_unknown
  end

  # The cache folder refuses the file: the temp folder takes it. Both refuse
  # it, or no temp folder exists: no record, and the mutant still runs.
  def test_placement_record_falls_back_and_then_gives_up
    subject = Struct.new(:reload_hook_call).new(nil)
    Dir.mktmpdir do |dir|
      blocked = File.join(dir, "file").tap { |path| File.write(path, "") }
      record = Mutineer::JobPlan.placement_record(subject, blocked)
      assert_equal File.expand_path(Dir.tmpdir), File.dirname(record)
      File.unlink(record)
      Dir.stub(:tmpdir, blocked) { assert_nil Mutineer::JobPlan.placement_record(subject, blocked) }
      Dir.stub(:tmpdir, -> { raise ArgumentError, "could not find a temporary directory" }) do
        assert_nil Mutineer::JobPlan.placement_record(subject, blocked)
        # The other file of a reload run: its loss must not stop the run either (#479).
        _, err = capture_io { assert_nil Mutineer::JobPlan.create_callback_growth_log }
        assert_includes err, "could not create the callback-growth log"
      end
    end
  end

  # The in-process run: a method guard skips the def, and the failing test
  # kills nothing of the mutant. The selection kind decides the status, and
  # the record's file is removed.
  def test_runner_run_takes_the_verdict_and_removes_the_record
    Dir.mktmpdir do |dir|
      source = File.join(dir, "placement_run.rb")
      File.write(source, "class PlacementRun\n  unless method_defined?(:foo)\n    def foo(v) = v > 1\n  end\nend\n")
      require source
      failing = File.join(dir, "failing_test.rb")
      File.write(failing, "require 'minitest/autorun'\nclass PlacementFailing < Minitest::Test\n  def test_x = flunk\nend\n")
      subject = Mutineer::Project.discover([source]).first
      mutation = Mutineer::Mutators::Comparison.new.mutations_for(subject, File.read(source)).first
      map = Mutineer::CoverageMap.new(source_paths: [source], test_paths: [failing], project_root: dir, cache_dir: dir)
      records = []
      original = Mutineer::JobPlan.method(:placement_record)
      { run: :unplaceable, maybe: :no_coverage }.each do |kind, status|
        result = Mutineer::JobPlan.stub(:coverage_selection, [kind, [failing]]) do
          Mutineer::JobPlan.stub(:placement_record, ->(*args) { original.call(*args).tap { |path| records << path } }) do
            Mutineer::Runner.run(mutation, source_file: source, subject: subject,
                                           coverage_map: map)
          end
        end
        assert_equal status, result.status
        refute_nil result.seconds, "the mutant ran"
      end
      Mutineer::JobPlan.stub(:coverage_selection, [:run, [failing]]) do
        Mutineer::JobPlan.stub(:placement_record, ->(*args) { original.call(*args).tap { |path| records << path } }) do
          Mutineer::JobPlan.stub(:reload_code, ->(*, **) { raise Interrupt }) do
            assert_raises(Interrupt) { Mutineer::Runner.run(mutation, source_file: source, subject: subject, coverage_map: map) }
          end
        end
      end
      # No record: the verdict stays and says that nothing checked it. Redefine has no check.
      { "reload" => true, "redefine" => nil }.each do |strategy, unknown|
        result = Mutineer::JobPlan.stub(:coverage_selection, [:run, [failing]]) do
          Mutineer::JobPlan.stub(:placement_record, nil) do
            Mutineer::Runner.run(mutation, source_file: source, subject: subject, coverage_map: map, strategy: strategy)
          end
        end
        assert_equal [:killed, unknown], [result.status, result.placement_unknown], strategy
      end
      assert_equal [dir] * 3, records.map { |path| File.dirname(path) }
      assert(records.none? { |path| File.exist?(path) })
    end
  end
end
