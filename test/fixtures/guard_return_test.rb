# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_return"

class GuardReturnTest < Minitest::Test
  def test_four
    assert GuardFour.new.four?(2)
    refute GuardFour.new.four?(1)
  end
end
