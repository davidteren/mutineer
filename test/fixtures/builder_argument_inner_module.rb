# frozen_string_literal: true

# #575, change 1b: a `Module.new` constant in a builder block has no
# argument, so the block runs again on the live class, and the module
# constant keeps its live module.
ArgInnerModRow = Struct.new(:v) do
  ArgInnerHelpers = Module.new

  def big?
    v > 10
  end
end
