# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_d_holders"

class BuilderArgumentDTest < Minitest::Test
  def test_big
    assert DUser.new.big?(11)
    refute DUser.new.big?(10)
  end
end
