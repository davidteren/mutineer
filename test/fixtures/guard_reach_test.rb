# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_reach"

# Runs each guard with values that `>` to `>=`, `<` to `<=` and `&&` to `||`
# still satisfy. `sign` runs only a false guard, so its line has no count.
class GuardReachTest < Minitest::Test
  def test_pair
    assert_equal :page, GuardReach.pair([1, 1])
    assert_equal :bad, GuardReach.pair([-1, -1])
  end

  def test_sign
    assert_equal :other, GuardReach.sign([-1])
  end

  def test_low
    assert_equal :low, GuardReach.low([-5])
    assert_equal :high, GuardReach.low([5])
  end

  def test_middle
    assert_equal :mid, GuardReach.middle(5)
  end
end
