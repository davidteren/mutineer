# frozen_string_literal: true

# A stored lambda that builds a top-level constant once. Rails does not remove
# that constant on a reload, because no file is named after it (#655).
class LazyLevel
  BUILD = -> do
    ::LazyLevelValue ||= Struct.new(:level) do
      def loud? = level > 2
    end
  end
  # Keeps the lambda from being the last statement: its value would then be readable and the mutant unplaceable.
  UNIT = :db
end
