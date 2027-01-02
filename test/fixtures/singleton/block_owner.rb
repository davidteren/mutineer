# frozen_string_literal: true

class BlockOwnerRow; end

BlockOwnerRow.class_eval do
  def big?(value) = value > 10
end
