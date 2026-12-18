# frozen_string_literal: true

# #715: boot code (lambda_or_nested_caller.rb) calls the lambda with `early`
# set, so it sets `NestInner` and returns before it sets `NestOuter`. The
# inner `||=` would not build the mutated class, so the #655 guard must check
# the inner constant too, not only the outer one.
NEST_BUILD = ->(early) { NestOuter ||= (NestInner ||= Struct.new(:v) { def big? = v > 1 }; return NestInner if early; NestInner) }
require_relative "lambda_or_nested_caller"
