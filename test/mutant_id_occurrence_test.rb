# frozen_string_literal: true

require_relative "test_helper"

# A declined candidate takes an occurrence number, so a later mutant keeps its
# id when a decline rule changes (#508).
class MutantIdOccurrenceTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  ID = Mutineer::MutantId

  # R22: numbering over the candidates, declined ones included, is what
  # `for_subject` gives a live mutation. An empty corpus cannot pass.
  def test_an_id_does_not_depend_on_which_candidates_are_declined
    corpus = self.class.corpus
    assert_operator corpus[:declined], :>, 100
    assert_operator corpus[:shifted], :>, 0
    assert corpus[:checked].positive?
  end

  # The same corpus: format 3 is hashed first, so no current id is a 1.x id.
  def test_no_current_id_equals_a_1_x_id
    corpus = self.class.corpus
    shared = corpus[:current] & corpus[:legacy]
    assert_empty shared
    assert corpus[:current].size > 100
  end

  # AE7. Shop#pick, path lib/shop.rb, operator collection_method. Today's
  # operator declines line 3. A subclass that declines nothing still gives
  # line 4 the same id. An ignore of that subclass's line 3 id suppresses
  # nothing under today's operator.
  def test_a_new_decline_rule_keeps_the_id_of_a_later_swap
    source = "class Shop\n  def pick(xs, ys)\n    xs.first\n    ys.first\n  end\nend\n"
    open = Class.new(Mutineer::Mutators::CollectionMethod) do
      def equivalent_swap?(_node) = false
    end
    real = ids_by_line(Mutineer::Mutators::CollectionMethod, source)
    opened = ids_by_line(open, source)

    assert_equal "a7d42844c460", real[[4, "first"]]
    assert_equal real[[4, "first"]], opened[[4, "first"]]
    refute_equal opened[[3, "first"]], real[[4, "first"]]

    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "lib"))
      File.write(File.join(root, "lib/shop.rb"), source)
      line3 = opened[[3, "first"]]
      config = Mutineer::Config.new(sources: [File.join(root, "lib/shop.rb")], ignore: [line3],
                                    project_root: root, operators: %w[collection_method])
      _jobs, ignored, = Mutineer::JobPlan.collect_jobs(config, [Mutineer::Mutators::CollectionMethod])
      assert_empty ignored
      assert_equal [line3], Mutineer::CLI.unmatched_ignore_ids(config, collect_extras(config))
    end
  end

  # The returned array follows `mutations`. Occurrence numbers still follow
  # `candidates`, including a declined candidate the caller left out of the
  # live list.
  def test_for_subject_returns_ids_in_mutations_order
    source = "a + b + c"
    subject = Mutineer::Subject.new(file: "x.rb", namespace: ["Pricing"], name: :total,
                                    singleton: false, def_node: nil)
    first_at = source.index("+")
    second_at = source.index("+", first_at + 1)
    first = Mutineer::Mutation.new(start_offset: first_at, end_offset: first_at + 1,
                                   replacement: "-", operator: :arithmetic)
    second = Mutineer::Mutation.new(start_offset: second_at, end_offset: second_at + 1,
                                    replacement: "-", operator: :arithmetic)
    declined = Mutineer::Mutation.new(start_offset: first_at, end_offset: first_at + 1,
                                      replacement: "-", operator: :arithmetic)
    mutations = [second, first]

    assert_equal [ID.for(subject, second, source, 2, path: "lib/x.rb"),
                  ID.for(subject, first, source, 0, path: "lib/x.rb")],
                 ID.for_subject(subject, source, mutations, path: "lib/x.rb",
                                candidates: [first, declined, second])
  end

  # #688: a `" "` is no twin of a `""` in format 3. In 1.x it was one, and the
  # 1.x numbering must stay, or `mutineer migrate` maps the wrong id.
  def test_a_whitespace_only_string_is_a_twin_of_an_empty_string_only_in_1_x
    source = "def seps\n  [\"\", \" \", \"\"]\nend\n"
    subject = Mutineer::Subject.new(file: "x.rb", namespace: [], name: :seps, singleton: false,
                                    def_node: Mutineer::Parser.parse_string(source).value.statements.body.first)
    mutations = Mutineer::Mutators::StringLiteral.new.mutations_for(subject, source)

    assert_equal [0, 0, 1], ID.with_occurrences(mutations, source) { |_item, occ| occ }
    assert_equal [0, 1, 2], ID.with_occurrences(mutations, source, legacy: true) { |_item, occ| occ }
    expected = mutations.each_with_index.map { |m, occ| ID.legacy_for(subject, m, source, occ, path: "lib/x.rb") }
    assert_equal expected, ID.legacy_for_subject(subject, source, mutations, path: "lib/x.rb")
  end

  def test_with_occurrences_raises_for_a_mutation_outside_its_candidates
    source = "def total(a, b)\n  a + b\nend\n"
    subject = Mutineer::Subject.new(file: "x.rb", namespace: [], name: :total, singleton: false,
                                    def_node: Mutineer::Parser.parse_string(source).value.statements.body.first)
    mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
    other = Mutineer::Mutation.new(start_offset: mutation.start_offset, end_offset: mutation.end_offset,
                                   replacement: mutation.replacement, operator: mutation.operator)
    error = assert_raises(ArgumentError) do
      ID.with_occurrences([mutation, other], source, candidates: [mutation]) { |_item, _occ| 1 }
    end
    assert_equal "a mutation is missing from its candidates", error.message
  end

  # One walk of every `.rb` file under `lib/` and `test/fixtures/`.
  #
  # @return [Hash] declined count, subjects whose live occurrence differs from
  #   the 1.x occurrence, and the two id sets.
  def self.corpus
    return @corpus if @corpus

    declined = 0
    shifted = 0
    checked = 0
    current = []
    legacy = []
    files.each do |file|
      subjects = Mutineer::Project.discover([file], macros: true)
      source = Mutineer::Parser.read(file)
      subjects.each do |subject|
        Mutineer::MutatorRegistry::ALL.each_value do |klass|
          next if Mutineer::MutatorRegistry.macro?(Mutineer::MutatorRegistry::ALL.key(klass)) != subject.macro?

          operator = klass.new
          live = operator.mutations_for(subject, source)
          all = operator.candidates
          declined += operator.declined
          next if live.empty? && all.empty?

          checked += 1
          by_object = {}.compare_by_identity
          ID.for_subject(subject, source, all, path: "x.rb").each_with_index { |id, i| by_object[all[i]] = id }
          numbered = ID.for_subject(subject, source, live, path: "x.rb", candidates: all)
          raise "a live id drifted from the candidate numbering" if live.map { |mutation| by_object[mutation] } != numbered

          over_live = ID.with_occurrences(live, source) { |_mutation, occ| occ }
          over_all = ID.with_occurrences(live, source, candidates: all) { |_mutation, occ| occ }
          shifted += 1 if over_live != over_all
          current.concat(numbered)
          legacy.concat(ID.legacy_for_subject(subject, source, live, path: "x.rb"))
        end
      end
    rescue Mutineer::ParseError
      next
    end
    @corpus = { declined: declined, shifted: shifted, checked: checked, current: current.to_set, legacy: legacy.to_set }
  end

  def self.files
    [File.join(ROOT, "lib"), File.join(ROOT, "test/fixtures")].flat_map do |dir|
      Dir.glob(File.join(dir, "**", "*.rb"))
    end
  end

  def ids_by_line(klass, source)
    Dir.mktmpdir do |root|
      File.write(File.join(root, "shop.rb"), source)
      subject = Mutineer::Project.discover([File.join(root, "shop.rb")]).first
      operator = klass.new
      live = operator.mutations_for(subject, source)
      ids = ID.for_subject(subject, source, live, path: "lib/shop.rb", candidates: operator.candidates)
      live.zip(ids).to_h do |mutation, id|
        [[Mutineer::Parser.line_at(source, mutation.start_offset),
          source.byteslice(mutation.start_offset...mutation.end_offset)], id]
      end
    end
  end

  def collect_extras(config)
    _jobs, _ignored, _source_map, extras = Mutineer::JobPlan.collect_jobs(config, [Mutineer::Mutators::CollectionMethod])
    extras
  end
end
