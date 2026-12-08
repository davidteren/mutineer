# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/load_conditional"

class LoadConditionalTest < Minitest::Test
  def test_all
    assert_equal [6], Cond::ALL
  end
end
