# frozen_string_literal: true

# `case`/`in` guards. Ruby counts no line for a guard whose body is on the next
# line, and counts a one-line clause only when its body runs.
class GuardReach
  def self.pair(cursor)
    case cursor
    in [ a, b ] if a > 0 && b > 0
      :page
    else
      :bad
    end
  end

  def self.sign(cursor)
    case cursor
    in [ n ] if n > 0 then :positive
    else :other
    end
  end

  def self.low(value)
    case value
    in [ n ] unless n > 0
      :low
    else
      :high
    end
  end

  def self.middle(value)
    case value
    in Integer => n if n > 1 &&
                       n < 9
      :mid
    else
      :out
    end
  end
end
