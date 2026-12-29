# frozen_string_literal: true

require "minitest/autorun"
require_relative "def_singleton_constant"

class DefSingletonConstantTest < Minitest::Test
  def test_each_call_builds_a_new_class
    refute_same DefSingletonFactory.build, DefSingletonFactory.build
  end

  def test_double
    assert DefSingletonFactory.double(2)
  end
end
