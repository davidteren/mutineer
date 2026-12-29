# frozen_string_literal: true

require_relative "test_helper"

class SubjectTest < Minitest::Test
  def def_node(source)
    Mutineer::Parser.parse_string(source).value.statements.body.first
  end

  def test_qualified_name_instance_method
    s = Mutineer::Subject.new(file: "f.rb", namespace: %w[Billing Invoice],
                            name: :total, singleton: false, def_node: def_node("def total; end"))
    assert_equal "Billing::Invoice#total", s.qualified_name
  end

  def test_qualified_name_singleton_method
    s = Mutineer::Subject.new(file: "f.rb", namespace: %w[Billing Invoice],
                            name: :build, singleton: true, def_node: def_node("def self.build; end"))
    assert_equal "Billing::Invoice.build", s.qualified_name
  end

  def test_qualified_name_top_level
    s = Mutineer::Subject.new(file: "f.rb", namespace: [],
                            name: :helper, singleton: false, def_node: def_node("def helper; end"))
    assert_equal "#helper", s.qualified_name
  end

  # #256: redefine needs a named owner; reload reaches everything but a
  # concern's `included` or `prepended` block.
  def test_unplaceable_depends_on_the_strategy
    build = lambda do |**flags|
      Mutineer::Subject.new(file: "f.rb", namespace: ["Billing"], name: :tag, singleton: false,
                            def_node: def_node("def tag; end"), **flags)
    end
    hook = build.call(owner_unknown: true, hook_block: true)
    assert hook.unplaceable?("redefine")
    assert hook.unplaceable?("reload")

    named_in_hook = build.call(owner_unknown: false, hook_block: true)
    refute named_in_hook.unplaceable?("redefine")
    assert named_in_hook.unplaceable?("reload")

    anonymous = build.call(owner_unknown: true, hook_block: false)
    assert anonymous.unplaceable?("redefine")
    refute anonymous.unplaceable?("reload")

    plain = build.call
    refute plain.unplaceable?("redefine")
    refute plain.unplaceable?("reload")

    # #297: reload places a hook-block def that discovery found a hook call for.
    placed = build.call(owner_unknown: true, hook_block: true, reload_hook_call: Object.new)
    assert placed.unplaceable?("redefine")
    refute placed.unplaceable?("reload")
  end

  def test_body_loc_nil_for_empty_method
    s = Mutineer::Subject.new(file: "f.rb", namespace: [],
                            name: :empty, singleton: false, def_node: def_node("def empty; end"))
    assert_nil s.body_loc
  end

  def test_macro_subject_is_unplaceable_under_reload_and_redefine
    call = Mutineer::Parser.parse_string("has_many :entropies, dependent: :destroy\n").value.statements.body.first
    subject = Mutineer::Subject.new(file: "f.rb", namespace: ["Card"], name: "has_many(:entropies)",
                                   singleton: true, def_node: nil, macro_node: call)
    assert_predicate subject, :macro?
    assert_same call, subject.node
    assert_equal "Card.has_many(:entropies)", subject.qualified_name
    assert subject.unplaceable?("reload")
    assert subject.unplaceable?("redefine")
    refute subject.unplaceable?("full_reload")
  end

  def test_a_macro_subject_is_placeable_under_full_reload_unless_not_reloaded
    call = Mutineer::Parser.parse_string("validates :name, presence: true\n").value.statements.body.first
    build = lambda do |**flags|
      Mutineer::Subject.new(file: "f.rb", namespace: ["Card"], name: "validates(:name)",
                            singleton: true, def_node: nil, macro_node: call, **flags)
    end
    assert build.call.unplaceable?("reload")
    refute build.call.unplaceable?("full_reload")
    assert build.call(not_reloaded: true).unplaceable?("full_reload")
  end

  # `reload` keeps the class of the builder and does not run its block again.
  # Full reload runs the builder as written.
  def test_full_reload_places_a_def_in_a_kept_builder_block
    subject = Mutineer::Subject.new(file: "f.rb", namespace: ["TooLoud"], name: :loud?, singleton: false,
                                    def_node: def_node("def loud?; end"), not_reloaded: :kept_builder)
    assert_equal true, subject.unplaceable?("reload")
    refute subject.unplaceable?("full_reload")
    refute subject.unplaceable?("redefine")
  end

  def test_full_reload_places_each_reload_cause_but_not_reloaded
    build = lambda do |**flags|
      Mutineer::Subject.new(file: "f.rb", namespace: ["Billing"], name: :tag, singleton: false,
                            def_node: def_node("def tag; end"), **flags)
    end
    rows = {
      hook_block: true,
      in_superclass_block: true,
      calls_define_callbacks: true,
      makes_load_time_skip: true,
      not_reloaded: true
    }
    rows.each do |cause, flag|
      subject = build.call(cause => flag)
      if cause == :not_reloaded
        assert subject.unplaceable?("full_reload"), cause
      else
        refute subject.unplaceable?("full_reload"), cause
      end
      assert subject.unplaceable?("reload"), cause
    end
  end
end
