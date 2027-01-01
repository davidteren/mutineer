# frozen_string_literal: true

module BootRequire
  def self.fee(quantity)
    return 0 if quantity <= 0

    quantity * 3
  end
end
