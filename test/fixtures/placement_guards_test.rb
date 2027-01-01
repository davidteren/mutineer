# frozen_string_literal: true

require "minitest/autorun"
require_relative "placement_guards"

class PlacementGuardsTest < Minitest::Test
  def assert_over_ten(object, name = :over_ten?)
    assert object.public_send(name, 11)
    refute object.public_send(name, 10)
    refute object.public_send(name, 9)
  end

  def test_each_guarded_method
    [PlacementMethodGuard, PlacementRequireGuard, PlacementComputedGuard, PlacementCompoundGuard,
     PlacementIvarGuard, PlacementLocalGuard].each { |klass| assert_over_ten(klass.new) }
    assert_over_ten(PLACEMENT_REGISTRY[:row].new, :hash_over_ten?)
    assert_over_ten(PlacementSlots.row.new, :slot_over_ten?)
    %i[command_over_ten? modifier_over_ten? and_over_ten?].each { |name| assert_over_ten(PlacementDefShapes.new, name) }
  end
end
