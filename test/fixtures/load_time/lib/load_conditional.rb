# frozen_string_literal: true

# #589: `ALL` runs `price` while the class loads, so the whole `if` statement
# ran at load. A mutant that removes it is ran_at_load, not a survivor.
class Cond
  def self.price(base, double = true)
    base *= 2 if double
    base + 0
  end

  ALL = [price(3)].freeze
end
