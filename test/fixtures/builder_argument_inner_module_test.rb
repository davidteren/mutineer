# frozen_string_literal: true

require "minitest/autorun"
require_relative "builder_argument_inner_module_holders"

class BuilderArgumentInnerModuleTest < Minitest::Test
  def test_big
    assert ArgInnerModRow.new(11).big?
    assert_kind_of ArgInnerHelpers, ARG_INNER_MOD_HELD
  end
end
