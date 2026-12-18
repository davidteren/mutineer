# frozen_string_literal: true

require "minitest/autorun"
require "boot_require"
require "boot_require/rated"

class BootRequireRatedTest < Minitest::Test
  def test_rate
    assert_equal 3, BootRequire::Rated::RATE
  end
end
