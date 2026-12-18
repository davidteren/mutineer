# frozen_string_literal: true

# #712: the `return` sits in a `begin` group, which runs it in order.
if defined?(GuardEleven)
  begin
    return
  end
end

GuardEleven = true

class GuardTwelve
  def twelve?(v) = v > 1
end
