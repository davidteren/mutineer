# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_g_holders"

class BuilderArgumentGTest < Minitest::Test
  def test_big
    assert GSub.new(11).big?
    refute GSub.new(10).big?
  end
end
