# frozen_string_literal: true

# #714: the file sets the constants to `nil` and `false` before it stores the
# lambdas. A `||=` builds the class for both values, so the #655 guard must
# not raise, and each mutant gets a real verdict under reload.
NilRow = nil
FalseRow = false
NIL_BUILD = -> { NilRow ||= Struct.new(:v) { def big? = v > 1 } }
FALSE_BUILD = -> { FalseRow ||= Struct.new(:v) { def small? = v < 1 } }
