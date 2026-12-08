# frozen_string_literal: true

# #615: the load stores the lambda and does not call it, so the `||=` runs
# only when a test calls it. A second load runs it again on its first call.
LAMBDA_OR_FACTORY = -> { LambdaOrPoint ||= Struct.new(:x) { def value = x + 1 } }
