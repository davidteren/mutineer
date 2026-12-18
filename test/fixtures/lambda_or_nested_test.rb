# frozen_string_literal: true

require "minitest/autorun"
require_relative "lambda_or_nested"

class LambdaOrNestedTest < Minitest::Test
  def test_big
    assert NEST_BUILD.call(false).new(2).big?
    refute NEST_BUILD.call(false).new(1).big?
  end
end
