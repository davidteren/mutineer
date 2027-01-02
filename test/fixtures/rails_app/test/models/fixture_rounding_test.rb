# frozen_string_literal: true

require "test_helper"

class FixtureRoundingTest < ActiveSupport::TestCase
  def test_cents = assert_equal(3, FixtureRounding.cents(2.6))

  def test_steep = assert_predicate(FixtureStep.new(3), :steep?)
end
