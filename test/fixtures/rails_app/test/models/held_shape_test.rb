# frozen_string_literal: true

require "test_helper"

class HeldShapeTest < ActiveSupport::TestCase
  def test_both_answers
    shape = (defined?(HELD_SHAPES) ? HELD_SHAPES : HeldShape.shapes).first.new

    assert shape.loud?(3)
    refute shape.loud?(2)
  end
end
