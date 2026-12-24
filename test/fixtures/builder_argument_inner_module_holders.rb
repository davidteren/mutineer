# frozen_string_literal: true

require_relative "builder_argument_inner_module"

# Another file keeps an object that holds the module the builder block built.
ARG_INNER_MOD_HELD = Object.new.extend(ArgInnerHelpers)
