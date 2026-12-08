# frozen_string_literal: true

# #643: the `redo` in `retry_nils` restarts its `each` block, not the builder
# block, so reload keeps RedoScopePoint. Another file holds a subclass of it.
RedoScopeOuter = Class.new do
  RedoScopePoint = Struct.new(:x) do
    def total = x + 1
  end

  def retry_nils(items)
    items.each { |item| redo if item.nil? }
  end
end
