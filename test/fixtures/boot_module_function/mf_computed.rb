# frozen_string_literal: true

module MfComputed
  def rate = 3

  name = :rate
  module_function(name)
end

class MfComputedUser
  include MfComputed

  def price = rate
end
