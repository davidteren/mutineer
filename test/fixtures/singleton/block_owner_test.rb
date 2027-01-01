# frozen_string_literal: true

require "minitest/autorun"
require_relative "block_owner"

class BlockOwnerRowTest < Minitest::Test
  def test_boundary
    row = BlockOwnerRow.new
    assert row.big?(11)
    refute row.big?(10)
    refute row.big?(9)
  end
end
