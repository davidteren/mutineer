# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_shapes"

# A false guard, at the boundary.
class GuardShapesBoundaryTest < Minitest::Test
  GuardShapes.singleton_methods(false).each do |name|
    define_method("test_#{name}") { assert_equal :no, GuardShapes.public_send(name, 0) }
  end
end
