# frozen_string_literal: true

# Holds a builder class whose block has an `alias_method`. An ordinary reload
# keeps the live class and does not run the block again (#528, #575). Full
# reload builds the class again, so the def runs with the mutant.
class BuilderNote
  TooLoud = Class.new(StandardError) do
    def loud?(level)
      level > 2
    end
    alias_method :noisy?, :loud?
  end
end
