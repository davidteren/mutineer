# frozen_string_literal: true

# #533: the superclass call reads a constant that this file builds. Since #575,
# reload keeps that builder (its splat reads a constant), so it keeps the
# superclass too, and scores what a fresh process scores.
FIELD_NAMES = %i[v].freeze

Fields533 = Struct.new(*FIELD_NAMES) do
  def total = v + 1
end

class ConstDeep < Class.new(Fields533)
  def three? = v == 3
end
