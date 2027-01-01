# frozen_string_literal: true

require "minitest/autorun"
require "boot_require"
require "boot_require/calc"

class BootRequireCalcTest < Minitest::Test
  def test_price
    assert_equal 6, BootRequire::Calc.new.price(2)
    assert_equal 0, BootRequire::Calc.new.price(0)
    assert_equal 0, BootRequire::Calc.new.price(-1)
    assert_equal 3, BootRequire::Calc.new.price(1)
  end
end
