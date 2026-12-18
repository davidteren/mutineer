# frozen_string_literal: true

# #734: a `const_set` with a computed name in the block of `Tags = Class.new`
# writes only into `Tags`, so the unrelated builder `Rows::Row` stays kept.
class RowBase
  def initialize(value) = @value = value
  def value = @value
end

Tags = Class.new do
  %w[ONE].each { |name| const_set(name, 1) }
end

module Rows
  Row = Class.new(RowBase) do
    def big? = value > 1
  end
end
