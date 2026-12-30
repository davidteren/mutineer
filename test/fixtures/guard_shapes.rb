# frozen_string_literal: true

# `case`/`in` guards whose lines Prism and Ruby mark in other ways than
# GuardReach. Each has one comparison mutant that only the boundary kills.
class GuardShapes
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
