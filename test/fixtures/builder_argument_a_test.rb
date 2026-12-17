# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_a_holders"

class BuilderArgumentATest < Minitest::Test
  def test_big
    assert ArgA.big?(11)
    assert_kind_of AError, A_HELD
  end
end
