# frozen_string_literal: true

# Keeps a class with no name, built when the file loads (#668). A constant
# would give that class a name, so an array holds it.
class HeldShape
  @shapes = [Class.new { def loud?(level) = level > 2 }]

  def self.shapes = @shapes
end
