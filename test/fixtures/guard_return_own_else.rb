# frozen_string_literal: true

# #712: the guard's own `else` branch defines the constant. A second load
# returns at the guard, so it never defines the mutated methods after it.
if defined?(GuardNine)
  return
else
  GuardNine = true
end

class GuardTen
  def ten?(v) = v > 1
end
