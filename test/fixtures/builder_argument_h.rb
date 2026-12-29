# frozen_string_literal: true

# PR #711, probe h: a `klass.const_set` helper may write any constant, but
# reload still keeps a builder with literal arguments only, as before #575.
module HEnum
  def self.define(klass, names) = names.each { |n| klass.const_set(n, n.size) }
end

HRow = Struct.new(:v) do
  def big? = v > 10
end
