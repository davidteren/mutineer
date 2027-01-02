# frozen_string_literal: true

# `case`/`in` guards whose lines Prism and Ruby mark in other ways than
# GuardReach. Each guard has one comparison mutant that only the boundary kills.
class GuardShapes
  # No guard: the reach probe cannot go around a pattern.
  def self.pattern(value)
    case value
    in 1..9 then :yes
    else :no
    end
  end

  def self.parenthesised(value)
    case value
    in Integer => n if (n > 0) then :yes
    else :no
    end
  end

  def self.parenthesised_above_its_body(value)
    case value
    in Integer => n if (n > 0)
      :yes
    else
      :no
    end
  end

  def self.block_on_the_next_line(value)
    case value
    in Integer => n if n > 0 && [n].any? { |m|
      m.positive? || m.zero? }
      :yes
    else
      :no
    end
  end

  def self.endless(value) =
    case value
    in Integer => n if n > 0
      :yes
    else
      :no
    end
end
