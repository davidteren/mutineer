# frozen_string_literal: true

require "test_helper"

class BuilderNoteTest < ActiveSupport::TestCase
  test "is loud above two" do
    error = BuilderNote::TooLoud.new
    assert error.loud?(3)
    refute error.loud?(2)
    refute error.loud?(1)
    assert error.noisy?(3)
  end
end
