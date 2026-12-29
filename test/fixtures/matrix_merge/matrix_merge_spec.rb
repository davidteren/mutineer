# frozen_string_literal: true

require_relative "adder"
require_relative "multiplier"
require_relative "subtracter"

# Every example runs against every mutant, since this file covers all three
# sources. Run over one source at a time, the reports disagree:
#
# - "adds zero and multiplies" kills only the multiplier's mutant, so it is
#   blind in the adder's report.
# - "adds and subtracts" shares the adder's mutant with two other examples, so
#   it is redundant there, and it is the only killer of the subtracter's.
# - The example with no description is named from its matcher, which reads the
#   sum: the adder's mutant renames it.
# - "multiplies by one" kills nothing anywhere.
RSpec.describe "matrix merge" do
  it "adds zero and multiplies" do
    expect(MergeAdder.new.add(0, 0)).to eq(0)
    expect(MergeMultiplier.new.mul(6, 3)).to eq(18)
  end

  it "adds and subtracts" do
    expect(MergeAdder.new.add(2, 3)).to eq(5)
    expect(MergeSubtracter.new.sub(5, 3)).to eq(2)
  end

  it "adds one and one" do
    expect(MergeAdder.new.add(1, 1)).to eq(2)
  end

  it { expect(5).to eq(MergeAdder.new.add(2, 3)) }

  it "multiplies by one" do
    expect(MergeMultiplier.new.mul(1, 1)).to eq(1)
  end
end
