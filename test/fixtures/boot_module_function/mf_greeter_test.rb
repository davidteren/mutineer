# frozen_string_literal: true

require "minitest/autorun"
require_relative "mf_greeter"

class MfGreeterTest < Minitest::Test
  def test_greeter_event
    assert_equal({ "type" => "started" }, MfGreeter.event)
  end

  def test_shouter_event
    assert_equal({ "type" => "started" }, MfShouter.event)
  end
end
