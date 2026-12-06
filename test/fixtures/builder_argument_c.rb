# frozen_string_literal: true

# #575, probe c: a Struct built from a splat of a frozen constant.
C_FIELDS = %i[a b].freeze

CRow = Struct.new(*C_FIELDS) do
  def big? = a > 10
end
