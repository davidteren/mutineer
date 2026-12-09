# frozen_string_literal: true

# #575, probe e: a computed `const_set` elsewhere in the file does not stop
# reload from keeping a builder with literal arguments only.
module ENames
  %w[EOne].each { |n| const_set(n, 1) }
end

ERow = Struct.new(:v) do
  def big? = v > 10
end
