# frozen_string_literal: true

require "minitest/autorun"
require_relative "lambda_or_boot"

class LambdaOrBootTest < Minitest::Test
  def test_big
    assert G_BUILD.call.new(2).big?
    refute G_BUILD.call.new(1).big?
  end
end
