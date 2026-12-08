# frozen_string_literal: true

require_relative "redo_scope_builder"

# Another file keeps a subclass of the class the mutant reloads.
class RedoScopeItem < RedoScopePoint
end
