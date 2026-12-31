# frozen_string_literal: true

# #712: the state that the `||=` guards of placement_guards.rb fill. It
# loads once, so a second load of placement_guards.rb finds it set.
PLACEMENT_REGISTRY = {} # rubocop:disable Style/MutableConstant

# Holds one class in an attribute.
class PlacementSlots
  class << self
    attr_accessor :row
  end
end
