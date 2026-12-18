# frozen_string_literal: true

require "minitest/autorun"
require "boot_require"
require "boot_require/loaded"

class BootRequireLoadedTest < Minitest::Test
  def test_price
    assert_equal 6, BootRequire::Loaded.new.price(2)
    assert_equal 0, BootRequire::Loaded.new.price(0)
    assert_equal 0, BootRequire::Loaded.new.price(-1)
    assert_equal 3, BootRequire::Loaded.new.price(1)
  end
end
