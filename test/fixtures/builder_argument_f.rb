# frozen_string_literal: true

# #575, probe f: a computed `const_set` inside a module does not stop reload
# from keeping a builder whose argument is a core constant.
module FNames
  %w[FOne].each { |n| const_set(n, 1) }
end

FRow = Class.new(StandardError) do
  def big?(v) = v > 10
end
