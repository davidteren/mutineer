# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_i_holders"

class BuilderArgumentITest < Minitest::Test
  def test_big
    refute IHolder.new.big?(11)
  end
end
