# frozen_string_literal: true

require_relative "test_helper"

# #392, metamorphic checks of Parser.invalid?. Example tests in parser_test.rb
# pin known cases; these check the rule across every operator's real edits.
# Each test runs a mutant twice, once on clean source and once on source that
# carries a line Prism 2 reports and Ruby loads, and requires the same valid
# result. A Ruby that rejects the line itself (4.1, #777) makes the original
# invalid, so there every mutant that keeps the line is invalid too.
class ParseErrorMetamorphicTest < Minitest::Test
  # Small files, so the test stays fast while every operator meets many shapes
  # of Ruby.
  CORPUS = Dir[File.expand_path("fixtures/*.rb", __dir__)].sort.freeze

  # Methods with a constant operator write: a parse error on Prism 2 and later
  # (#392), which Ruby 3.4 and 4.0 load. On Prism 1 each case compares clean with clean,
  # which must also agree.
  BROKEN = [
    "def __mutineer_broken\n  T += 1\nend\n",
    "def __mutineer_broken\n  T ||= 1\nend\n"
  ].freeze

  # Method bodies whose edits fall inside a constant operator write in a
  # method, which Prism 2 reports and Ruby 3.4 and 4.0 load. `C` stands for the constant;
  # the clean twin uses the local `c`, which has the same length, so each
  # mutant has the same offsets in both. Covers an edit inside the write, one
  # that wraps it (condition negation), and one that keeps only the operand
  # holding it (operand removal).
  ENCLOSING = [
    "C += 1 + 2 * 3",
    "C ||= (a > b) && true",
    "C &&= [a, b].map { |v| v - 1 }",
    "if C ||= a + 1\n    b\n  end",
    "return 1 unless C ||= a == b",
    "C ||= a ? b + 1 : nil",
    "x = C += a - b",
    "a || (C ||= b)",
    "(C &&= a) && b"
  ].freeze

  # An error the original already has, away from the edit, before or after
  # it, never changes whether a mutant is valid, when Ruby loads the original.
  def test_an_existing_error_away_from_the_edit_never_changes_validity
    pairs = 0
    CORPUS.each do |path|
      source = File.read(path)
      next unless Mutineer::Parser.parse_string(source).errors.empty?

      mutations_in(path, source).each do |mutation|
        expected = mutation.valid?(source) && RUBY_LOADS_CONSTANT_OP_WRITE
        BROKEN.each do |broken|
          assert_equal expected, mutation.valid?(source + broken), mismatch(source, mutation, "#{broken.lines.first.strip} after #{File.basename(path)}")
          moved = mutation.with(start_offset: mutation.start_offset + broken.bytesize,
                                end_offset: mutation.end_offset + broken.bytesize)
          assert_equal expected, moved.valid?(broken + source), mismatch(source, mutation, "#{broken.lines.first.strip} before #{File.basename(path)}")
          pairs += 2
        end
      end
    end
    assert_operator pairs, :>, 1000, "the corpus must yield enough mutants to mean something"
  end

  # An existing error that encloses or is wrapped by the edit keeps a mutant
  # valid exactly when the same edit is valid on the clean twin. That needs an
  # original Ruby loads: an edit can also remove the only line it rejects.
  def test_an_existing_error_around_the_edit_never_changes_validity
    pairs = 0
    ENCLOSING.each do |body|
      dirty = "def m(a, b)\n  #{body}\nend\n"
      clean = dirty.gsub(/\bC\b/, "c")
      assert_equal !RUBY_LOADS_CONSTANT_OP_WRITE, Mutineer::Parser.invalid?(dirty), "#{body.inspect}: the original"
      next unless RUBY_LOADS_CONSTANT_OP_WRITE

      assert_empty Mutineer::Parser.parse_string(clean).errors, "#{body.inspect} twin must parse clean"

      mutations = mutations_in("snippet.rb", dirty)
      # A wrapping mutant copies the constant into its replacement; its twin
      # copies the local.
      twins = mutations.map { |m| m.with(replacement: m.replacement.gsub(/\bC\b/, "c")) }
      assert_equal twins, mutations_in("snippet.rb", clean), "#{body.inspect}: both twins must give the same mutants"
      mutations.zip(twins) do |mutation, twin|
        assert_equal twin.valid?(clean), mutation.valid?(dirty), mismatch(dirty, mutation, body.inspect)
        pairs += 1
      end
    end
    assert_operator pairs, :>, 40, "the bodies must yield enough mutants to mean something" if RUBY_LOADS_CONSTANT_OP_WRITE
  end

  private

  # Every operator's mutants for each subject of the source.
  #
  # @return [Array<Mutineer::Mutation>]
  def mutations_in(path, source)
    program = Mutineer::Parser.parse_string(source).value
    subjects = path == "snippet.rb" ? [snippet_subject(program)] : Mutineer::Project.discover([path], macros: true)
    subjects.flat_map do |subject|
      # The same pairing as JobPlan.collect_jobs: an operator gets subjects of its kind only (#397).
      Mutineer::MutatorRegistry::ALL.filter_map do |name, klass|
        klass.new.mutations_for(subject, source) if Mutineer::MutatorRegistry.macro?(name) == subject.macro?
      end.flatten
    end
  end

  # The subject for a snippet's single method.
  #
  # @return [Mutineer::Subject]
  def snippet_subject(program)
    def_node = program.statements.body.first
    Mutineer::Subject.new(file: "snippet.rb", namespace: [], name: def_node.name, singleton: false, def_node: def_node)
  end

  # A failure message that names the line, the edit, and where the error is.
  #
  # @return [String]
  def mismatch(source, mutation, context)
    line = source.byteslice(0, mutation.start_offset).count("\n") + 1
    original = source.byteslice(mutation.start_offset...mutation.end_offset)
    "line #{line} [#{mutation.operator}] `#{original}` -> `#{mutation.replacement}` changed validity (#{context})"
  end
end
