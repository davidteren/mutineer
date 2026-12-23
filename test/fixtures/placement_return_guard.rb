# frozen_string_literal: true

# #712: a top-level `return` behind a method guard. A second load stops at
# the `return`, so it never defines the mutant.
class PlacementReturnGuard; end
return if PlacementReturnGuard.method_defined?(:over_ten?)

class PlacementReturnGuard
  def over_ten?(value) = value > 10
end
