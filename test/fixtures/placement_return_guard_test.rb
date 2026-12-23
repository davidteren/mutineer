# frozen_string_literal: true

require "minitest/autorun"
require_relative "placement_return_guard"

class PlacementReturnGuardTest < Minitest::Test
  def test_over_ten
    assert PlacementReturnGuard.new.over_ten?(11)
    refute PlacementReturnGuard.new.over_ten?(10)
    refute PlacementReturnGuard.new.over_ten?(9)
  end
end
