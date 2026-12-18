# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_return_own_else"

class GuardReturnOwnElseTest < Minitest::Test
  def test_ten
    assert GuardTen.new.ten?(2)
    refute GuardTen.new.ten?(1)
  end
end
