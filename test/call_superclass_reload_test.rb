# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# #492: reload loads the mutant file over a class that exists. A class whose
# superclass is a call (`Data.define`, `Struct.new`, ...) builds a new
# superclass each time, so Ruby raised "superclass mismatch" and every mutant
# of the file scored `error`. Reload now reopens the class with the superclass
# it has, so its verdicts match redefine, which never runs the class body again.
class CallSuperclassReloadTest < Minitest::Test
  ROOT = File.expand_path("fixtures", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  # Runs one fresh process, so each strategy starts from the original classes.
  #
  # @return [Hash{String => Array<String>}] each subject's sorted statuses.
  def run_strategy(strategy, sources:, test:, test_command: nil)
    doc = run_report(strategy, sources: sources, test: test, test_command: test_command)
    assert_empty doc["details"], "#{strategy} errored"
    doc["rows"]
  end

  # @return [Hash] the subjects' sorted statuses ("rows") and the distinct
  #   details of the errored mutants ("details").
  def run_report(strategy, sources:, test:, test_command: nil)
    Dir.mktmpdir("mutineer-call-superclass") do |cache|
      script = <<~RUBY
        require "mutineer"
        require "json"
        config = Mutineer::Config.new(sources: #{sources.inspect}, tests: [#{test.inspect}],
                                      strategy: #{strategy.inspect}, project_root: #{ROOT.inspect},
                                      cache_dir: #{cache.inspect}, jobs: 1, test_command: #{test_command.inspect})
        agg = Mutineer::Runner.execute(config).first
        rows = Hash.new { |h, k| h[k] = [] }
        agg.results.each { |r| rows[r.subject.qualified_name] << r.status.to_s }
        details = agg.results.select(&:error?).map(&:details).uniq
        $stdout.puts JSON.generate("rows" => rows.transform_values(&:sort), "details" => details)
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", "-e", script, chdir: ROOT)
      assert status.success?, "#{strategy} run failed: #{err}"
      JSON.parse(out.lines.last)
    end
  end

  def values_run(test)
    %w[reload redefine].to_h do |strategy|
      [strategy, run_strategy(strategy, sources: %w[call_superclass.rb call_superclass_holders.rb], test: test)]
    end
  end

  def test_reload_scores_a_data_define_class_like_redefine
    rows = values_run("call_superclass_test.rb")
    assert_includes rows["reload"]["InclusionValue#switch?"], "killed"
    refute rows["reload"].values.flatten.include?("error")
    assert_equal rows["redefine"], rows["reload"]
  end

  # A new class object would make Data#== false here and kill every mutant.
  def test_an_instance_another_file_kept_still_equals_a_new_one
    rows = values_run("call_superclass_holder_eq_test.rb")
    assert_equal rows["redefine"], rows["reload"]
  end

  # A new class object would leave the subclass on the old parent, so the
  # mutant would not reach the test and would survive.
  def test_a_subclass_in_another_file_reaches_the_mutant
    rows = values_run("call_superclass_subclass_test.rb")
    assert_includes rows["reload"]["InclusionValue#switch?"], "killed"
    assert_equal rows["redefine"], rows["reload"]
  end

  def test_the_rewrite_leaves_constant_superclasses_alone
    code = "class A < B\nend\nclass C < D::E\nend\nclass F\nend\n"
    assert_same code, Mutineer::JobPlan.keep_live_superclasses(code)
  end

  # Each shape parses after the rewrite and keeps its line count, so a
  # backtrace line and the coverage map still match the source.
  def test_the_rewrite_parses_and_keeps_lines_for_every_shape
    %w[call_superclass.rb call_superclass_shapes.rb].each do |name|
      code = File.read(File.join(ROOT, name))
      rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
      refute_equal code, rewritten, name
      refute Mutineer::Parser.invalid?(rewritten), name
      assert_equal code.lines.size, rewritten.lines.size, name
    end
  end

  # A class inside a wrapped superclass is skipped with it, so the two wraps
  # never overlap and the text still parses.
  def test_a_class_inside_a_superclass_block_is_not_wrapped_twice
    code = "class Outer < Class.new(Struct.new(:a)) {\n  class Inner < Struct.new(:b); end\n}\nend\n"
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    assert_equal 1, rewritten.scan("kept_superclass").size
    refute Mutineer::Parser.invalid?(rewritten)
  end

  # #512: a plain local write in the superclass wraps only the written value,
  # so the local is still set. Any other local write keeps the text as
  # written, because the block would scope the local away from a later line.
  def test_a_superclass_local_write_wraps_only_the_value
    code = "class Q < (base = Struct.new(:a))\nend\nbase.new(1)\n"
    assert_equal "class Q < (base = ::Mutineer::ReloadGuards.kept_superclass(::Module.nesting.first, :Q) " \
                 "{ Struct.new(:a) })\nend\nbase.new(1)\n", Mutineer::JobPlan.keep_live_superclasses(code)
    code = "class Q < base = Struct.new(:a)\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code), "< base = ::Mutineer::ReloadGuards.kept_superclass("
    code = "class Q < (a = b = Struct.new(:a))\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code), "(a = b = ::Mutineer::ReloadGuards.kept_superclass("
  end

  # #512: these keep the superclass as written, so the file still errors,
  # visibly, when its call builds a new class (#527).
  def test_a_superclass_that_sets_a_local_another_way_is_not_wrapped
    ["(base = Parent)", "(base ||= Struct.new(:a))", "(base, = Struct.new(:a))", "((base = Struct.new(:a)))",
     "(tmp = 1; Struct.new(:a))"].each do |superclass|
      code = "class Q < #{superclass}\nend\nbase.new(1)\n"
      assert_same code, Mutineer::JobPlan.keep_live_superclasses(code), superclass
    end
    code = "class R < Struct.new(:a) { x = 1 }\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code), "kept_superclass"
    # The same block write reaches the file's local when the file set it first.
    code = "x = 0\nclass R < Struct.new(:a) { x = 1 }\nend\nx\n"
    assert_same code, Mutineer::JobPlan.keep_live_superclasses(code)
    code = "x = 0\nclass R < Struct.new(:a) { -> { x += 1 } }\nend\n"
    assert_same code, Mutineer::JobPlan.keep_live_superclasses(code)
    code = "x = 0\nclass R < (b = Struct.new(:a) { x = 1 })\nend\n"
    assert_same code, Mutineer::JobPlan.keep_live_superclasses(code)
  end

  # Review of #541: a wrap is a new block, so a numbered parameter or `it` of
  # an outer block inside the wrapped text would change meaning or not parse.
  # Such a superclass is left as written.
  def test_a_superclass_that_reads_an_outer_block_parameter_is_not_wrapped
    ["[Struct].each { class Q < (b = _1.new(:a)); end }\n",
     "[Struct].each { class Q < it.new(:a); end }\n",
     "[1].each { _1\n  class Q < Struct.new(_1); end }\n"].each do |code|
      assert_same code, Mutineer::JobPlan.keep_live_superclasses(code), code
    end
    # A block of the superclass call that uses its own `_1` is still wrapped.
    code = "class Q < Struct.new(:a) { [1].map { _1 } }\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code), "kept_superclass"
  end

  # R16 of the #512 plan: an earlier line sets the variable and runs again on
  # reload, so a kept parent would differ from what the variable then holds.
  # A method call is still wrapped: nothing else holds its result.
  def test_a_superclass_that_reads_a_variable_is_not_wrapped
    %w[base @base @@base $base (base) ((@base))].each do |read|
      code = "#{read.delete("()")} = Struct.new(:v)\nclass LocalRow < #{read}\nend\n"
      assert_same code, Mutineer::JobPlan.keep_live_superclasses(code), read
    end
    code = "class LocalRow < (Parent)\nend\n"
    assert_same code, Mutineer::JobPlan.keep_live_superclasses(code)
    code = "class Q < base_class\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code), "kept_superclass(::Module.nesting.first, :Q) { base_class }"
  end

  # Test the rule, not the example: each superclass text loads, then its
  # rewrite loads over it. A changed text reopens the class with no error, keeps
  # its line count, and leaves each local it sets on the live superclass. An
  # unchanged text is the same String.
  SUPERCLASS_SHAPES = {
    "(base = Struct.new(:a))" => %w[base],
    "base = Struct.new(:a)" => %w[base],
    "(a = b = Struct.new(:a))" => %w[a b],
    "(base = Data.define(:a))" => %w[base],
    "(base = Class.new(StandardError))" => %w[base],
    "(base = Struct.new(:a) { def x = 1 })" => %w[base],
    "(base = Struct.new(:a) { y = 1 })" => %w[base],
    "base = (Struct.new(:a))" => %w[base],
    "(base =\n  Struct.new(\n    :a\n  ))" => %w[base],
    "Struct.new(:a)" => [],
    "(Struct.new(:a))" => [],
    "(base = String)" => nil,
    "(base ||= Struct.new(:a))" => nil,
    "(base, = Struct.new(:a))" => nil,
    "((base = Struct.new(:a)))" => nil,
    "(tmp = 1; Struct.new(:a))" => nil
  }.freeze

  def test_every_local_write_shape_loads_twice_or_stays_as_written
    SUPERCLASS_SHAPES.each_with_index do |(superclass, locals), index|
      name = "LocalShape#{index}"
      code = "class #{name} < #{superclass}\nend\n"
      rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
      if locals.nil?
        assert_same code, rewritten, superclass
        next
      end
      refute_equal code, rewritten, superclass
      assert_equal code.lines.size, rewritten.lines.size, superclass
      checks = locals.map { |local| "raise #{local.inspect} unless #{local}.equal?(#{name}.superclass)\n" }.join
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "original.rb"), code + checks)
        File.write(File.join(dir, "rewritten.rb"), rewritten + checks)
        script = "require 'mutineer/reload_guards'; first = nil\n" \
                 "load #{File.join(dir, "original.rb").inspect}; first = #{name}\n" \
                 "load #{File.join(dir, "rewritten.rb").inspect}\n" \
                 "raise 'a new class' unless first.equal?(#{name})"
        _out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", "-e", script)
        assert status.success?, "#{superclass}: #{err}"
      end
    end
  end

  # #512: AE1. The file sets a local in the superclass expression and reads
  # it on a later line. Reload scores it like redefine.
  def test_reload_scores_a_superclass_that_sets_a_local_like_redefine
    reload = run_strategy("reload", sources: %w[local_superclass.rb], test: "local_superclass_test.rb")
    redefine = run_strategy("redefine", sources: %w[local_superclass.rb], test: "local_superclass_test.rb")
    assert_equal ["killed"], reload["Quad#four?"].uniq
    assert_equal ["killed"], reload["Plain#five?"].uniq
    assert_equal redefine, reload
  end

  # R16 of the #512 plan: AE9. A superclass that reads a variable is not
  # wrapped, so the file errors visibly, as in 1.9.0, instead of giving the
  # false verdicts of a kept parent.
  def test_reload_errors_on_a_superclass_that_reads_a_variable
    doc = run_report("reload", sources: %w[local_read_superclass.rb], test: "local_read_superclass_test.rb")
    assert_equal ["error"], doc["rows"].values.flatten.uniq
    assert(doc["details"].all? { |detail| detail.include?("superclass mismatch") }, doc["details"].inspect)
  end

  def const_run(test)
    %w[reload redefine].to_h do |strategy|
      [strategy, run_strategy(strategy, sources: %w[const_superclass.rb const_superclass_holders.rb], test: test)]
    end
  end

  # #503: AE3, AE5. The file assigns the constant its class inherits from.
  # Reload keeps that constant's class and scores the class body like
  # redefine. #528, AE8: the kept value's block runs again on the live class,
  # so its method gets a real verdict too.
  def test_reload_scores_a_class_whose_superclass_constant_the_file_assigns
    rows = const_run("const_superclass_test.rb")
    assert_equal ["killed"], rows["reload"]["Row#three?"].uniq
    assert_equal ["survived"], rows["reload"]["Row#weak?"].uniq
    assert_equal ["killed"], rows["reload"]["Ledger::Credit#zero?"].uniq
    assert_equal ["killed"], rows["reload"]["BaseRow#in_block?"].uniq
    assert_equal rows["redefine"], rows["reload"]
  end

  # #503: AE4. A subclass and an instance in another file keep the same
  # class, so the mutant reaches the subclass, and the held instance is still
  # a BaseRow equal to a new Row.
  def test_a_kept_superclass_constant_keeps_subclasses_and_instances
    rows = const_run("const_superclass_subclass_test.rb")
    assert_equal ["killed"], rows["reload"]["Row#three?"].uniq
    assert_equal ["survived"], rows["reload"]["Ledger::Credit#zero?"].uniq
    assert_equal rows["redefine"], rows["reload"]
  end

  def test_the_rewrite_keeps_a_superclass_constant_the_file_assigns
    code = "BaseRow = Struct.new(:v)\nclass Row < BaseRow\nend\n"
    assert_equal "BaseRow = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :BaseRow) " \
                 "{ Struct.new(:v) }\nclass Row < BaseRow\nend\n", Mutineer::JobPlan.keep_live_superclasses(code)
    code = "Billing::Base = Class.new\nclass Billing::Row < Billing::Base\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code),
                    "Billing::Base = ::Mutineer::ReloadGuards.kept_constant(Billing, :Base) { Class.new }"
    code = "::Base = Class.new\nclass Row < ::Base\nend\nmodule M\n  self::Kid = Class.new\n  class Row < self::Kid\n  end\nend\n"
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    assert_includes rewritten, "::Base = ::Mutineer::ReloadGuards.kept_constant(::Object, :Base) { Class.new }"
    assert_includes rewritten, "self::Kid = ::Mutineer::ReloadGuards.kept_constant(self, :Kid) { Class.new }"
    code = "Base = Class.new\nclass Row < ::Base\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code), "Base = ::Mutineer::ReloadGuards.kept_constant("
    # A local write in the value is not a builder call, so it is left as written.
    code = "Base = (b = Struct.new(:v))\nclass Row < Base\nend\nb\n"
    assert_same code, Mutineer::JobPlan.keep_live_superclasses(code)
    # #528: a builder block that can run again keeps its place, after the call.
    code = "Base = Struct.new(:v, \"w\", 1, keyword_init: true) do\n  def x = 1\nend\nclass Row < Base\nend\n"
    assert_includes Mutineer::JobPlan.keep_live_superclasses(code),
                    "Base = ::Mutineer::ReloadGuards.reopened_constant(::Module.nesting.first, :Base, " \
                    "-> { Struct.new(:v, \"w\", 1, keyword_init: true) }) do\n  def x = 1\nend\n"
  end

  # #528: no class statement has to name a literal builder constant. Each text
  # gives the expected rewrite, parses, and keeps its line count.
  def test_the_rewrite_keeps_every_literal_builder_constant
    {
      "Point = Struct.new(:x) { def a = 1 }\n" =>
        "Point = ::Mutineer::ReloadGuards.reopened_constant(::Module.nesting.first, :Point, -> { Struct.new(:x) }) " \
        "{ def a = 1 }\n",
      "Billing::Base = Class.new do\n  def a = 1\nend\n" =>
        "Billing::Base = ::Mutineer::ReloadGuards.reopened_constant(Billing, :Base, -> { Class.new }) do\n",
      "Point = Struct.new(\n  :x,\n  :y\n) do\n  def a = 1\nend\n" =>
        "Point = ::Mutineer::ReloadGuards.reopened_constant(::Module.nesting.first, :Point, -> { Struct.new(\n  :x,\n  :y\n) }) do\n",
      "X = Struct.new(:x) \\\n  do\n  def a = 1\nend\n" =>
        "X = ::Mutineer::ReloadGuards.reopened_constant(::Module.nesting.first, :X, -> { Struct.new(:x) \\\n  }) do\n",
      "Other = Struct.new(:v)\nclass Row < BaseRow\nend\n" =>
        "Other = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :Other) { Struct.new(:v) }\n",
      "Base = Struct.new(:v)\nclass User < ActiveRecord::Base\nend\n" =>
        "Base = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :Base) { Struct.new(:v) }\n",
      "Other::Base = Struct.new(:v)\nclass User < ActiveRecord::Base\nend\n" =>
        "Other::Base = ::Mutineer::ReloadGuards.kept_constant(Other, :Base) { Struct.new(:v) }\n",
      "Other::Base = Struct.new(:v)\nclass User < Base\nend\n" =>
        "Other::Base = ::Mutineer::ReloadGuards.kept_constant(Other, :Base) { Struct.new(:v) }\n",
      # A builder whose argument is a constant is kept too, when the file does
      # not build that constant again, or keeps it (#575).
      "Fields = Struct.new(:v)\nBaseRow = Class.new(Fields)\nclass Row < BaseRow\nend\n" =>
        "Fields = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :Fields) { Struct.new(:v) }\n" \
        "BaseRow = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :BaseRow) { Class.new(Fields) }\n",
      "BaseRow = Struct.new(*FIELDS)\nclass Row < BaseRow\nend\n" =>
        "BaseRow = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :BaseRow) { Struct.new(*FIELDS) }\n",
      "AppError = Class.new(StandardError)\n" =>
        "AppError = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :AppError) " \
        "{ Class.new(StandardError) }\n",
      "Helpers = Module.new\n" =>
        "Helpers = ::Mutineer::ReloadGuards.kept_constant(::Module.nesting.first, :Helpers) { Module.new }\n"
    }.each do |code, expected|
      rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
      assert_includes rewritten, expected, code
      refute Mutineer::Parser.invalid?(rewritten), rewritten
      assert_equal code.lines.size, rewritten.lines.size, rewritten
    end
  end

  # #503: AE8. These come back as the same String: the value is a constant or
  # a variable read, the write is `||=` (#529) or a multiple assignment (#527),
  # or the file writes the name twice (#528, AE17).
  def test_the_rewrite_leaves_other_constant_writes_alone
    ["BaseRow = Parent\nclass Row < BaseRow\nend\n",
     "BaseRow = Parent::Kid\nclass Row < BaseRow\nend\n",
     "BaseRow ||= Struct.new(:v)\nclass Row < BaseRow\nend\n",
     "base = Struct.new(:v)\nBaseRow = base\nclass Row < BaseRow\nend\n",
     "A, BaseRow = 1, Struct.new(:v)\nclass Row < BaseRow\nend\n",
     # #528, AE17: a name the file writes twice is not kept, by any kind of write.
     "Cell = Struct.new(:x)\nFirst = Cell\nCell = Struct.new(:y)\n",
     "Cell = Struct.new(:x)\nCell ||= 1\n",
     "Cell = Struct.new(:x)\nA::Cell = 1\n",
     "Cell = Struct.new(:x)\nA, Cell = 1, 2\n",
     # AE14, R16: no call superclass and no literal builder constant.
     "class A < B\nend\nX = 1\nY = build\n",
     # Fail closed: only a Struct.new, Data.define, Class.new or Module.new
     # whose arguments are literals or constants is kept (#575). A builder
     # method of the file, or an argument that calls a method or reads a
     # local, would keep a stale class.
     "BaseRow = build_base\nclass Row < BaseRow\nend\n",
     "BaseRow = Struct.new(*build_fields)\nclass Row < BaseRow\nend\n",
     "BaseRow = Class.new(base)\nclass Row < BaseRow\nend\n",
     "BaseRow = Struct.new(:v, &BLOCK)\nclass Row < BaseRow\nend\n",
     "BaseRow = Factory.new(:v)\nclass Row < BaseRow\nend\n",
     # A path whose parent is not a constant would run that parent twice.
     "registry.next::Base = Struct.new(:v)\nclass Row < registry.next::Base\nend\n"].each do |code|
      assert_same code, Mutineer::JobPlan.keep_live_superclasses(code), code
    end
  end

  # The walk does not enter a kept value that does not run again, so a class
  # inside it is not wrapped again: two splices in one range would not parse.
  # A reopened block runs again, so the walk wraps a class inside it (#528).
  def test_a_class_inside_a_kept_constant_is_not_wrapped
    code = "Base = Class.new do\n  alias_method :b, :a\n  class Inner < Struct.new(:b); end\nend\nclass Row < Base\nend\n"
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    assert_equal 1, rewritten.scan("::Mutineer::ReloadGuards.").size
    assert_includes rewritten, "kept_constant"
    refute Mutineer::Parser.invalid?(rewritten)
    code = "Base = Class.new do\n  class Inner < Struct.new(:b); end\nend\nclass Row < Base\nend\n"
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    assert_equal 1, rewritten.scan("reopened_constant").size
    assert_equal 1, rewritten.scan("kept_superclass").size
    refute Mutineer::Parser.invalid?(rewritten)
  end

  def test_the_constant_fixture_rewrite_parses_keeps_lines_and_loads_twice
    code = File.read(File.join(ROOT, "const_superclass.rb"))
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    refute Mutineer::Parser.invalid?(rewritten)
    assert_equal code.lines.size, rewritten.lines.size
    Dir.mktmpdir do |dir|
      original = File.join(dir, "original.rb")
      mutant = File.join(dir, "rewritten.rb")
      File.write(original, code)
      File.write(mutant, rewritten)
      script = "require 'mutineer/reload_guards'\nload #{original.inspect}\nbase = BaseRow; entry = Ledger::Entry\n" \
               "load #{mutant.inspect}\n" \
               "raise 'BaseRow' unless BaseRow.equal?(base) && Row.superclass.equal?(BaseRow)\n" \
               "raise 'Entry' unless Ledger::Entry.equal?(entry) && Ledger::Credit.superclass.equal?(entry)\n" \
               "raise 'block' unless BaseRow.instance_method(:in_block?).source_location.first == #{mutant.inspect}"
      _out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", "-e", script)
      assert status.success?, err
    end
  end

  def test_kept_constant_returns_the_live_class_or_runs_the_block
    scope = Module.new
    live = Class.new
    scope.const_set(:Kept, live)
    scope.const_set(:NotAClass, 1)
    fresh = Class.new
    assert_same live, Mutineer::ReloadGuards.kept_constant(scope, :Kept) { fresh }
    assert_same fresh, Mutineer::ReloadGuards.kept_constant(scope, :Missing) { fresh }
    assert_same fresh, Mutineer::ReloadGuards.kept_constant(scope, :NotAClass) { fresh }
    assert_same String, Mutineer::ReloadGuards.kept_constant(nil, :String) { fresh }
    # Only the named scope counts, not a top-level class of the same name.
    assert_same fresh, Mutineer::ReloadGuards.kept_constant(scope, :String) { fresh }
    # A live module of a Module.new is kept too (#575).
    helpers = Module.new
    scope.const_set(:Helpers, helpers)
    assert_same helpers, Mutineer::ReloadGuards.kept_constant(scope, :Helpers) { Module.new }
  end

  # #503, test the rule (R7 of the plan): discovery marks every def that the
  # reload text keeps in a block, so none of them gets a silent verdict.
  # Checked on every fixture file and every shape text of this file.
  def test_every_def_in_a_kept_value_is_unplaceable_under_reload
    texts = Dir.glob(File.join(ROOT, "**", "*.rb")).reject { |path| path.end_with?("_test.rb") }.map { |path| File.read(path) }
    texts += ["class K < Struct.new(:a) do\n  def k1; end\nend\nend\n",
              "class K < (base = Struct.new(:a) { def k2; end })\nend\n",
              "class K < base = Struct.new(:a) { def k3; end }\nend\n",
              "class K < (a = b = Data.define(:a) { def k4; end })\nend\n",
              "BaseRow = Struct.new(:v) do\n  alias_method :b, :v\n  def k5; end\nend\nclass Row < BaseRow\nend\n",
              "Base = Data.define(:v) do\n  alias_method :b, :v\n  def k6; end\nend\nclass Row < Base\nend\n",
              "module M\n  M::Base = Class.new do\n    alias_method :b, :a\n    def k7; end\n  end\nend\nclass Row < M::Base\nend\n"]
    checked = []
    Dir.mktmpdir do |dir|
      texts.each_with_index do |code, index|
        next if Mutineer::Parser.invalid?(code)

        rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
        next if rewritten.equal?(code)

        kept = kept_def_lines(rewritten)
        next if kept.empty?

        path = File.join(dir, "text#{index}.rb")
        File.write(path, code)
        subjects = Mutineer::Project.discover([path])
        kept.each do |line, name|
          subject = subjects.find { |s| s.def_node.location.start_line == line && s.name == name }
          next unless subject # a def discovery does not select

          checked << name
          assert subject.unplaceable?("reload"), "#{name} on line #{line} of text #{index}"
        end
      end
    end
    # Each shape text above must reach the check, so none drops out unseen.
    assert_empty %i[k1 k2 k3 k4 k5 k6 k7] - checked
  end

  # The line and name of each def inside a kept block of the rewritten text.
  #
  # @return [Array<Array(Integer, Symbol)>]
  def kept_def_lines(rewritten)
    found = []
    queue = [Mutineer::Parser.parse_string(rewritten).value]
    while (node = queue.shift)
      if node.is_a?(Prism::CallNode) && %i[kept_superclass kept_constant].include?(node.name) && node.block
        defs = [node.block]
        while (inner = defs.shift)
          found << [inner.location.start_line, inner.name] if inner.is_a?(Prism::DefNode)
          defs.concat(inner.compact_child_nodes)
        end
      else
        queue.concat(node.compact_child_nodes)
      end
    end
    found
  end

  def test_the_rewrite_names_the_scope_each_class_statement_defines_in
    code = "class X < Data.define(:a)\nend\nclass A::B::Y < Struct.new(:b)\nend\nclass ::Z < Class.new\nend\n"
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    assert_includes rewritten, "kept_superclass(::Module.nesting.first, :X) { Data.define(:a) }"
    assert_includes rewritten, "kept_superclass(A::B, :Y) { Struct.new(:b) }"
    assert_includes rewritten, "kept_superclass(::Object, :Z) { Class.new }"
  end

  # The scope lookup is rooted, so a namespace constant named `Module` cannot
  # shadow it. The second load reopens the class instead of raising.
  def test_a_namespace_constant_named_module_does_not_shadow_the_scope_lookup
    code = "module CallSuperShadow\n  class Module < Struct.new(:title)\n    def label = title\n  end\nend\n"
    rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "shadow.rb")
      File.write(file, rewritten)
      load file
      first = CallSuperShadow::Module
      load file
      assert_same first, CallSuperShadow::Module
      assert_equal "t", CallSuperShadow::Module.new("t").label
    end
  ensure
    Object.send(:remove_const, :CallSuperShadow) if Object.const_defined?(:CallSuperShadow, false)
  end

  # The reach probe and the hook-def insert come first, then the rewrite.
  def test_reload_code_rewrites_after_the_reach_probe
    source = File.read(File.join(ROOT, "call_superclass.rb"))
    subject = Mutineer::Project.discover([File.join(ROOT, "call_superclass.rb")], only: "InclusionValue#switch?").first
    body = subject.body_loc
    mutation = Mutineer::Mutation.new(start_offset: body.start_offset, end_offset: body.end_offset,
                                      replacement: "true", operator: "test")
    code, hook_def = Mutineer::JobPlan.reload_code(mutation.apply(source), mutation, subject, source,
                                                   reach_path: "/tmp/x", reach_key: "mutineer_r0123456789abcdef")
    assert_nil hook_def
    assert_includes code, "kept_superclass(::Module.nesting.first, :InclusionValue)"
    assert_includes code, "mutineer_r0123456789abcdef"
    refute Mutineer::Parser.invalid?(code)
  end

  def test_kept_superclass_returns_the_live_superclass_or_runs_the_block
    parent = Class.new
    scope = Module.new
    scope.const_set(:Kept, Class.new(parent))
    scope.const_set(:NotAClass, Module.new)
    fresh = Class.new
    assert_same parent, Mutineer::ReloadGuards.kept_superclass(scope, :Kept) { fresh }
    assert_same fresh, Mutineer::ReloadGuards.kept_superclass(scope, :Missing) { fresh }
    assert_same fresh, Mutineer::ReloadGuards.kept_superclass(scope, :NotAClass) { fresh }
    assert_same String.superclass, Mutineer::ReloadGuards.kept_superclass(nil, :String) { fresh }
    # Only the named scope counts, not a top-level class of the same name.
    assert_same fresh, Mutineer::ReloadGuards.kept_superclass(scope, :String) { fresh }
  end

  # The daemon child loads the payload text the backend built, so it reopens
  # the class. Runs in a fork, as the daemon does.
  def test_the_daemon_child_reloads_a_call_superclass
    require "mutineer/daemon_server"
    file = File.join(ROOT, "call_superclass.rb")
    source = File.read(file)
    subject = Mutineer::Project.discover([file], only: "InclusionValue#switch?").first
    body = subject.body_loc
    mutation = Mutineer::Mutation.new(start_offset: body.start_offset, end_offset: body.end_offset,
                                      replacement: "true", operator: "test")
    code, = Mutineer::JobPlan.reload_code(mutation.apply(source), mutation, subject, source)
    sent = JSON.parse(JSON.generate("code" => code, "source_file" => file))
    result = Mutineer::Isolation.run do
      $stderr.reopen(File::NULL)
      load file
      before = InclusionValue
      Mutineer::DaemonServer.send(:apply_payload, sent)
      InclusionValue.equal?(before) && InclusionValue.new(type: "x", value: 1).switch? ? 0 : 1
    end
    assert_predicate result, :survived?, "the same class must reopen with the mutated method"
  end

  # Cover the siblings: every non-constant superclass shape gets a verdict. A
  # method inside the superclass call's block is unplaceable under both
  # strategies, because neither runs that block again.
  def test_every_superclass_call_shape_reloads
    reload = run_strategy("reload", sources: %w[call_superclass_shapes.rb], test: "call_superclass_shapes_test.rb")
    redefine = run_strategy("redefine", sources: %w[call_superclass_shapes.rb], test: "call_superclass_shapes_test.rb")
    assert_equal ["unplaceable"], reload["BlockStruct#in_block?"].uniq
    assert_includes reload["BlockStruct#in_body?"], "killed"
    refute reload.values.flatten.include?("error")
    assert_equal redefine, reload
  end

  # #529: AE1, AE2. A second load skips the value of a constant `||=` and the
  # statements of a `defined?` guard that define the tested name, so reload
  # cannot place a mutant there: each one is `unplaceable` and counted. A guard
  # that does not define the tested name runs again, so its method is killed.
  def test_reload_marks_a_definition_a_second_load_skips_unplaceable
    skipped = %w[OrCell#one? GuardedCell#two? BlockedCell#three? StatedCell#four? NegatedCell#five?]
    reload = run_strategy("reload", sources: %w[or_constant.rb], test: "or_constant_test.rb")
    skipped.each { |name| assert_equal ["unplaceable"], reload.fetch(name).uniq, name }
    assert_equal ["killed"], reload.fetch("ShimmedCell#six?").uniq
    redefine = run_strategy("redefine", sources: %w[or_constant.rb], test: "or_constant_test.rb")
    assert_equal ["killed"], redefine.values.flatten.uniq
    assert_equal reload.keys.sort, redefine.keys.sort
  end

  # #529: the JSON report counts each such mutant in `summary.unplaceable` and
  # lists it in `unplaceable[]`, so it has its place in the unrun share.
  def test_the_report_counts_a_definition_a_second_load_skips
    doc, count = reload_json_report("or_constant.rb", "or_constant_test.rb")
    assert_operator count, :>=, 5
    assert_equal count, doc["summary"]["unplaceable"]
    assert_equal count, doc["unplaceable"].size
    assert_equal %w[BlockedCell#three? GuardedCell#two? NegatedCell#five? OrCell#one? StatedCell#four?],
                 doc["unplaceable"].map { |entry| entry["subject"] }.uniq.sort
  end

  # #573: the other guard forms. Under reload each method a second load skips
  # is `unplaceable`, and the report counts it. A platform guard reloads as
  # usual. Redefine places and kills every method.
  def test_reload_marks_the_other_guard_forms_unplaceable
    [["guard_forms.rb", "guard_forms_test.rb", %w[GuardFive#five? GuardOne#one? GuardThree#three? GuardTwo#two?]],
     ["guard_return.rb", "guard_return_test.rb", %w[GuardFour#four?]],
     ["guard_return_else.rb", "guard_return_else_test.rb", %w[GuardEight#eight?]],
     # #712: the guard's own `else` defines the constant, or the `return` is in a group.
     ["guard_return_own_else.rb", "guard_return_own_else_test.rb", %w[GuardTen#ten?]],
     ["guard_return_begin.rb", "guard_return_begin_test.rb", %w[GuardTwelve#twelve?]]].each do |source, test, skipped|
      doc, count = reload_json_report(source, test)
      assert_operator count, :>=, skipped.size
      assert_equal count, doc["summary"]["unplaceable"]
      assert_equal skipped, doc["unplaceable"].map { |entry| entry["subject"] }.uniq.sort
      redefine = run_strategy("redefine", sources: [source], test: test)
      assert_equal ["killed"], redefine.values.flatten.uniq, source
    end
    reload = run_strategy("reload", sources: %w[guard_forms.rb], test: "guard_forms_test.rb")
    assert_equal ["killed"], reload.fetch("GuardSix#six?").uniq
  end

  # The subjects of placement_guards.rb that a second load skips.
  PLACEMENT_GUARDED = ["#hash_over_ten?", "#slot_over_ten?", "PlacementCompoundGuard#over_ten?",
                       "PlacementComputedGuard#over_ten?", "PlacementDefShapes#and_over_ten?",
                       "PlacementDefShapes#command_over_ten?", "PlacementDefShapes#modifier_over_ten?",
                       "PlacementIvarGuard#over_ten?", "PlacementMethodGuard#over_ten?", "PlacementRequireGuard#over_ten?"].freeze

  # #712, R8 repro becomes fixture: the guards that the text rules cannot
  # read. The mutant load never runs the def, so reload marks the mutant
  # `unplaceable` after its run, and the report counts it. A fresh process
  # kills each one. A local variable `||=` runs again on each load, so that
  # mutant keeps the verdict of the fresh process.
  def test_reload_marks_a_def_the_mutant_load_never_runs_unplaceable
    doc, count = reload_json_report("placement_guards.rb", "placement_guards_test.rb")
    assert_equal PLACEMENT_GUARDED, doc["unplaceable"].map { |entry| entry["subject"] }.uniq.sort
    assert_equal count, doc["summary"]["unplaceable"]
    assert_operator count, :>=, PLACEMENT_GUARDED.size
    assert_equal 0, doc["summary"]["survived"]
    fresh = run_strategy("reload", sources: %w[placement_guards.rb], test: "placement_guards_test.rb",
                                   test_command: "#{RbConfig.ruby} %{files}")
    assert_equal ["killed"], fresh.values.flatten.uniq
    reload = run_strategy("reload", sources: %w[placement_guards.rb], test: "placement_guards_test.rb")
    assert_equal fresh.fetch("PlacementLocalGuard#over_ten?"), reload.fetch("PlacementLocalGuard#over_ten?")
    redefine = run_strategy("redefine", sources: %w[placement_guards.rb], test: "placement_guards_test.rb")
    assert_equal %w[killed unplaceable], redefine.values.flatten.uniq.sort
    doc, count = reload_json_report("placement_return_guard.rb", "placement_return_guard_test.rb")
    assert_equal %w[PlacementReturnGuard#over_ten?], doc["unplaceable"].map { |entry| entry["subject"] }.uniq
    assert_equal count, doc["summary"]["unplaceable"]
  end

  # @return [Array(Hash, Integer)] the JSON report of a reload run of one
  #   source, and the number of its `unplaceable` results.
  def reload_json_report(source, test)
    Dir.mktmpdir("mutineer-or-constant") do |cache|
      script = <<~RUBY
        require "mutineer"
        require "stringio"
        config = Mutineer::Config.new(sources: [#{source.inspect}], tests: [#{test.inspect}],
                                      strategy: "reload", project_root: #{ROOT.inspect},
                                      cache_dir: #{cache.inspect}, jobs: 1)
        agg, source_map = Mutineer::Runner.execute(config)
        out = StringIO.new
        Mutineer::Reporter.new(agg, source_map).report(out: out, err: StringIO.new, format: "json")
        $stdout.puts out.string.lines.join.tr("\n", " ")
        $stdout.puts agg.results.count(&:unplaceable?)
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", "-e", script, chdir: ROOT)
      assert status.success?, err
      [JSON.parse(out.lines[-2]), Integer(out.lines.last)]
    end
  end

  # #528: each builder block text and whether reload may run it again on the
  # live class (`Project.rerunnable_block?`). The second value of a true row
  # is the method the load-twice test checks.
  # A builder constant in the block counts only with literal arguments: the
  # test has no `unkept_constant_names`, so `Class.new(Base)` could name a
  # class the file builds again (#575).
  RERUNNABLE_BLOCKS = {
    "" => [true, nil],
    "def a; end" => [true, "K.instance_method(:a)"],
    "def Other.a; end" => [false, nil],
    "class << Other\n  def a; end\nend" => [false, nil],
    "private\n  def a; end" => [true, "K.instance_method(:a)"],
    "private def a = 1" => [true, "K.instance_method(:a)"],
    "attr_reader :b" => [true, nil],
    "attr_writer :b" => [true, nil],
    "attr_accessor :b" => [true, nil],
    "public" => [true, nil],
    "protected" => [true, nil],
    "private_class_method :new" => [true, nil],
    "public_class_method :new" => [true, nil],
    "ZERO = 1" => [true, nil],
    "KEYS = OPTIONS.filter_map(&:key).freeze" => [true, nil],
    "Inner = Struct.new(:b) do\n    alias_method :c, :b\n  end" => [true, nil],
    "H = Module.new" => [true, nil],
    "Inner = Class.new(Base)" => [false],
    "Inner = Class.new(StandardError)" => [false],
    "class Z\n    def z; end\n  end" => [true, "Z.instance_method(:z)"],
    "module self::Calc\n    def self.p = 1\n  end" => [true, "K::Calc.method(:p)"],
    "class << self\n    def s; end\n  end" => [true, "K.method(:s)"],
    "include Comparable" => [false],
    "extend Forwardable" => [false],
    "alias_method :b, :a" => [false],
    "alias b a" => [false],
    "undef a" => [false],
    "remove_method :a" => [false],
    "define_method(:a) { }" => [false],
    "delegate :a, to: :b" => [false],
    "[1].each { }" => [false],
    "attr_reader(*names)" => [false],
    "helper" => [false],
    "self.x = 1" => [false],
    "ORIG = instance_method(:a)" => [false],
    "ZERO = new(0)" => [false],
    "ME = self" => [false],
    "REGISTRY = (@registry = [])" => [false],
    "COUNT = @@count" => [false],
    "Inner = Class.new(StandardError)\n  class Sub < Inner; end" => [false],
    "ERR = StandardError.new" => [false],
    "def x = 1\n  def self.method_added(name) = nil" => [false],
    "class Z\n    alias_method :b, :a\n  end" => [false],
    "class << self\n    alias_method :b, :a\n  end" => [false],
    "def a; end\nrescue StandardError\n  nil" => [false]
  }.freeze

  # A block parameter is the class, and reading it can read its earlier state.
  PARAMETER_BLOCKS = ["do |k|\n  ORIG = k.instance_method(:a)\n  def a = 1\nend\n",
                      "do\n  ORIG = _1.instance_method(:a)\n  def a = 1\nend\n",
                      "do\n  ORIG = it.instance_method(:a)\n  def a = 1\nend\n"].freeze

  # #528, R10, test the rule: the answer of `Project.rerunnable_block?` for
  # each statement kind, so a block that reads the class's earlier state
  # never runs again.
  def test_rerunnable_block_accepts_only_statements_that_are_safe_to_run_again
    RERUNNABLE_BLOCKS.each do |body, (expected, _check)|
      block = builder_block("K = Struct.new(:a) do\n  #{body}\nend\n")
      assert_equal expected, Mutineer::Project.rerunnable_block?(block), body
    end
    PARAMETER_BLOCKS.each do |text|
      refute Mutineer::Project.rerunnable_block?(builder_block("K = Struct.new(:a) #{text}")), text
    end
  end

  # #528, R10, the load-twice rule: for each block the rule accepts, a second
  # load of the rewritten text keeps the same class, and each def of the block
  # comes from the second file. So the block really runs again on the live class.
  def test_every_rerunnable_block_loads_twice_onto_the_same_class
    texts = RERUNNABLE_BLOCKS.select { |_body, (expected, _check)| expected }.map do |body, (_expected, check)|
      ["K = Struct.new(:a) do\n  #{body}\nend\n", check ? ["K", check] : ["K"]]
    end
    texts << [File.read(File.join(ROOT, "builder_constant.rb")), ["BuilderPoint", "BuilderPoint.instance_method(:one?)"]]
    texts.each do |code, (constant, check)|
      rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
      assert_includes rewritten, "reopened_constant", code
      Dir.mktmpdir do |dir|
        original = File.join(dir, "original.rb")
        mutant = File.join(dir, "rewritten.rb")
        File.write(original, code)
        File.write(mutant, rewritten)
        script = "require 'mutineer/reload_guards'\nOPTIONS = []\nload #{original.inspect}\nfirst = #{constant}\n" \
                 "load #{mutant.inspect}\nraise 'a new class' unless first.equal?(#{constant})\n"
        script += "raise 'not run again' unless #{check}.source_location.first == #{mutant.inspect}\n" if check
        _out, err, status = Open3.capture3(RbConfig.ruby, "-W0", "-I#{LIB}", "-e", script)
        assert status.success?, "#{code}: #{err}"
      end
    end
  end

  # The block of the one builder call in `code`.
  def builder_block(code)
    program = Mutineer::Parser.parse_string(code).value
    program.statements.body.first.value.block
  end

  # #528: reopened_constant runs the block on the live class, or on the class
  # the builder makes when the scope has none.
  def test_reopened_constant_runs_the_block_on_the_live_class_or_on_a_new_one
    scope = Module.new
    live = Struct.new(:x)
    scope.const_set(:Kept, live)
    result = Mutineer::ReloadGuards.reopened_constant(scope, :Kept, -> { Struct.new(:y) }) { def tag = :reopened }
    assert_same live, result
    assert_equal :reopened, live.new(1).tag
    fresh = Mutineer::ReloadGuards.reopened_constant(scope, :Missing, -> { Struct.new(:y) }) { def tag = :fresh }
    refute_same live, fresh
    assert_equal %i[y], fresh.members
    assert_equal :fresh, fresh.new(1).tag
  end

  # #585: a second run of a reopened builder block that undoes a change
  # another file made would give a false kill, so the load raises. A load
  # with no such change runs as before.
  REOPEN_585 = "KeptPoint585 = Struct.new(:x) do\n  def y = 1\n  def label = \"p\"\n  def to_s = label\n  " \
               "def self.w = 1\n  class KeptInner585\n    def z = 1\n    def self.v = 1\n  end\nend\n"
  OTHER_FILE_CHANGES_585 = {
    "class KeptPoint585\n  alias_method :raw_y, :y\n  def y = raw_y + 1\nend\n" => "KeptPoint585#y (",
    "def KeptPoint585.w = 5\n" => "#<Class:KeptPoint585>#w (",
    "class KeptInner585\n  def z = 5\nend\n" => "KeptInner585#z (",
    "class KeptPoint585\n  alias_method :to_s, :label\nend\n" => "KeptPoint585#to_s (alias of label)",
    "class KeptPoint585\n  private :y\nend\n" => "KeptPoint585#y (",
    "class KeptPoint585\n  remove_method :label\nend\n" => "KeptPoint585#label (removed)",
    "class << KeptPoint585\n  remove_method :w\nend\n" => "#<Class:KeptPoint585>#w (removed)",
    "class KeptInner585\n  remove_method :z\nend\n" => "KeptInner585#z (removed)",
    "def KeptInner585.v = 5\n" => "#<Class:KeptInner585>#v ("
  }.freeze

  def test_reopened_constant_raises_when_its_block_undoes_a_change_from_another_file
    OTHER_FILE_CHANGES_585.each do |other_text, named|
      Dir.mktmpdir do |dir|
        source = File.join(dir, "kept_point585.rb")
        other = File.join(dir, "kept_point585_ext.rb")
        mutant = File.join(dir, "kept_point585_mutant.rb")
        File.write(source, REOPEN_585)
        File.write(mutant, Mutineer::JobPlan.keep_live_superclasses(REOPEN_585.sub("def y = 1", "def y = 2")))
        load source
        Mutineer::ConcernBlocks.load_mutant(source, mutant)
        assert_equal 2, KeptPoint585.new(1).y, "no other file changed the class, so the block runs again"

        File.write(other, other_text)
        load other
        error = assert_raises(RuntimeError, other_text) { Mutineer::ConcernBlocks.load_mutant(source, mutant) }
        assert_includes error.message, named, other_text
        refute_includes error.message, "raw_y", "an alias of the source file's own method is not another file's"
      end
    ensure
      %i[KeptPoint585 KeptInner585].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
    end
    # The same file may set a visibility after the block, so that check runs
    # after the whole file. A later class statement of the file that defines
    # a method again is the reload's own redefinition, not the block's.
    Dir.mktmpdir do |dir|
      source = File.join(dir, "kept_point585.rb")
      other = File.join(dir, "kept_point585_ext.rb")
      mutant = File.join(dir, "kept_point585_mutant.rb")
      text = "#{REOPEN_585}class KeptPoint585\n  private :label\n  def z = 1\nend\n"
      File.write(source, text)
      File.write(mutant, Mutineer::JobPlan.keep_live_superclasses(text.sub("def y = 1", "def y = 2")))
      load source
      File.write(other, "class KeptPoint585\n  def z = 5\nend\n")
      load other
      Mutineer::ConcernBlocks.load_mutant(source, mutant)
      assert_equal 2, KeptPoint585.new(1).y
      assert_includes KeptPoint585.private_instance_methods(false), :label
    ensure
      %i[KeptPoint585 KeptInner585].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
    end
  end

  def builder_run(test)
    %w[reload redefine].to_h do |strategy|
      [strategy, run_strategy(strategy, sources: %w[builder_constant.rb builder_constant_holders.rb], test: test)]
    end
  end

  # #528: AE6. A subclass and an instance in another file reach the mutant,
  # because reload keeps the class and runs its block again.
  def test_reload_reaches_a_builder_constant_through_another_file
    rows = builder_run("builder_constant_subclass_test.rb")
    assert_equal ["killed"], rows["reload"]["BuilderPoint#one?"].uniq
    assert_equal ["survived"], rows["reload"]["BuilderPoint#weak?"].uniq
    assert_equal rows["redefine"], rows["reload"]
  end

  # #528: AE7. The instance another file holds is still a BuilderPoint, so a
  # test that compares classes does not fail for every mutant.
  def test_reload_keeps_the_class_of_a_builder_constant
    rows = builder_run("builder_constant_identity_test.rb")
    assert_equal ["survived"], rows["reload"]["BuilderPoint#one?"].uniq
    assert_equal ["survived"], rows["reload"]["BuilderPoint#weak?"].uniq
    assert_equal rows["redefine"], rows["reload"]
  end

  # #528: AE9. A block that renames and wraps a method would make it call
  # itself on a second run, so reload keeps the class, does not run the block,
  # and marks its methods unplaceable. Redefine places them.
  def test_reload_marks_a_block_it_cannot_run_again_unplaceable
    reload = run_strategy("reload", sources: %w[builder_alias_block.rb], test: "builder_alias_block_test.rb")
    assert_equal ["unplaceable"], reload.fetch("AliasPoint#x").uniq
    assert_equal ["unplaceable"], reload.fetch("AliasPoint#weak?").uniq
    redefine = run_strategy("redefine", sources: %w[builder_alias_block.rb], test: "builder_alias_block_test.rb")
    assert_includes redefine.fetch("AliasPoint#x"), "killed"
    assert_includes redefine.fetch("AliasPoint#weak?"), "survived"
  end

  # #528, P1 of the self-check: a `class ReopenedPoint` statement after the
  # assignment wraps the accessor. A kept class would run that wrap a second
  # time, so `x` would call itself and every mutant would be killed falsely.
  # Reload builds the class again instead, and agrees with redefine.
  def test_reload_does_not_keep_a_builder_constant_a_class_statement_wraps
    rows = %w[redefine reload].to_h do |strategy|
      [strategy, run_strategy(strategy, sources: %w[builder_reopened_alias.rb], test: "builder_reopened_alias_test.rb")]
    end
    assert_includes rows["reload"].fetch("ReopenedPoint#x"), "killed"
    assert_equal ["survived"], rows["reload"].fetch("ReopenedPoint#weak?").uniq
    assert_equal rows["redefine"], rows["reload"]
  end

  # #614: a builder constant written inside a lambda builds a new class on
  # each call. A kept class would make the second call return the first one,
  # so the test would fail for every mutant: a false kill. Reload leaves the
  # write as written, places the method, and agrees with a fresh process.
  def test_reload_leaves_a_builder_constant_in_a_lambda_as_written
    source = File.read(File.join(ROOT, "lambda_builder.rb"))
    assert_same source, Mutineer::JobPlan.keep_live_superclasses(source)
    refute Mutineer::Project.discover([File.join(ROOT, "lambda_builder.rb")]).first.unplaceable?("reload")
    reload = run_strategy("reload", sources: %w[lambda_builder.rb], test: "lambda_builder_test.rb")
    fresh = run_strategy("reload", sources: %w[lambda_builder.rb], test: "lambda_builder_test.rb",
                                   test_command: "#{RbConfig.ruby} %{files}")
    assert_equal({ "LambdaPoint#value" => ["survived"] }, reload)
    assert_equal reload, fresh
  end

  # #643: a `redo` inside a method of a builder block restarts its own block,
  # not the builder. Reload keeps the class, so a subclass in another file
  # reaches the mutant and the test kills it, as with redefine.
  def test_reload_keeps_a_builder_constant_whose_redo_restarts_an_inner_block
    source = File.read(File.join(ROOT, "redo_scope_builder.rb"))
    assert_match(/ReloadGuards\.\w+\(::Module\.nesting\.first, :RedoScopePoint,/, Mutineer::JobPlan.keep_live_superclasses(source))
    rows = %w[reload redefine].to_h do |strategy|
      [strategy, run_strategy(strategy, sources: %w[redo_scope_builder.rb redo_scope_holders.rb],
                                        test: "redo_scope_subclass_test.rb")]
    end
    assert_equal ["killed"], rows["reload"].fetch("RedoScopePoint#total").uniq
    assert_equal rows["redefine"], rows["reload"]
  end

  # #615: a constant `||=` in a lambda the load only stores runs when a test
  # calls the lambda, so a second load does not skip it. Reload places the
  # method and agrees with a fresh process, as it did before #592.
  def test_reload_places_an_or_constant_in_a_stored_lambda
    refute Mutineer::Project.discover([File.join(ROOT, "lambda_or_builder.rb")]).first.unplaceable?("reload")
    reload = run_strategy("reload", sources: %w[lambda_or_builder.rb], test: "lambda_or_builder_test.rb")
    fresh = run_strategy("reload", sources: %w[lambda_or_builder.rb], test: "lambda_or_builder_test.rb",
                                   test_command: "#{RbConfig.ruby} %{files}")
    assert_equal({ "LambdaOrPoint#value" => ["killed"] }, reload)
    assert_equal reload, fresh
  end

  # #655: code outside the file called the stored lambda at boot, so `GRow`
  # is set before the mutant loads and the `||=` would not build the mutated
  # class (a false survivor). The guard before the store raises, and the
  # mutant scores `error` with the #655 text. Redefine kills it.
  def test_reload_scores_error_when_boot_code_called_the_stored_lambda
    doc = run_report("reload", sources: %w[lambda_or_boot.rb], test: "lambda_or_boot_test.rb")
    refute_empty doc["rows"]["GRow#big?"]
    assert_equal ["error"], doc["rows"]["GRow#big?"].uniq
    assert(doc["details"].all? { |detail| detail.match?(/GRow is already set.*G_BUILD.*#655/m) }, doc["details"].inspect)
    redefine = run_strategy("redefine", sources: %w[lambda_or_boot.rb], test: "lambda_or_boot_test.rb")
    assert_equal ["killed"], redefine["GRow#big?"].uniq
  end

  # #714: a constant set to `nil` or `false` does not stop the `||=`, so the
  # guard does not raise and each mutant gets the verdict of a fresh process.
  def test_reload_builds_an_or_constant_set_to_nil_or_false
    sources = %w[lambda_or_nil.rb]
    reload = run_strategy("reload", sources: sources, test: "lambda_or_nil_test.rb")
    fresh = run_strategy("reload", sources: sources, test: "lambda_or_nil_test.rb",
                                   test_command: "#{RbConfig.ruby} %{files}")
    assert_equal({ "NilRow#big?" => ["killed"], "FalseRow#small?" => ["killed"] },
                 reload.transform_values(&:uniq))
    assert_equal fresh, reload
  end

  # #715: boot code set only the inner constant of a nested `||=`. The guard
  # checks each `||=` that holds the mutant, so the mutant scores `error`, not
  # a false survivor. Redefine kills it.
  def test_reload_scores_error_when_boot_code_set_an_inner_or_constant
    doc = run_report("reload", sources: %w[lambda_or_nested.rb], test: "lambda_or_nested_test.rb")
    refute_empty doc["rows"]["NestInner#big?"]
    assert_equal ["error"], doc["rows"]["NestInner#big?"].uniq
    assert(doc["details"].all? { |detail| detail.match?(/NestInner is already set.*NEST_BUILD.*#655/m) }, doc["details"].inspect)
    redefine = run_strategy("redefine", sources: %w[lambda_or_nested.rb], test: "lambda_or_nested_test.rb")
    assert_equal ["killed"], redefine["NestInner#big?"].uniq
  end

  # #655: the mechanism. The reload text of a mutant in the stored lambda
  # holds the guard directly before the store, and that of a mutant outside
  # it does not, also with a reach probe. Each text parses and keeps the
  # line count of the source.
  def test_the_reload_text_guards_a_constant_the_stored_lambda_builds
    source = File.binread(File.join(ROOT, "lambda_or_boot.rb"))
    inside = [source.index("v > 1") + 2, ">="]
    outside = [source.index("(:a)") + 2, "b"]
    [[inside, true], [outside, false]].each do |(at, replacement), guarded|
      mutation = Mutineer::Mutation.new(start_offset: at, end_offset: at + 1, replacement: replacement, operator: "test")
      mutated = source.byteslice(0...at) + replacement + source.byteslice((at + 1)..)
      [nil, "/tmp/mutineer-reach"].each do |reach_path|
        code, = Mutineer::JobPlan.reload_code(mutated, mutation, nil, source, reach_path: reach_path, reach_key: "k1")
        assert_equal guarded, code.include?('raise_built("GRow", "G_BUILD") if defined?(GRow) && (::Mutineer::ReloadGuards.autoload_pending?([*Module.nesting, ::Object], :GRow) || GRow)); G_BUILD ='), code
        assert_empty Prism.parse(code).errors, code
        assert_equal source.lines.size, code.lines.size
      end
    end
  end

  # #655: the guard text names a path write and a path store as written, and
  # works inside a module body. Each text parses and keeps the line count.
  def test_the_reload_guard_names_a_path_write_and_a_store_in_a_module
    { "module M; end\nM::F = -> { M::X ||= Struct.new(:v) { def big? = v > 1 } }\n" =>
        '(::Mutineer::ReloadGuards.raise_built("M::X", "M::F") if defined?(M::X) && (::Mutineer::ReloadGuards.autoload_pending?([M], :X) || M::X)); M::F =',
      "module M\n  F = -> { X ||= Struct.new(:v) { def big? = v > 1 } }\n  nil\nend\n" =>
        '(::Mutineer::ReloadGuards.raise_built("X", "F") if defined?(X) && (::Mutineer::ReloadGuards.autoload_pending?([*Module.nesting, ::Object], :X) || X)); F =',
      "module M; end\nM::F = -> { M::\n  X ||= Struct.new(:v) { def big? = v > 1 } }\n" =>
        '(::Mutineer::ReloadGuards.raise_built("M::X", "M::F") if defined?(M::X) && (::Mutineer::ReloadGuards.autoload_pending?([M], :X) || M::X)); M::F =',
      "module M; end\nM::F = -> { M:: # c\n  X ||= Struct.new(:v) { def big? = v > 1 } }\n" =>
        '(::Mutineer::ReloadGuards.raise_built("M::X", "M::F") if defined?(M::X) && (::Mutineer::ReloadGuards.autoload_pending?([M], :X) || M::X)); M::F =',
      "::F = -> { ::X ||= Struct.new(:v) { def big? = v > 1 } }\n" =>
        '(::Mutineer::ReloadGuards.raise_built("::X", "::F") if defined?(::X) && (::Mutineer::ReloadGuards.autoload_pending?([::Object], :X) || ::X)); ::F =',
      "module SelfX; F = -> { self::X ||= Struct.new(:v) { def big? = v > 1 } }; nil; end\n" =>
        '(::Mutineer::ReloadGuards.raise_built("self::X", "F") if defined?(self::X) && (::Mutineer::ReloadGuards.autoload_pending?([self], :X) || self::X)); F =',
      "module SelfF; self::F = -> { X ||= Struct.new(:v) { def big? = v > 1 } }; nil; end\n" =>
        '(::Mutineer::ReloadGuards.raise_built("X", "self::F") if defined?(X) && (::Mutineer::ReloadGuards.autoload_pending?([*Module.nesting, ::Object], :X) || X)); self::F =',
      "module LVar; end\nm = LVar; m::F = -> { LVar::X ||= Struct.new(:v) { def big? = v > 1 } }\n" =>
        '(::Mutineer::ReloadGuards.raise_built("LVar::X", "F") if defined?(LVar::X) && (::Mutineer::ReloadGuards.autoload_pending?([LVar], :X) || LVar::X)); m::F =' }.each do |source, guard|
      at = source.index("v > 1") + 2
      mutation = Mutineer::Mutation.new(start_offset: at, end_offset: at + 1, replacement: ">=", operator: "test")
      mutated = source.byteslice(0...at) + ">=" + source.byteslice((at + 1)..)
      code, = Mutineer::JobPlan.reload_code(mutated, mutation, nil, source)
      assert_includes code, guard
      assert_equal 1, code.scan("raise_built").size, code
      assert_empty Prism.parse(code).errors, code
      assert_equal source.lines.size, code.lines.size
    end
  end

  # #714: the guard does not read a constant whose autoload has not run, as
  # that read would run it before the tests. It raises instead, and the
  # autoload stays pending. A constant the autoload sets to `nil` would
  # otherwise pass the guard with the autoload already done.
  def test_the_reload_guard_raises_for_a_pending_autoload_without_running_it
    source = "F714 = -> { Auto714 ||= Struct.new(:v) { def big? = v > 1 } }\n"
    at = source.index("v > 1") + 2
    mutation = Mutineer::Mutation.new(start_offset: at, end_offset: at + 1, replacement: ">=", operator: "test")
    code, = Mutineer::JobPlan.reload_code(source.byteslice(0...at) + ">=" + source.byteslice((at + 1)..), mutation, nil, source)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "auto714.rb"), "Auto714 = nil\n")
      File.write(File.join(dir, "mutant.rb"), code)
      Object.autoload(:Auto714, File.join(dir, "auto714.rb"))
      error = assert_raises(RuntimeError) { load File.join(dir, "mutant.rb") }
      assert_match(/Auto714 is already set/, error.message)
      assert Object.autoload?(:Auto714), "the guard ran the autoload"
    end
  ensure
    Object.send(:remove_const, :Auto714) if Object.const_defined?(:Auto714, false)
    Object.send(:remove_const, :F714) if Object.const_defined?(:F714, false)
  end

  # {ChildCause::LIMIT} cuts the end of the cause line. The way out comes
  # before the explanation, so long constant names do not cut it.
  def test_the_guard_error_keeps_its_way_out_in_the_cause_line
    name = "Billing::Invoices::LineItems::RoundedValue"
    error = assert_raises(RuntimeError) do
      Mutineer::ReloadGuards.raise_built(name, "#{name.upcase}_BUILDER_FOR_EVERY_CURRENCY")
    end
    line = Mutineer::ChildCause.line(error)
    assert_operator error.message.length, :>, Mutineer::ChildCause::LIMIT
    assert_includes line, "#{name} is already set"
    assert_includes line, Mutineer::ReloadGuards::RELOAD_ADVICE
  end

  # #714: the nearest scope that has the name decides. A set constant in
  # the module shadows an outer autoload, and an autoload in the module is
  # pending under a set outer constant.
  def test_autoload_pending_takes_the_nearest_scope_that_has_the_name
    inner = Module.new
    outer = Module.new
    outer.autoload(:Shade714, "/nonexistent/shade714.rb")
    inner.const_set(:Shade714, false)
    refute Mutineer::ReloadGuards.autoload_pending?([inner, outer], :Shade714)
    assert Mutineer::ReloadGuards.autoload_pending?([outer, inner], :Shade714)
    assert Mutineer::ReloadGuards.autoload_pending?([Module.new, outer], :Shade714)
    refute Mutineer::ReloadGuards.autoload_pending?([Module.new, nil], :Shade714)
  end

  # #655: the hook-def path ({JobPlan.hook_mutant}) gets the guard too, at
  # the store, whether the hook call comes after the store or before it (then
  # the added def text moves the store). Discovery gives no such subject:
  # a file with a concern hook call has no deferred `||=` (#655). So the
  # test sets the hook call by hand.
  def test_the_reload_text_of_a_hook_def_guards_a_constant_the_stored_lambda_builds
    guard = '(::Mutineer::ReloadGuards.raise_built("X", "F") if defined?(X) && (::Mutineer::ReloadGuards.autoload_pending?([*Module.nesting, ::Object], :X) || X)); F ='
    { "module HookAfter\n  F = -> { X ||= Struct.new(:v) { def big? = v > 1 } }\n  nil\nend\n" => "Struct.new(:v)",
      "HookBefore = Struct.new(:a) do\n  F = -> { X ||= Struct.new(:v) { def big? = v > 1 } }\n  nil\nend\n" =>
        "Struct.new(:a)" }.each do |source, hook_text|
      Dir.mktmpdir do |dir|
        path = File.join(dir, "hook.rb")
        File.write(path, source)
        subject = Mutineer::Project.discover([path]).find { |s| s.name == :big? }
        hook_at = source.index(hook_text)
        nodes = [Prism.parse(source).value]
        nodes.concat(nodes.shift.compact_child_nodes) until nodes.first.is_a?(Prism::CallNode) && nodes.first.location.start_offset == hook_at
        subject.reload_hook_call = nodes.first
        at = source.index("v > 1") + 2
        mutation = Mutineer::Mutation.new(start_offset: at, end_offset: at + 1, replacement: ">=", operator: "test")
        mutated = source.byteslice(0...at) + ">=" + source.byteslice((at + 1)..)
        code, hook_def = Mutineer::JobPlan.reload_code(mutated, mutation, subject, source)
        refute_nil hook_def
        assert_includes code, guard
        assert_includes code, "::Mutineer::ConcernBlocks.store_hook_def do"
        assert_empty Prism.parse(code).errors, code
      end
    end
  end

  # #655: test the rule, not the example. For every mutant of the stored-lambda
  # fixtures, the reload text parses and keeps the line count of the source.
  def test_every_stored_lambda_mutant_has_a_reload_text_that_parses
    %w[lambda_or_builder.rb lambda_or_boot.rb lambda_or_nil.rb lambda_or_nested.rb].each do |file|
      path = File.join(ROOT, file)
      source = File.binread(path)
      Mutineer::Project.discover([path]).each do |subject|
        Mutineer::MutatorRegistry::ALL.each_value do |operator|
          operator.new.mutations_for(subject, source).each do |mutation|
            mutated = source.byteslice(0...mutation.start_offset) + mutation.replacement +
                      source.byteslice(mutation.end_offset..)
            code, = Mutineer::JobPlan.reload_code(mutated, mutation, subject, source)
            assert_empty Prism.parse(code).errors, "#{file} #{mutation.inspect}"
            assert_equal source.lines.size, code.lines.size, "#{file} #{mutation.inspect}"
          end
        end
      end
    end
  end

  # #664: a constant written in `class << self` inside a def is built again on
  # each call, so reload does not keep it. A kept `Cell` made the second call
  # return the first class, and `refute_same` killed a mutant the weak test
  # cannot see (a false kill).
  def test_reload_does_not_keep_a_constant_written_inside_a_def
    text = File.read(File.join(ROOT, "def_singleton_constant.rb"))
    refute_match(/ReloadGuards\.\w+\([^()]*, :Cell[,)]/, Mutineer::JobPlan.keep_live_superclasses(text))
    reload = run_strategy("reload", sources: %w[def_singleton_constant.rb], test: "def_singleton_constant_test.rb")
    fresh = run_strategy("reload", sources: %w[def_singleton_constant.rb], test: "def_singleton_constant_test.rb",
                                   test_command: "#{RbConfig.ruby} %{files}")
    assert_equal fresh, reload
    assert_includes reload["DefSingletonFactory.double"], "survived"
  end

  # #575, change 1b: a builder block runs again only when each builder
  # constant in it has literal arguments. `ArgInner = Class.new(ArgInnerBase)`
  # names a class the file builds again, so its block does not run again and
  # `big?` is `unplaceable` (counted). `ArgInnerHelpers = Module.new` has no
  # argument, so its block runs again on the live class and keeps the live
  # module that another file holds.
  def test_reload_runs_a_builder_block_again_only_with_literal_inner_builders
    { "builder_argument_inner" => ["ArgInnerRow", true], "builder_argument_inner_module" => ["ArgInnerModRow", false] }
      .each do |name, (row, unplaceable)|
        text = File.read(File.join(ROOT, "#{name}.rb"))
        assert_equal !unplaceable, Mutineer::JobPlan.keep_live_superclasses(text).include?("reopened_constant(::Module.nesting.first, :#{row},"), name
        subject = Mutineer::Project.discover([File.join(ROOT, "#{name}.rb")]).find { |s| s.qualified_name == "#{row}#big?" }
        assert_equal unplaceable, subject.unplaceable?("reload"), name
        sources = ["#{name}.rb", "#{name}_holders.rb"]
        reload = run_strategy("reload", sources: sources, test: "#{name}_test.rb")
        fresh = run_strategy("reload", sources: sources, test: "#{name}_test.rb", test_command: "#{RbConfig.ruby} %{files}")
        # An `unplaceable` mutant is counted and out of the score; any other
        # reload verdict must be the fresh-process verdict.
        expected = unplaceable ? fresh.transform_values { |statuses| statuses.map { "unplaceable" } } : fresh
        assert_equal expected, reload, name
        refute_includes fresh.values.flatten, "unplaceable", name
      end
  end

  # #575, probes a to d: a builder whose arguments are constants is kept, so
  # another file that holds the class sees the mutant, and reload scores what
  # a fresh process scores. Before #575 each one was built again on reload.
  BUILDER_ARGUMENT_PROBES = {
    "builder_argument_a" => ["kept_constant(::Module.nesting.first, :AError)", "survived"],
    "builder_argument_b" => ["reopened_constant(::Module.nesting.first, :BConfig,", "killed"],
    "builder_argument_c" => ["reopened_constant(::Module.nesting.first, :CRow,", "killed"],
    "builder_argument_d" => ["reopened_constant(::Module.nesting.first, :DHelpers,", "killed"],
    "builder_argument_e" => ["reopened_constant(::Module.nesting.first, :ERow,", "killed"],
    "builder_argument_f" => ["reopened_constant(::Module.nesting.first, :FRow,", "killed"],
    # PR #711: a computed `const_set` in a builder block, or on a parameter,
    # leaves a builder with literal arguments kept, as before #575.
    "builder_argument_g" => ["reopened_constant(::Module.nesting.first, :GRow,", "killed"],
    "builder_argument_h" => ["reopened_constant(::Module.nesting.first, :HRow,", "killed"],
    # A top-level `class Struct` reopens the core class and shadows nothing.
    "builder_argument_j" => ["reopened_constant(::Module.nesting.first, :JRow,", "killed"]
  }.freeze

  def test_reload_keeps_a_builder_whose_arguments_are_constants
    BUILDER_ARGUMENT_PROBES.each do |name, (guard, status)|
      assert_includes Mutineer::JobPlan.keep_live_superclasses(File.read(File.join(ROOT, "#{name}.rb"))), guard, name
      sources = ["#{name}.rb", "#{name}_holders.rb"]
      reload = run_strategy("reload", sources: sources, test: "#{name}_test.rb")
      fresh = run_strategy("reload", sources: sources, test: "#{name}_test.rb", test_command: "#{RbConfig.ruby} %{files}")
      assert_equal fresh, reload, name
      assert_equal [status], reload.values.flatten.uniq, name
    end
  end

  # PR #711, probe i: a computed `const_set` in a builder block writes into
  # the named new class, so reload does not keep a builder written into it
  # by name. A kept `IOuter::Inner` was the replacing module, and its block
  # ran again on it: a false kill that a fresh process does not give.
  def test_reload_does_not_keep_a_builder_a_builder_block_const_set_may_replace
    text = File.read(File.join(ROOT, "builder_argument_i.rb"))
    refute_match(/ReloadGuards\.\w+\([^()]*, :Inner[,)]/, Mutineer::JobPlan.keep_live_superclasses(text))
    sources = %w[builder_argument_i.rb builder_argument_i_holders.rb]
    reload = run_strategy("reload", sources: sources, test: "builder_argument_i_test.rb")
    fresh = run_strategy("reload", sources: sources, test: "builder_argument_i_test.rb", test_command: "#{RbConfig.ruby} %{files}")
    # `IOuter.add` runs from the holders file, which reload does not load
    # again, so only the builder's own subject is compared here.
    assert_equal fresh["IOuter::Inner#big?"], reload["IOuter::Inner#big?"]
    assert_equal ["survived"], reload["IOuter::Inner#big?"]
  end

  # #533, R11, test the rule: a superclass that can name a class the file
  # builds again keeps its text (the same String comes back); any other call
  # superclass is wrapped as before.
  STALE_SUPERCLASSES = {
    "const_set(:Base, make)\nclass Q < Class.new(Base)\nend\n" => :as_written,
    "const_set(name, make)\nclass Q < Class.new(Base)\nend\n" => :as_written,
    # #699: a `send` with a computed method name may be that `const_set`.
    "send(m, :Base, make)\nclass Q < Class.new(Base)\nend\n" => :as_written,
    "send(m, :Base)\nclass Q < Class.new(Base)\nend\n" => :wrapped,
    # The narrow #699 rule: a splat or a computed second argument is not taken
    # as a `const_set`, though `send(m, name, make)` may be one. Counting it
    # would rebuild every builder of a file with common delegation (#699 open).
    "public_send(m, *args)\nclass Point < Struct.new(:x)\nend\n" => :wrapped,
    "send(m, name, make)\nclass Q < Class.new(Base)\nend\n" => :wrapped,
    "Errs.const_set(name, make)\nclass Q < Class.new(StandardError)\nend\n" => :wrapped,
    "const_set(name, make)\nclass Q < Class.new(StandardError)\nend\n" => :as_written,
    "Object.const_set(name, make)\nclass Q < Class.new(::StandardError)\nend\n" => :as_written,
    "class Object\nconst_set(name, make)\nend\nclass Q < DelegateClass(Array)\nend\n" => :as_written,
    "module Errs\nObject.class_eval { const_set(name, make) }\nclass Q < Class.new(::StandardError)\nend\nend\n" => :as_written,
    "module Errs\nklass.instance_exec { const_set(name, make) }\nend\nclass Q < Class.new(StandardError)\nend\n" => :as_written,
    # The computed `const_set` may write `Errs::Class`, which the bare `Class` then reads.
    "module Errs\nErrs.class_eval { const_set(name, make) }\nclass Q < Class.new(::StandardError)\nend\nend\n" => :as_written,
    "module Errs\nErrs.class_eval { const_set(name, make) }\nend\nclass Q < Class.new(::StandardError)\nend\n" => :wrapped,
    # A top-level computed `const_set` may write `Struct` itself.
    "const_set(name, make)\nclass Q < Struct.new(:a)\nend\n" => :as_written,
    # A `const_set` in a builder block writes into the new class (PR #711).
    "Tags = Class.new do\nconst_set(name, 1)\nend\nclass Q < Struct.new(:a)\nend\n" => :wrapped,
    # A `class Object` body in a builder block reopens the real `Object`.
    "Tags = Class.new do\nclass Object\nconst_set(name, make)\nend\nend\nclass Q < Struct.new(:a)\nend\n" => :as_written,
    "const_set(name, make)\nclass Q < Class.new(NS::Error)\nend\n" => :as_written,
    "module Errs\nconst_set(name, make)\nclass Q < Class.new(StandardError)\nend\nend\n" => :as_written,
    "module Errs\nconst_set(name, make)\nclass Q < Class.new(::StandardError)\nend\nend\n" => :as_written,
    "class Q < Struct.new(:a)\nend\ndef self.reg(n) = const_set(n, Class.new)\n" => :as_written,
    "base = Struct.new(:v)\nclass Q < Class.new(base)\nend\n" => :as_written,
    "base = Struct.new(:v)\nclass Q < base.itself\nend\n" => :as_written,
    "class Q < Class.new(@base)\nend\n" => :as_written,
    "class Q < Class.new($base)\nend\n" => :as_written,
    "class Q < Class.new($base ||= Object)\nend\n" => :as_written,
    "class Q < Class.new(@base = make)\nend\n" => :as_written,
    "class Q < Class.new(@@base)\nend\n" => :as_written,
    "base = Struct.new(:v)\nclass Q < Class.new { base }\nend\n" => :as_written,
    "fields = %i[x]\nclass Q < Struct.new(*fields)\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < build_base\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < (b = build_base)\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < Factory.build_base\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < Class.new(build_base)\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < send(:build_base)\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < method(:build_base).call\nend\n" => :as_written,
    "def self.build_base = Struct.new(:a)\nclass Q < Class.new(Factory.public_send(name))\nend\n" => :as_written,
    "class Q < Class.new(Factory.public_send(name))\nend\n" => :wrapped,
    "BASE = :build_base\ndef self.build_base = Struct.new(:a)\nclass Q < method(BASE).call\nend\n" => :as_written,
    "Fields = Struct.new(*build_names)\nclass Q < Class.new(Fields)\nend\n" => :as_written,
    "Fields = Struct.new(*NAMES)\nclass Q < Class.new(Fields)\nend\n" => :wrapped,
    "Fields = build_fields\nclass Q < DelegateClass(Fields)\nend\n" => :as_written,
    "A, Fields = 1, Struct.new(:v)\nclass Q < Class.new(Fields)\nend\n" => :as_written,
    "Fields ||= Struct.new(:v)\nclass Q < Class.new(Fields)\nend\n" => :as_written,
    "Billing::Fields = make\nclass Q < Class.new(Billing::Fields)\nend\n" => :as_written,
    "class Q < Struct.new(:a)\nend\n" => :wrapped,
    "class Q < DelegateClass(IO)\nend\n" => :wrapped,
    "FIELDS = %i[a b].freeze\nclass Q < Struct.new(*FIELDS)\nend\n" => :wrapped,
    "OPTS = { keyword_init: true }\nclass Q < Struct.new(:a, **OPTS)\nend\n" => :wrapped,
    "class Q < Struct.new(:a) { |k| k }\nend\n" => :wrapped,
    "class Q < Struct.new(:a) do\n  def x = @a\nend\nend\n" => :wrapped,
    "class Q < Struct.new(:a)\n  def self.new(*) = super\nend\n" => :wrapped,
    "Fields = Struct.new(:v)\nclass Q < Class.new(Fields)\nend\n" => :wrapped,
    "class Fields; end\nclass Q < Class.new(Fields)\nend\n" => :wrapped
  }.freeze

  def test_a_superclass_that_can_name_a_rebuilt_class_keeps_its_text
    STALE_SUPERCLASSES.each do |code, expected|
      rewritten = Mutineer::JobPlan.keep_live_superclasses(code)
      if expected == :as_written
        refute_includes rewritten, "kept_superclass", code
      else
        assert_includes rewritten, "kept_superclass", code
        refute Mutineer::Parser.invalid?(rewritten), rewritten
      end
    end
    # A file with no call superclass and no literal builder constant is the same String.
    STALE_SUPERCLASSES.each_key do |code|
      next unless code.start_with?("base = ", "fields = ", "def ", "class Q < Class.new(@", "class Q < Class.new($")

      assert_same code, Mutineer::JobPlan.keep_live_superclasses(code), code
    end
  end

  # #533: AE11. A superclass that reads a local or a method of the file keeps
  # its text, so a reload errors visibly with "superclass mismatch" instead of
  # keeping a stale parent.
  def test_reload_errors_on_a_superclass_that_can_name_a_rebuilt_class
    %w[stale_superclass_local stale_superclass_method].each do |name|
      doc = run_report("reload", sources: ["#{name}.rb"], test: "#{name}_test.rb")
      assert_equal ["error"], doc["rows"].values.flatten.uniq, name
      assert(doc["details"].all? { |detail| detail.include?("superclass mismatch") }, doc["details"].inspect)
    end
  end

  # #575: a builder whose splat reads a constant is kept now, so the superclass
  # that reads it is kept too, and reload scores what a fresh process scores.
  def test_reload_scores_a_superclass_that_reads_a_builder_with_a_constant_argument
    sources = ["stale_superclass_constant.rb"]
    rewritten = Mutineer::JobPlan.keep_live_superclasses(File.read(File.join(ROOT, sources.first)))
    assert_includes rewritten, "kept_superclass(::Module.nesting.first, :ConstDeep)"
    reload = run_strategy("reload", sources: sources, test: "stale_superclass_constant_test.rb")
    fresh = run_strategy("reload", sources: sources, test: "stale_superclass_constant_test.rb",
                                   test_command: "#{RbConfig.ruby} %{files}")
    assert_equal fresh, reload
    refute_includes reload.values.flatten, "error"
  end

  # #533: AE13, its first example. Reload keeps LiteralFields (#528), so
  # LiteralRow keeps the right parent, and the rows equal the redefine rows.
  def test_reload_scores_a_superclass_that_reads_a_kept_builder_constant
    %w[stale_superclass_literal_test.rb stale_superclass_literal_identity_test.rb].each do |test|
      rows = %w[reload redefine].to_h do |strategy|
        [strategy, run_strategy(strategy, sources: %w[stale_superclass_literal.rb], test: test)]
      end
      assert_equal rows["redefine"], rows["reload"], test
    end
    rows = run_strategy("reload", sources: %w[stale_superclass_literal.rb], test: "stale_superclass_literal_test.rb")
    assert_equal ["killed"], rows["LiteralFields#total"].uniq
    assert_equal ["killed"], rows["LiteralRow#three?"].uniq
    assert_equal ["survived"], rows["LiteralRow#weak?"].uniq
  end

end
