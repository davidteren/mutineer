# frozen_string_literal: true

require "minitest/autorun"
require_relative "mf_mixed"

# Reaches `rate` only through the private instance copy that `include` adds.
class MfMixedTest < Minitest::Test
  def test_price_uses_the_mixed_in_copy
    assert_equal 3, MfMixedUser.new.price
  end
end
