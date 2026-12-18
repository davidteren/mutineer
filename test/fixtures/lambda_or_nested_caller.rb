# frozen_string_literal: true

# #715: boot code in another file that calls the stored lambda before any
# mutant loads, and returns before the outer `||=` sets its constant.
NEST_BUILD.call(true)
