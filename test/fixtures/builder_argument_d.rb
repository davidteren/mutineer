# frozen_string_literal: true

# #575, probe d: a module built with Module.new and a block.
DHelpers = Module.new do
  def big?(x) = x > 10
end
