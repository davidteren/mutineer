# frozen_string_literal: true

module MfGreeter
  module_function

  def event = { "type" => "started" }
end

module MfShouter
  def self.event = { "type" => "started" }
end
