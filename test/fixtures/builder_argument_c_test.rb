# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_c_holders"

class BuilderArgumentCTest < Minitest::Test
  def test_big
    assert CSub.new(11, 0).big?
    refute CSub.new(10, 0).big?
  end
end
