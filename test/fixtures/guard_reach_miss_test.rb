# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_reach"

# Runs each `case` with a value that no pattern matches, so no guard runs.
class GuardReachMissTest < Minitest::Test
  def test_no_pattern_matches
    assert_equal :bad, GuardReach.pair(5)
    assert_equal :other, GuardReach.sign(5)
    assert_equal :high, GuardReach.low(5)
    assert_equal :out, GuardReach.middle("5")
  end
end
