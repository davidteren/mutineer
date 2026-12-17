# frozen_string_literal: true

require_relative "builder_argument_i"

# Another file replaces `IOuter::Inner` and includes the new module.
IOuter.add(%w[Inner].first)

class IHolder
  include IOuter::Inner
end
