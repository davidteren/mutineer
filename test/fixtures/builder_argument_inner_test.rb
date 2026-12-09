# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_inner_holders"

class BuilderArgumentInnerTest < Minitest::Test
  def test_big
    assert ArgInnerRow.new(11).big?
    assert_kind_of ArgInner, ARG_INNER_HELD
  end
end
