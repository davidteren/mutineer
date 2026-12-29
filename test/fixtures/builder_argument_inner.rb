# frozen_string_literal: true

# #575, change 1b: a builder block that holds a builder constant with a
# constant argument does not run again, because that argument may name a
# class the file builds again (here `ArgInnerBase`). So `big?` is
# `unplaceable` under reload, not a false verdict.
def make_arg_inner_base = Class.new

ArgInnerBase = make_arg_inner_base

ArgInnerRow = Struct.new(:v) do
  ArgInner = Class.new(ArgInnerBase)

  def big?
    v > 10
  end
end
