# frozen_string_literal: true

# No autoloader manages this file. An initializer requires it (#389).
module FixtureRounding
  def self.cents(value)
    value.round + 0
  end
end

# The parent has no name, and no reload builds it again (#668).
class FixtureStep < Struct.new(:level) { def steep? = level > 2 }
end
