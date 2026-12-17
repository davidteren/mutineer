# frozen_string_literal: true

# #573: each guard skips its definition once the guarded name is defined, so a
# second load (reload) never defines the mutated method.
GuardOne = Struct.new(:v) { def one? = v > 1 } if !Object.const_defined?(:GuardOne)
defined?(GuardTwo) || (GuardTwo = Struct.new(:v) { def two? = v > 1 })

if defined?(GuardThree)
  nil
else
  class GuardThree
    def three?(v) = v > 1
  end
end

class GuardFive
  @row ||= begin
    def five?(v) = v > 1
  end
end

# A guard that gives the same answer on each load: its method reloads.
if defined?(JRUBY_VERSION)
  nil
else
  class GuardSix
    def six?(v) = v > 1
  end
end
