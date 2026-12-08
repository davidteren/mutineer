# frozen_string_literal: true

require "minitest/autorun"
require_relative "lambda_or_builder"

class LambdaOrBuilderTest < Minitest::Test
  def test_value
    assert_equal 2, LAMBDA_OR_FACTORY.call.new(1).value
  end
end
