# frozen_string_literal: true

# #664: the `class << self` inside the def runs on each call, so each call
# builds a new `Cell`. Reload must not keep the first one.
class DefSingletonFactory
  def self.build
    class << self
      Cell = Struct.new(:a)
    end
  end

  def self.double(value)
    value * 2
  end
end
