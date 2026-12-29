# frozen_string_literal: true

# #573: a second load takes the `return` branch, so it never defines the
# mutated method in the `else` branch of the same statement.
if defined?(GuardSeven)
  return
else
  class GuardEight
    def eight?(v) = v > 1
  end
end

GuardSeven = 1
