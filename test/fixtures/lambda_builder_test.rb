# frozen_string_literal: true

require "minitest/autorun"
require_relative "lambda_builder"

class LambdaBuilderTest < Minitest::Test
  def test_two_calls_build_two_classes
    verbose, $VERBOSE = $VERBOSE, nil
    first = LAMBDA_FACTORY.call
    second = LAMBDA_FACTORY.call
    first.new(1).value
    refute_same first, second
  ensure
    $VERBOSE = verbose
  end
end
