# frozen_string_literal: true

require "minitest/autorun"
require_relative "redo_scope_holders"

# Reaches `total` only through the subclass of another file.
class RedoScopeSubclassTest < Minitest::Test
  def test_total_through_the_subclass
    assert_equal 4, RedoScopeItem.new(3).total
  end
end
