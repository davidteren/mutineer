# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/load_conditional"

# #589: a weak test, so the reload mutant of the whole `if` is not killed.
class LoadConditionalWeakTest < Minitest::Test
  def test_all
    assert Cond::ALL
  end
end
