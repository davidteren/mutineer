# frozen_string_literal: true

# #573: a second load stops at the `return`, so it never defines the mutated
# method of `GuardFour`.
return if defined?(GuardFour)

class GuardFour
  def four?(v) = v > 1
end
