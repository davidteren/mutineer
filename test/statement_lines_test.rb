# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

class StatementLinesTest < Minitest::Test
  # #593 sibling: the file requires prism, so it loads on its own.
  def test_statement_lines_loads_alone
    lib = File.expand_path("../lib", __dir__)
    _, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", 'require "mutineer/statement_lines"')
    assert status.success?, err
  end

  def lines_at(source, snippet)
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    Mutineer::StatementLines.for(def_node, source, source.index(snippet))
  end

  # #254: the right side of a multi-line `a && b` runs only sometimes, so it has
  # no lines, unless the caller asks for the statement's lines anyway.
  def test_the_right_side_of_a_multi_line_and_has_lines_only_when_asked
    source = <<~'RUBY'
      def f(age, verified)
        verified &&
          age > 17
      end
    RUBY
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    offset = source.index("age > 17")
    assert_empty Mutineer::StatementLines.for(def_node, source, offset)
    assert_equal [2, 3], Mutineer::StatementLines.for(def_node, source, offset, loose: true)
  end

  # The body of `x if c` runs only when `c` holds; loose mode gives its lines.
  def test_the_body_of_a_multi_line_if_modifier_has_lines_only_when_asked
    source = <<~'RUBY'
      def f(c)
        foo(1,
            two) if c
      end
    RUBY
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    offset = source.index("two")
    assert_empty Mutineer::StatementLines.for(def_node, source, offset)
    refute_empty Mutineer::StatementLines.for(def_node, source, offset, loose: true)
  end

  # Prism marks a `case`/`in` guard as a statement, and Ruby does not count it.
  # The lines of the `case` are those a test may have run.
  def test_the_pattern_and_guard_of_an_in_clause_have_the_lines_of_the_case
    source = <<~'RUBY'
      def f(cursor)
        x = case cursor
        in [ a, b ] if (a > 0) && list.any? { |v| v > b }
          c
        end
        d
      end
    RUBY
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    { "a, b" => "pattern", "a > 0" => "parenthesised guard", "v > b" => "block in a guard" }.each do |snippet, part|
      assert_equal [2, 3, 4, 5], Mutineer::StatementLines.in_pattern_lines(def_node, source.index(snippet)), part
    end
    ["cursor\n", "c\n  end", "d\nend"].each do |snippet|
      assert_empty Mutineer::StatementLines.in_pattern_lines(def_node, source.index(snippet)), snippet
    end
    assert_empty Mutineer::StatementLines.in_pattern_lines(nil, 0)
  end

  # An endless def's body is not marked as a statement, so no node above the
  # clause is one. The `case` then gives the lines.
  def test_an_in_clause_in_an_endless_def_has_the_lines_of_the_case
    source = <<~'RUBY'
      def f(v) = case v
        in [ n ] if n > 0
          n
        end
    RUBY
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first

    assert_equal [2, 3, 4], Mutineer::StatementLines.in_pattern_lines(def_node, source.index("n > 0"))
  end

  # #289: Ruby counts only the block opener of a call split across lines in a
  # one-line block. Strict mode drops that line, because the block opener
  # comes before the call on it; loose mode keeps it.
  def test_a_continuation_line_in_a_one_line_block_has_its_edge_lines_only_when_loose
    { "u + 1" => "def f(users)\n  users.map { |u| format(\"%s %s\",\n    u + 1,\n    u - 1) }\nend\n",
      "r + 1" => "def f(r)\n  pick = ->(r) { format(\"%d %d\",\n    r + 1,\n    r - 1) }\nend\n" }.each do |snippet, source|
      def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
      offset = source.index(snippet)

      assert_equal [3], Mutineer::StatementLines.for(def_node, source, offset), snippet
      assert_equal [2, 3, 4], Mutineer::StatementLines.for(def_node, source, offset, loose: true), snippet
    end
  end

  # #289: the def line counts when the file loads, so loose mode never gives it.
  def test_the_loose_lines_never_include_the_def_line
    source = "def f; [:a,\n  :b]; end\n"
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    offset = source.index(":b")

    assert_empty Mutineer::StatementLines.for(def_node, source, offset)
    assert_equal [2], Mutineer::StatementLines.for(def_node, source, offset, loose: true)
  end

  def test_a_later_entry_of_a_hash_belongs_to_the_hash
    source = <<~'RUBY'
      def f
        {
          a: 1,
          b: 2
        }
      end
    RUBY
    assert_equal (2..5).to_a, lines_at(source, "2")
  end

  def test_a_later_argument_of_a_call_belongs_to_the_call
    source = <<~'RUBY'
      def f
        build(
          a: 1,
          b: 2
        )
      end
    RUBY
    assert_equal (2..5).to_a, lines_at(source, "2")
  end

  # #435: a one-line block shares the call's line. Strict mode drops that line,
  # because other code on it can run without the block. The dropped line is
  # what ran_at_load? uses so the block's mutants match the call's.
  def test_a_one_line_block_shares_the_call_line_and_conditional_code_does_not
    source = <<~'RUBY'
      def greets(*names)
        names.each { |name| define_method("greet_#{name}") { "Hello, #{name}" } }
      end
    RUBY
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    ["greet_", "Hello, "].each do |snippet|
      offset = source.index(snippet)
      assert_empty Mutineer::StatementLines.for(def_node, source, offset), snippet
      assert_equal [2], Mutineer::StatementLines.shared_lines(def_node, source, offset), snippet
    end
    each = source.index("each")
    assert_equal [2], Mutineer::StatementLines.for(def_node, source, each)
    assert_empty Mutineer::StatementLines.shared_lines(def_node, source, each)

    conditional = "def f(k)\n  return 7 * 6 if k.nil?\n  k\nend\n"
    def_node = Mutineer::Parser.parse_string(conditional).value.statements.body.first
    offset = conditional.index("7 * 6")
    assert_empty Mutineer::StatementLines.for(def_node, conditional, offset)
    assert_empty Mutineer::StatementLines.shared_lines(def_node, conditional, offset)
  end

  def test_a_statement_inside_a_block_is_its_own_statement
    source = <<~'RUBY'
      def f(list)
        list.each do |x|
          puts(x,
            x)
        end
      end
    RUBY
    assert_equal (3..4).to_a, lines_at(source, "x)")
  end

  def test_the_other_branch_of_a_ternary_is_its_own_statement
    source = <<~'RUBY'
      def f
        value = true ?
          20 :
          raise("x")
      end
    RUBY
    assert_equal (4..4).to_a, lines_at(source, "raise")
  end

  # A heredoc body lies below its opener. Ruby counts the body line for an
  # assigned heredoc, and the opener line for a call such as `puts`.
  def test_a_heredoc_statement_spans_the_heredoc_body
    source = <<~'RUBY'
      def f
        puts(<<~TXT)
          #{false}
        TXT
      end
    RUBY
    assert_equal [2, 3, 4], lines_at(source, "false")
  end

  def test_an_assigned_heredoc_spans_the_interpolation_line
    source = <<~'RUBY'
      def f(count)
        s = <<~TXT
          #{count > 0}
        TXT
      end
    RUBY
    assert_equal [2, 3, 4], lines_at(source, "count > 0")
  end

  def test_a_call_inside_a_heredoc_interpolation_belongs_to_the_statement_with_the_opener
    source = <<~'RUBY'
      def f
        puts(<<~TXT)
          #{g(
            1)}
        TXT
      end
    RUBY
    assert_equal [2, 3, 4, 5], lines_at(source, "1)")
  end

  def test_a_statement_on_its_own_line_inside_an_interpolation_is_its_own_statement
    source = <<~'RUBY'
      def f(flag)
        x = "#{ if flag
          never
        end }"
      end
    RUBY
    assert_equal [3], lines_at(source, "never")
  end

  # The `def` line is counted when the file loads, so it is not a statement of the body.
  def test_the_body_of_an_endless_method_has_no_lines
    source = <<~'RUBY'
      def f =
        false
    RUBY
    assert_empty lines_at(source, "false")
  end

  # PR #188 review: code inside the statement that runs only sometimes gets no
  # lines, because the tests that ran the statement need not have run it.
  {
    "a later when condition" => ["case v\n  when :p then 1\n  when :q,\n       :r then 2\n  end", ":r"],
    "a later in pattern" => ["case v\n  in Integer then 1\n  in String |\n     Symbol then 2\n  end", "Symbol"],
    "a rescue class list" => ["begin\n    g\n  rescue ArgumentError,\n         TypeError\n    nil\n  end", "TypeError"],
    "a lambda default" => ["l = ->(a = g(\n    :m)) { a }", ":m"],
    "a block default" => ["list.each do |a = g(\n    :m)|\n    a\n  end", ":m"],
    "a rescue modifier" => ["x = a rescue g(\n    :m)", ":m"],
    "an or-assign value" => ["@x ||= g(\n    :m)", ":m"],
    "an and-assign value" => ["@x &&= g(\n    :m)", ":m"],
    "a defined? operand" => ["ok = defined?(g(\n    :m))", ":m"],
    "the right side of or" => ["ok = v ||\n    :m", ":m"],
    "the right side of and" => ["ok = v &&\n    :m", ":m"],
    "a safe navigation argument" => ["v&.g(:a,\n    :m)", ":m"],
    "a safe navigation operator-assign value" => ["v&.n += g(\n    :m)", ":m"],
    "an if modifier body" => ["g(:a,\n    :m) if v", ":m"],
    "an unless modifier body" => ["g(:a,\n    :m) unless v", ":m"],
    "an else branch" => ["x = if v then 1 else g(:a,\n    :m) end", ":m"],
    "a later pattern alternative" => ["ok = v in 1 |\n    :m", ":m"],
    "a later element of a required pattern" => ["v => [Integer,\n    :m]", ":m"]
  }.each do |shape, (body, snippet)|
    define_method("test_#{shape.tr(' ?-', '___')}_has_no_lines") do
      source = "def f(v, list)\n  #{body}\nend\n"
      assert_empty lines_at(source, snippet), shape
    end
  end

  # The condition of a modifier `if` runs whenever the statement does.
  def test_a_multi_line_condition_of_an_if_modifier_belongs_to_the_statement
    source = "def f(v)\n  g if h(:a,\n    :b)\nend\n"
    assert_equal [2, 3], lines_at(source, ":b")
  end

  def test_a_later_argument_in_a_when_body_still_belongs_to_its_statement
    source = "def f(v)\n  case v\n  when :p\n    g(1,\n      2)\n  end\nend\n"
    assert_equal [4, 5], lines_at(source, "2)")
  end

  def test_a_default_argument_has_no_lines
    source = <<~'RUBY'
      def work(a =
                sent)
        a
      end
    RUBY
    assert_empty lines_at(source, "sent")
  end

  # A line that holds code outside the statement is counted without the statement.
  def test_a_statement_on_the_def_line_drops_the_def_line_and_the_end_line
    source = <<~'RUBY'
      def f; g(:a,
        :b); end
    RUBY
    assert_empty lines_at(source, ":b")
  end

  def test_a_statement_after_another_on_its_first_line_drops_that_line
    source = <<~'RUBY'
      def f(done)
        return 0 if done; g(:a,
          :b)
      end
    RUBY
    assert_equal [3], lines_at(source, ":b")
  end

  def test_a_statement_in_a_one_line_brace_block_drops_the_shared_lines
    source = <<~'RUBY'
      def f(list)
        list.each { |x| g(x,
          :b) }
      end
    RUBY
    assert_empty lines_at(source, ":b")
  end

  def test_a_statement_in_a_lambda_drops_the_line_of_the_lambda
    source = <<~'RUBY'
      def f
        cb = ->(x) { g(x,
          :b)
        }
      end
    RUBY
    assert_equal [3], lines_at(source, ":b")
  end

  def test_a_statement_in_a_one_line_loop_drops_the_line_of_the_condition
    source = <<~'RUBY'
      def f(c)
        while c; g(:a,
          :b); end
      end
    RUBY
    assert_empty lines_at(source, ":b")
  end

  def test_a_comment_after_a_statement_keeps_its_last_line
    source = <<~'RUBY'
      def f
        g(:a,
          :b) # why
      end
    RUBY
    assert_equal [2, 3], lines_at(source, ":b")
  end

  # Ruby counts the line when it checks the condition, also when the body never runs.
  def test_the_body_of_a_while_modifier_has_no_lines
    source = <<~'RUBY'
      def f(flag)
        g(:a,
          :b) while flag
      end
    RUBY
    assert_empty lines_at(source, ":b")
  end

  def test_the_body_of_an_until_modifier_has_no_lines
    source = <<~'RUBY'
      def f(flag)
        g(:a,
          :b,
          :c) until flag
      end
    RUBY
    assert_empty lines_at(source, ":b")
  end

  def test_the_body_of_a_begin_end_while_runs_with_its_statement
    source = <<~'RUBY'
      def f(flag)
        begin
          g(:a,
            :b)
        end while flag
      end
    RUBY
    assert_equal [3, 4], lines_at(source, ":b")
  end

  # #209: the code of a one-line def that runs each time the method runs.
  def test_runs_with_method_only_for_code_that_runs_on_every_call
    {
      ["def f(c) = c + 1", "c + 1"] => true,
      ["def f(c); c + 1; end", "c + 1"] => true,
      ["def f(c); a; b; end", "a"] => true,
      ["def f(c); a; b; end", "b"] => false, # not the first statement
      ["def f(c) = (c + 1)", "c + 1"] => true, # parentheses run their first statement
      ["def f(c) = begin; c + 1; end", "c + 1"] => true,
      ["def f(c) = (a; b)", "a"] => true,
      ["def f(c) = (a; b)", "b"] => false, # not the first statement in them
      ["def f(c) = c.map { _1 * 2 }", "_1 * 2"] => false, # a block body
      ["def f(c); a += 1 while c; end", "1"] => false, # a loop body
      ["def f(c); a += 1 while c; end", "c;"] => true, # the loop condition
      ["def f(c); 7 if c; end", "7"] => false,
      ["def f(c) = c ? 1 : 2", "1"] => false,
      ["def f(c) = case c when 1 then :x end", ":x"] => false,
      ["def f(c) = g(c) rescue 1", "1"] => false,
      ["def f(c) = g(c) rescue 1", "g(c)"] => true,
      ["def f(c = 1) = c", "1"] => false # a default parameter
    }.each do |(source, snippet), expected|
      def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
      actual = Mutineer::StatementLines.runs_with_method?(def_node, source.index(snippet))
      assert_equal expected, actual, "#{source} at #{snippet}"
    end
  end

  # #493: the lines of each call that holds a block or lambda around the
  # offset. The reach probe is added only for a mutant in such a block.
  def test_enclosing_block_lines_are_the_lines_of_each_call_that_holds_the_block
    macro = <<~'RUBY'
      def self.language_field
        normalizers[:language] = ->(value) { value.strip }
        limits[:language] = 35
        checks << proc do |record|
          record.errors << :invalid unless record.language == record.language.downcase
        end
        validate { |r| r.ok? } if strict
        fields.each do |field|
          rules.push(proc { field.size })
        end
      end
    RUBY
    {
      "xs.each { |x| keep(x) }" => ["keep", [2]],                # a one-line block on a call
      macro => ["value.strip", [2]]                              # a lambda literal as an argument
    }.each do |source, (snippet, expected)|
      source = "def f(xs)\n  #{source}\nend\n" unless source.start_with?("def")
      assert_equal expected, block_lines(source, snippet), snippet
    end
    assert_equal [4, 5, 6], block_lines(macro, "downcase"), "a multi-line do ... end block"
    assert_equal [8, 9, 10], block_lines(macro, "field.size"), "a block in a block: both statements, line 9 once"
    assert_empty block_lines(macro, "35"), "a mutant outside any block"
    assert_empty block_lines(macro, "r.ok?"), "the call runs only sometimes"
    # The check is for the call that holds the block, not for the mutant's
    # place inside the block.
    assert_equal [4, 5, 6], block_lines(macro, ":invalid"), "the body of a modifier inside the block"
    assert_empty Mutineer::StatementLines.enclosing_block_lines(nil, macro, 0)

    # The Rails form of #493: the lambda is an argument of a macro call.
    rails = "def self.language_field\n  normalizes :language, with: ->(value) { value.strip }\nend\n"
    assert_equal [2], block_lines(rails, "value.strip")
  end

  def block_lines(source, snippet)
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    Mutineer::StatementLines.enclosing_block_lines(def_node, source, source.index(snippet))
  end

  # #589: a mutant that replaces the whole `base *= 2 if double` changes the
  # statement, which runs when its line runs. A mutant inside the branch
  # still has no lines, and one that covers the whole body gives the body
  # statement.
  def test_a_mutant_that_replaces_a_whole_statement_gives_that_statement
    source = "def price(base, double = true)\n  base *= 2 if double\n  base + 0\nend\n"
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    whole = "base *= 2 if double"
    start = source.index(whole)
    assert_equal [2], Mutineer::StatementLines.for(def_node, source, start, upto: start + whole.size)
    assert_empty Mutineer::StatementLines.for(def_node, source, start, upto: start + "base *= 2".size)
    assert_empty Mutineer::StatementLines.for(def_node, source, start)
    one = "def f(x)\n  x * 2\nend\n"
    one_def = Mutineer::Parser.parse_string(one).value.statements.body.first
    body = one_def.body.location
    assert_equal [2], Mutineer::StatementLines.for(one_def, one, body.start_offset, upto: body.end_offset)
  end

  # #589, test the rule: for every mutant of three lib files, `upto:` changes
  # the answer only when a statement lies whole inside the mutant.
  def test_upto_changes_the_statement_only_for_a_mutant_that_holds_one
    changed = 0
    %w[statement_lines.rb mutation.rb project_path.rb].each do |name|
      path = File.expand_path("../lib/mutineer/#{name}", __dir__)
      source = File.binread(path)
      Mutineer::Project.discover([path]).each do |subject|
        Mutineer::MutatorRegistry::ALL.each_value do |operator|
          operator.new.mutations_for(subject, source).each do |m|
            plain = Mutineer::StatementLines.for(subject.def_node, source, m.start_offset)
            cut = Mutineer::StatementLines.for(subject.def_node, source, m.start_offset, upto: m.end_offset)
            next if plain == cut

            changed += 1
            inside = []
            walk = ->(n) { inside << n if n.newline? && n.location.start_offset >= m.start_offset && n.location.end_offset <= m.end_offset; n.compact_child_nodes.each(&walk) }
            walk.call(subject.def_node.body)
            refute_empty inside, "#{name} #{m.inspect}"
          end
        end
      end
    end
    assert_operator changed, :>, 0
  end
end
