# frozen_string_literal: true

# #712: guards that reload cannot read from the text. Each guard skips its
# method on a second load, so the mutant load never defines the mutant.

require_relative "placement_guards_registry"

# A method guard.
class PlacementMethodGuard
  unless method_defined?(:over_ten?)
    def over_ten?(value) = value > 10
  end
end

# `defined?(X)` when only a required file defines `X`.
unless defined?(PLACEMENT_DEP_LOADED)
  require_relative "placement_guards_dep"
  class PlacementRequireGuard
    def over_ten?(value) = value > 10
  end
end

# `H[:k] ||=`.
PLACEMENT_REGISTRY[:row] ||= Class.new do
  def hash_over_ten?(value) = value > 10
end

# `x.y ||=`.
PlacementSlots.row ||= Class.new do
  def slot_over_ten?(value) = value > 10
end

# `const_defined?` with a computed name.
placement_name = :PlacementComputedGuard
unless Object.const_defined?(placement_name)
  class PlacementComputedGuard
    def over_ten?(value) = value > 10
  end
end

# A compound predicate.
unless defined?(PlacementCompoundGuard) && true
  class PlacementCompoundGuard
    def over_ten?(value) = value > 10
  end
end

# `defined?(@x)`.
class PlacementIvarGuard
  unless defined?(@built)
    @built = true
    def over_ten?(value) = value > 10
  end
end

# An endless def whose body is a call with no parentheses, and a `def` as the
# right side of `&&`.
class PlacementDefShapes
  def ok(value) = value
  unless method_defined?(:command_over_ten?)
    def command_over_ten?(value) = ok value > 10
  end
  def modifier_over_ten?(value) = ok value > 10 unless method_defined?(:modifier_over_ten?)
  !method_defined?(:and_over_ten?) && def and_over_ten?(value) = value > 10
end

# A local variable `||=` runs again on each load, so reload places this one.
placement_local = nil
placement_local ||= begin
  class PlacementLocalGuard
    def over_ten?(value) = value > 10
  end
end
