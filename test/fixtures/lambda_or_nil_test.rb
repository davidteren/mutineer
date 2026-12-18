# frozen_string_literal: true

require "minitest/autorun"
require_relative "lambda_or_nil"

class LambdaOrNilTest < Minitest::Test
  def test_big
    assert NIL_BUILD.call.new(2).big?
    refute NIL_BUILD.call.new(1).big?
  end

  def test_small
    assert FALSE_BUILD.call.new(0).small?
    refute FALSE_BUILD.call.new(1).small?
  end
end
