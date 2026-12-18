# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_return_begin"

class GuardReturnBeginTest < Minitest::Test
  def test_twelve
    assert GuardTwelve.new.twelve?(2)
    refute GuardTwelve.new.twelve?(1)
  end
end
