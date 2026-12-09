# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_h_holders"

class BuilderArgumentHTest < Minitest::Test
  def test_big
    assert HSub.new(11).big?
    refute HSub.new(10).big?
  end
end
