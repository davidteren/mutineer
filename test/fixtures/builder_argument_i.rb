# frozen_string_literal: true

# PR #711, probe i: a computed `const_set` in a `def self.add` of a
# `Class.new` block writes into that new class, `IOuter`. So reload does not
# keep `IOuter::Inner`: a later `IOuter.add` replaces it.
IOuter = Class.new do
  def self.add(name) = const_set(name, Module.new { define_method(:big?) { |_v| false } })
end

IOuter::Inner = Module.new do
  def big?(v) = v > 10
end
