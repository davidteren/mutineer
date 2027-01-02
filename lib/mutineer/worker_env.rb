# frozen_string_literal: true

module Mutineer
  # The environment variable that tells a test process which parallel worker it is (#616).
  module WorkerEnv
    # The variable's name.
    NAME = "MUTINEER_WORKER"

    # @param slot [Integer] the 0-based worker number.
    # @return [String] the value written.
    def self.set(slot)
      ENV[NAME] = slot.to_s
    end
  end
end
