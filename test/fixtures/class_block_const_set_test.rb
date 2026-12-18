# frozen_string_literal: true

require "minitest/autorun"
require_relative "class_block_const_set_holders"

# Reaches `Rows::Row#big?` only through a subclass that another file defines.
class ClassBlockConstSetTest < Minitest::Test
  def test_big_through_the_subclass
    assert BigRow.new(2).big?
    refute BigRow.new(1).big?
  end
end
