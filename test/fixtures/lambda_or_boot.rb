# frozen_string_literal: true

# #655: the load stores the lambda and does not call it (#615). Here another
# file (lambda_or_boot_caller.rb) calls it at boot, so `GRow` is already set
# when a mutant loads, and the `||=` never builds the mutated class.
GKept = Struct.new(:a)
G_BUILD = -> { GRow ||= Struct.new(:v) { def big? = v > 1 } }
require_relative "lambda_or_boot_caller"
