# frozen_string_literal: true

# PR #711, probe j: a top-level `class Struct` reopens the core class and
# shadows nothing, so reload still keeps a builder with literal arguments
# only, as before #575.
class Struct
  def pairs = to_h.to_a
end

JRow = Struct.new(:v) do
  def big? = v > 10
end
