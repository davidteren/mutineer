# frozen_string_literal: true

require "test_helper"

class LazyLevelTest < ActiveSupport::TestCase
  test "is loud above two" do
    value = LazyLevel::BUILD.call
    assert value.new(3).loud?
    refute value.new(2).loud?
    refute value.new(1).loud?
  end
end
