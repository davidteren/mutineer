# frozen_string_literal: true

# #575, probe b: a class builder with a constant superclass and a block.
class BBase; end

BConfig = Class.new(BBase) do
  def big?(x) = x > 10
end
