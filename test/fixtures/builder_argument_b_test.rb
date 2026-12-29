# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_b_holders"

class BuilderArgumentBTest < Minitest::Test
  def test_big
    assert BSub.new.big?(11)
    refute BSub.new.big?(10)
  end
end
