# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

class MutantIdTest < Minitest::Test
  ID = Mutineer::MutantId
  PATH = "lib/x.rb"

  def subject(name: :total, namespace: ["Pricing"], singleton: false)
    Mutineer::Subject.new(file: "x.rb", namespace: namespace, name: name,
                          singleton: singleton, def_node: nil)
  end

  def mutation(src, token, op: :arithmetic, replacement: "-")
    off = src.index(token)
    Mutineer::Mutation.new(start_offset: off, end_offset: off + token.length,
                           replacement: replacement, operator: op)
  end

  def test_deterministic_across_calls
    src = "def total(a, b)\n  a + b\nend\n"
    m = mutation(src, "+")
    assert_equal ID.for(subject, m, src, path: PATH), ID.for(subject, m, src, path: PATH)
  end

  def test_fixed_length_lowercase_hex
    src = "a + b"
    id = ID.for(subject, mutation(src, "+"), src, path: PATH)
    assert_equal 12, id.length
    assert_match(/\A[0-9a-f]{12}\z/, id)
  end

  def test_job_plan_collects_mutants_from_a_latin1_source_with_a_utf8_path
    Dir.mktmpdir do |root|
      rel = "café.rb"
      path = File.join(root, rel)
      source = "# encoding: ISO-8859-1\nclass Example\n  def label\n    'café'\n  end\nend\n".encode(Encoding::ISO_8859_1)
      File.binwrite(path, source)
      config = Mutineer::Config.new(sources: [path], project_root: root)

      jobs, = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[string_literal]))

      assert_equal 1, jobs.size
      assert_match(/\A[0-9a-f]{12}\z/, jobs.first[2])
    end
  end

  def test_differs_by_operator
    src = "a + b"
    m1 = mutation(src, "+", op: :arithmetic)
    m2 = mutation(src, "+", op: :literal_mutation)
    refute_equal ID.for(subject, m1, src, path: PATH), ID.for(subject, m2, src, path: PATH)
  end

  def test_differs_by_token
    src = "a + b - c"
    refute_equal ID.for(subject, mutation(src, "+"), src, path: PATH),
                 ID.for(subject, mutation(src, "-"), src, path: PATH)
  end

  def test_differs_by_subject
    src = "a + b"
    m = mutation(src, "+")
    refute_equal ID.for(subject(name: :total), m, src, path: PATH),
                 ID.for(subject(name: :other), m, src, path: PATH)
  end

  def test_differs_by_occurrence
    src = "a + b"
    m = mutation(src, "+")
    refute_equal ID.for(subject, m, src, 0, path: PATH), ID.for(subject, m, src, 1, path: PATH)
  end

  # The core invariant: inserting an unrelated leading line shifts every byte
  # offset, but the id is unchanged because it is keyed on token CONTENT, not the
  # offset — an offset-keyed id would break here.
  def test_invariant_to_leading_inserted_line
    src1 = "a + b"
    src2 = "# an unrelated new comment\na + b"
    assert_equal ID.for(subject, mutation(src1, "+"), src1, path: PATH),
                 ID.for(subject, mutation(src2, "+"), src2, path: PATH)
  end

  # for_subject assigns occurrence so identical (operator, token) twins get
  # distinct ids — e.g. the two `+` in `a + b + c`.
  def test_for_subject_disambiguates_twin_tokens
    src = "a + b + c"
    first = mutation(src, "+")
    second_off = src.index("+", first.start_offset + 1)
    second = Mutineer::Mutation.new(start_offset: second_off, end_offset: second_off + 1,
                                    replacement: "-", operator: :arithmetic)
    ids = ID.for_subject(subject, src, [first, second], path: PATH)
    assert_equal 2, ids.length
    assert_equal 2, ids.uniq.length
  end

  # A mutant's id for the source at `rel` under `root`, found by discovering the
  # file's subjects exactly as a run does.
  def ids_for(root, rel, name)
    file = File.join(root, rel)
    subject = Mutineer::Project.discover([file]).find { |s| s.name == name }
    source = Mutineer::Parser.read(file)
    mutations = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source)
    ID.for_subject(subject, source, mutations, path: Mutineer::ProjectPath.relative(file, root))
  end

  def write(root, rel, body)
    FileUtils.mkdir_p(File.dirname(File.join(root, rel)))
    File.write(File.join(root, rel), body)
  end

  # #126: owner-less methods in two files share the qualified name "#label".
  def test_same_ownerless_method_in_two_files_gets_different_ids
    Dir.mktmpdir do |root|
      write(root, "lib/a.rb", "def label(a, b)\n  a + b\nend\n")
      write(root, "lib/b.rb", "def label(a, b)\n  a + b\nend\n")
      refute_equal ids_for(root, "lib/a.rb", :label), ids_for(root, "lib/b.rb", :label)
    end
  end

  # #126: a class reopened in two files shares the qualified name too.
  def test_reopened_class_in_two_files_gets_different_ids
    Dir.mktmpdir do |root|
      body = "class Pricing\n  def total(a, b)\n    a + b\n  end\nend\n"
      write(root, "lib/pricing.rb", body)
      write(root, "lib/pricing/extra.rb", body)
      refute_equal ids_for(root, "lib/pricing.rb", :total), ids_for(root, "lib/pricing/extra.rb", :total)
    end
  end

  def test_path_spellings_and_symlinked_root_give_the_same_path
    Dir.mktmpdir do |dir|
      root = File.join(dir, "real")
      write(root, "lib/x.rb", "x = 1\n")
      link = File.join(dir, "link")
      File.symlink(root, link)
      spellings = [["lib/x.rb", root], ["./lib/x.rb", root], [File.join(root, "lib/x.rb"), root],
                   ["lib/x.rb", link], [File.join(link, "lib/x.rb"), root], [File.join(root, "lib/x.rb"), link]]
      spellings.each do |path, r|
        assert_equal "lib/x.rb", Mutineer::ProjectPath.relative(path, r), "#{path} under #{r}"
      end
    end
  end

  def test_path_spellings_give_the_same_id
    Dir.mktmpdir do |dir|
      root = File.join(dir, "real")
      write(root, "lib/x.rb", "def total(a, b)\n  a + b\nend\n")
      link = File.join(dir, "link")
      File.symlink(root, link)
      assert_equal ids_for(root, "lib/x.rb", :total), ids_for(link, "lib/x.rb", :total)
      assert_equal ids_for(root, "lib/x.rb", :total), ids_for(root, "./lib/x.rb", :total)
    end
  end

  def test_differs_by_path
    src = "a + b"
    m = mutation(src, "+")
    refute_equal ID.for(subject, m, src, path: "lib/a.rb"), ID.for(subject, m, src, path: "lib/b.rb")
  end

  def test_path_is_required
    src = "a + b"
    assert_raises(ArgumentError) { ID.for(subject, mutation(src, "+"), src) }
    assert_raises(ArgumentError) { ID.for_subject(subject, src, [mutation(src, "+")]) }
  end

  # The 1.x formula (format 2), pinned from this tree before format 3.
  # `lib/shop.rb` `Shop#pick` line 4, operator `collection_method`, is the
  # mutant `3e6f2df2f256` named on the last 1.x release after #460 declined
  # line 3. Checked with this tree's format-2 `MutantId.for` before the change.
  def test_legacy_for_is_the_1_x_formula
    src = "def total(a, b)\n  a + b\nend\n"
    m = mutation(src, "+")
    assert_equal "e4ac641aa693", ID.legacy_for(subject, m, src, path: PATH)
    assert_equal "5af122e61d4f", ID.legacy_for(subject, m, src, 1, path: PATH)
    assert_equal %w[e4ac641aa693 5af122e61d4f], ID.legacy_for_subject(subject, src, [m, m], path: PATH)

    shop = "class Shop\n  def pick(xs, ys)\n    xs.first\n    ys.first\n  end\nend\n"
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "lib"))
      File.write(File.join(root, "lib/shop.rb"), shop)
      file = File.join(root, "lib/shop.rb")
      found = Mutineer::Project.discover([file]).first
      source = File.read(file)
      operator = Mutineer::Mutators::CollectionMethod.new
      live = operator.mutations_for(found, source)
      line4 = live.find { |mutation| Mutineer::Parser.line_at(source, mutation.start_offset) == 4 }
      legacy = ID.legacy_for_subject(found, source, live, path: "lib/shop.rb")
      assert_equal "3e6f2df2f256", legacy[live.index(line4)]
    end
  end

  # The `string_literal` mutation of the one string in `source`.
  def string_mutation(source)
    def_node = Mutineer::Parser.parse_string(source).value.statements.body.first
    target = Mutineer::Subject.new(file: "x.rb", namespace: [], name: :sep, singleton: false, def_node: def_node)
    Mutineer::Mutators::StringLiteral.new.mutations_for(target, source).first
  end

  def sep_source(body) = "def sep\n  \"#{body}\"\nend\n"

  # #688: emptying `" "` and filling `""` are different edits.
  def test_a_whitespace_only_string_and_an_empty_string_get_different_ids
    empty = sep_source("")
    empty_id = ID.for(subject, string_mutation(empty), empty, path: PATH)
    [" ", "  ", "\t", "\n", " \t\n "].each do |body|
      src = sep_source(body)
      m = string_mutation(src)
      assert_equal " ", ID.normalized_token(m, src), body.inspect
      refute_equal empty_id, ID.for(subject, m, src, path: PATH), body.inspect
    end
    assert_equal "", ID.normalized_token(string_mutation(empty), empty)
    words = sep_source("  two \t words ")
    assert_equal "two words", ID.normalized_token(string_mutation(words), words)
  end

  # The 1.x id keeps its own token, or `mutineer migrate` finds no old id.
  def test_the_1_x_id_of_a_whitespace_only_string_hashes_an_empty_token
    formula = [PATH, "Pricing#total", "string_literal", "", 0].join("\x00")
    expected = Digest::SHA256.hexdigest(formula)[0, 12]
    ["", " ", "\t"].each do |body|
      src = sep_source(body)
      assert_equal expected, ID.legacy_for(subject, string_mutation(src), src, path: PATH), body.inspect
    end
  end

  # #538: an invalid byte in the token raises in no id method.
  def test_an_invalid_byte_in_the_token_does_not_raise
    src = "a + b # \xFF \n".b.force_encoding(Encoding::UTF_8)
    m = Mutineer::Mutation.new(start_offset: 0, end_offset: src.bytesize, replacement: "", operator: :arithmetic)
    refute_predicate src, :valid_encoding?
    ids = [ID.for(subject, m, src, path: PATH), *ID.for_subject(subject, src, [m], path: PATH)]
    legacy = [ID.legacy_for(subject, m, src, path: PATH), *ID.legacy_for_subject(subject, src, [m], path: PATH)]
    assert_equal 1, ids.uniq.size
    assert_equal 1, legacy.uniq.size
  end

  def test_edit_outside_the_subject_keeps_ids
    Dir.mktmpdir do |root|
      write(root, "lib/x.rb", "def total(a, b)\n  a + b\nend\n")
      before = ids_for(root, "lib/x.rb", :total)
      write(root, "lib/x.rb", "# new comment\ndef other\n  1 - 2\nend\n\ndef total(a, b)\n  a + b\nend\n")
      assert_equal before, ids_for(root, "lib/x.rb", :total)
    end
  end

  def test_source_outside_the_root_uses_its_absolute_real_path
    Dir.mktmpdir do |dir|
      root = File.join(dir, "project")
      FileUtils.mkdir_p(root)
      write(dir, "elsewhere/x.rb", "x = 1\n")
      outside = File.join(dir, "elsewhere/x.rb")
      rel = Mutineer::ProjectPath.relative(outside, root)
      assert_equal File.realpath(outside), rel
      assert_equal rel, Mutineer::ProjectPath.relative("../elsewhere/x.rb", root)
    end
  end

  # Documented trade-off: ids follow the project root.
  def test_same_file_under_two_roots_gets_different_ids
    Dir.mktmpdir do |root|
      write(root, "lib/x.rb", "def total(a, b)\n  a + b\nend\n")
      refute_equal ids_for(root, "lib/x.rb", :total), ids_for(File.join(root, "lib"), "x.rb", :total)
    end
  end

  # Pinned from this formula before subject_ordinal existed: a subject whose
  # name is unique in its file (ordinal 0) must keep exactly this id.
  def test_subject_ordinal_zero_keeps_the_id
    src = "def total(a, b)\n  a + b\nend\n"
    m = mutation(src, "+")
    assert_equal "76a4e32b8b23", ID.for(subject, m, src, path: PATH)
    assert_equal "76a4e32b8b23", ID.for(subject, m, src, path: PATH, subject_ordinal: 0)
    assert_equal %w[76a4e32b8b23 2a6f92249b21], ID.for_subject(subject, src, [m, m], path: PATH, subject_ordinal: 0)
    refute_equal "76a4e32b8b23", ID.for(subject, m, src, path: PATH, subject_ordinal: 1)
    assert_equal ID.for(subject, m, src, path: PATH, subject_ordinal: 1),
                 ID.for_subject(subject, src, [m], path: PATH, subject_ordinal: 1).first
  end

  # Two owner-less `def index` in two DSL blocks of ONE file share the path and
  # the qualified name "#index"; the per-file subject ordinal tells them apart.
  def test_same_name_subjects_in_one_file_get_distinct_ids
    Dir.mktmpdir do |root|
      body = "describe 'a' do\n  def index(a, b)\n    a + b\n  end\nend\n" \
             "describe 'b' do\n  def index(a, b)\n    a + b\n  end\nend\n"
      write(root, "spec/r.rb", body)
      config = Mutineer::Config.new(sources: [File.join(root, "spec/r.rb")], project_root: root)
      jobs, = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[arithmetic]))
      assert_equal 2, jobs.size
      assert_equal ["#index"], jobs.map { |j| j[0].qualified_name }.uniq
      assert_equal 2, jobs.map { |j| j[2] }.uniq.size
      # The first subject keeps the id it has without an ordinal.
      assert_equal ids_for(root, "spec/r.rb", :index), [jobs.first[2]]
    end
  end

  def test_two_identical_macros_get_distinct_ids
    Dir.mktmpdir do |root|
      path = File.join(root, "card.rb")
      source = "class Card\n  validates :name, presence: true\n  validates :name, presence: true\nend\n"
      File.write(path, source)
      config = Mutineer::Config.new(sources: [path], project_root: root, operators: %w[macro_removal])
      jobs, = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[macro_removal]))
      assert_equal 2, jobs.size
      assert_equal ["Card.validates(:name)"], jobs.map { |job| job[0].qualified_name }.uniq
      relative = Mutineer::ProjectPath.relative(path, root)
      jobs.each_with_index do |(subject, mutation, id), occurrence|
        assert_equal ID.for(subject, mutation, source, occurrence, path: relative), id
      end
      refute_equal jobs[0][2], jobs[1][2]
    end
  end

  MACRO_PAIR = "  validates :name, presence: true, if: :live?\n" \
               "  validates :name, length: { maximum: 9 }, if: :live?\n"

  # [call, operator, mutated text, id] per macro mutant of a Card with this body.
  def macro_rows(body, *spellings)
    Dir.mktmpdir do |root|
      write(root, "card.rb", "class Card\n#{body}end\n")
      spellings = ["card.rb"] if spellings.empty?
      config = Mutineer::Config.new(sources: spellings.map { |path| File.join(root, path) }, project_root: root)
      jobs, _ignored, source_map = Mutineer::JobPlan.collect_jobs(
        config, Mutineer::MutatorRegistry.resolve(%w[macro_removal macro_option_removal])
      )
      jobs.map do |subject, mutation, id|
        text = source_map.fetch(subject.file).byteslice(mutation.start_offset...mutation.end_offset)
        [subject.node.location.slice, mutation.operator, text, id]
      end
    end
  end

  # #661: ids of the macro calls do not hold the number of the call.
  def test_a_new_macro_call_above_keeps_the_ids_of_the_later_calls
    before = macro_rows(MACRO_PAIR)
    after = macro_rows("  validates :name, format: /x/\n#{MACRO_PAIR}")
    refute_empty before
    assert_empty before - after
    assert_equal after.size, after.map(&:last).uniq.size
  end

  # The limit of #661 (#833): equal text takes its number in source order.
  def test_an_identical_macro_call_above_takes_the_first_occurrence
    call = "  validates :name, presence: true\n"
    one = macro_rows(call)
    two = macro_rows(call * 2)
    assert_equal 1, one.size
    assert_equal one.first, two.first
    assert_equal 2, two.map(&:last).uniq.size
  end

  # #833: the same limit for one option that two different calls share.
  def test_a_new_macro_call_with_a_shared_option_above_moves_that_option_id
    before = macro_rows(MACRO_PAIR)
    after = macro_rows("  validates :name, format: /x/, if: :live?\n#{MACRO_PAIR}")
    whole = ->(rows) { rows.select { |row| row[1] == :macro_removal } }
    option = ->(rows) { rows.select { |row| row[1] == :macro_option_removal && row[2].include?("if: :live?") } }
    assert_empty whole.(before) - whole.(after)
    assert_equal [2, 3], [option.(before).size, option.(after).size]
    assert_equal option.(before).map(&:last), option.(after).map(&:last).first(2)
    assert_includes option.(after).first.first, "format: /x/"
  end

  def test_a_macro_file_given_under_two_path_spellings_gets_one_id_set
    once = macro_rows(MACRO_PAIR).map(&:last)
    assert_equal once, macro_rows(MACRO_PAIR, "card.rb", "./card.rb").map(&:last).uniq
  end

  # The occurrence count is per file: an equal call in another file does not move an id.
  def test_an_equal_macro_call_in_another_file_keeps_the_ids
    Dir.mktmpdir do |root|
      paths = %w[a/card.rb b/card.rb].map do |path|
        write(root, path, "class Card\n  validates :name, presence: true\nend\n")
        File.join(root, path)
      end
      ids = lambda do |sources|
        config = Mutineer::Config.new(sources: sources, project_root: root)
        jobs, = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[macro_removal]))
        jobs.select { |subject, _, _| subject.file == paths.last }.map { |_, _, id| id }
      end
      alone = ids.([paths.last])
      assert_equal 1, alone.size
      assert_equal alone, ids.(paths)
    end
  end

  def test_existing_ids_do_not_change_with_macro_operators
    Dir.mktmpdir do |root|
      source = File.read(File.expand_path("fixtures/calculator.rb", __dir__))
      source = source.sub("class Calculator\n", "class Calculator\n  validates :name, presence: true\n")
      path = File.join(root, "calculator.rb")
      File.write(path, source)
      config = Mutineer::Config.new(sources: [path], project_root: root)
      defaults = Mutineer::MutatorRegistry.resolve(Mutineer::MutatorRegistry::DEFAULT_NAMES)
      both = Mutineer::MutatorRegistry.resolve(
        Mutineer::MutatorRegistry::DEFAULT_NAMES + Mutineer::MutatorRegistry::MACRO_NAMES
      )
      default_jobs, = Mutineer::JobPlan.collect_jobs(config, defaults)
      both_jobs, = Mutineer::JobPlan.collect_jobs(config, both)
      def_ids = both_jobs.reject { |subject, _, _| subject.macro? }.map { |_, _, id| id }
      assert_equal default_jobs.map { |_, _, id| id }, def_ids
      assert both_jobs.any? { |subject, _, _| subject.macro? }
    end
  end
end
