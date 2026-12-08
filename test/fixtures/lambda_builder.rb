# frozen_string_literal: true

# #614: the lambda builds a new class on each call. Reload must leave the
# write as written, so a second call still builds a second class.
LAMBDA_FACTORY = -> { LambdaPoint = Struct.new(:x) { def value = x + 1 } }
