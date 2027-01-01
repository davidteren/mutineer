# frozen_string_literal: true

require "minitest/autorun"
require "boot_require"
require "boot_require/extra"

class BootRequireExtraTest < Minitest::Test
  def test_price
    assert_equal 6, BootRequire.fee(2)
    assert_equal 0, BootRequire.fee(0)
    assert_equal 0, BootRequire.fee(-1)
    assert_equal 3, BootRequire.fee(1)
  end
end
