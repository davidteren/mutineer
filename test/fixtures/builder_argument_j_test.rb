# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_j_holders"

class BuilderArgumentJTest < Minitest::Test
  def test_big
    assert JSub.new(11).big?
    refute JSub.new(10).big?
  end
end
