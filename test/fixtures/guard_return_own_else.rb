# frozen_string_literal: true

# #712: the guard's own `else` branch defines the constant, and the
# `return` of the other guard sits in a `begin` group. A second load returns
# at each guard, so it never defines the mutated methods after them.
if defined?(GuardNine)
  return
else
  GuardNine = true
end

class GuardTen
  def ten?(v) = v > 1
end
