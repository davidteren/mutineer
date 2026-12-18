# frozen_string_literal: true

$LOAD_PATH.unshift(__dir__) unless $LOAD_PATH.include?(__dir__)

# Boot file of the #742 fixture. It loads none of the sources.
module BootRequire
  def self.label = "boot"
end
