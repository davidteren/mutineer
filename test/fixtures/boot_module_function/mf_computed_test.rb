# frozen_string_literal: true

require "minitest/autorun"
require_relative "mf_computed"

# Reaches `rate` only through the private instance copy, the one redefine mutates.
class MfComputedTest < Minitest::Test
  def test_price_uses_the_instance_copy
    assert_equal 3, MfComputedUser.new.price
  end
end
