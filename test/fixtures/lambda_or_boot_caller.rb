# frozen_string_literal: true

# #655: boot code in another file that calls the stored lambda before any
# mutant loads. A call at the top of the test file does not do this: the test
# file loads after the mutant.
G_BUILD.call
