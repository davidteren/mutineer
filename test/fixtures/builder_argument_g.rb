# frozen_string_literal: true

# PR #711, probe g: a computed `const_set` in a `Class.new` block writes into
# the new class, so reload still keeps a builder with literal arguments only.
GTags = Class.new do
  %w[GOne].each { |n| const_set(n, 1) }
end

GRow = Struct.new(:v) do
  def big? = v > 10
end
