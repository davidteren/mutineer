# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_f_holders"

class BuilderArgumentFTest < Minitest::Test
  def test_big
    assert FSub.new.big?(11)
    refute FSub.new.big?(10)
  end
end
