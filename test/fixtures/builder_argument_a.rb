# frozen_string_literal: true

# #575, probe a: an error class built from a constant superclass.
AError = Class.new(StandardError)

module ArgA
  def self.big?(x) = x > 10
end
