# frozen_string_literal: true

module MfMixed
  module_function

  def rate = 3
end

class MfMixedUser
  include MfMixed

  def price = rate
end
