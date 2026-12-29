# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_return_else"

class GuardReturnElseTest < Minitest::Test
  def test_eight
    assert GuardEight.new.eight?(2)
    refute GuardEight.new.eight?(1)
  end
end
