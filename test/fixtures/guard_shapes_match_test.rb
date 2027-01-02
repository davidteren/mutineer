# frozen_string_literal: true

require "minitest/autorun"
require_relative "guard_shapes"

# A true guard, far from the boundary.
class GuardShapesMatchTest < Minitest::Test
  GuardShapes.singleton_methods(false).each do |name|
    define_method("test_#{name}") { assert_equal :yes, GuardShapes.public_send(name, 5) }
  end
end
