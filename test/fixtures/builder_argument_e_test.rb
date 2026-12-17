# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_e_holders"

class BuilderArgumentETest < Minitest::Test
  def test_big
    assert ESub.new(11).big?
    refute ESub.new(10).big?
  end
end
