# frozen_string_literal: true

module BootRequire
  class Loaded
    def price(quantity)
      return 0 if quantity <= 0

      quantity * 3
    end
  end
end
