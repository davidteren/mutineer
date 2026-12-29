# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_forms"

class GuardFormsTest < Minitest::Test
  def test_each_form
    assert GuardOne.new(2).one?
    refute GuardOne.new(1).one?
    assert GuardTwo.new(2).two?
    refute GuardTwo.new(1).two?
    assert GuardThree.new.three?(2)
    refute GuardThree.new.three?(1)
    assert GuardFive.new.five?(2)
    refute GuardFive.new.five?(1)
    assert GuardSix.new.six?(2)
    refute GuardSix.new.six?(1)
  end
end
