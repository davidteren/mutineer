# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_reach"

# Runs the body of the one-line clause, far from the guard's boundary.
class GuardReachMatchTest < Minitest::Test
  def test_sign_match
    assert_equal :positive, GuardReach.sign([1])
  end
end
