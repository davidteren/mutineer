# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_reach"

# The boundary of each guard.
class GuardReachStrongTest < Minitest::Test
  def test_pair
    assert_equal :bad, GuardReach.pair([0, 1])
    assert_equal :bad, GuardReach.pair([1, 0])
    assert_equal :bad, GuardReach.pair([1, -1])
  end

  def test_sign
    assert_equal :other, GuardReach.sign([0])
  end

  def test_low
    assert_equal :low, GuardReach.low([0])
  end

  def test_middle
    assert_equal :out, GuardReach.middle(1)
    assert_equal :out, GuardReach.middle(9)
    assert_equal :out, GuardReach.middle(0)
  end
end
