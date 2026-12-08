# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "json"
require "open3"
require "fileutils"

# #597 rule test (rule "Test the rule, not the example"): after a random
# method-body edit, a partial recapture saves the same map as a capture of the
# same tree into an empty cache. It runs in standalone mode and in boot mode.
class PartialRecaptureRuleTest < Minitest::Test
  LIB = File.expand_path("../lib", __dir__)

  # Each editable body starts with the line `_pad = 0`, so an edit can add,
  # remove or replace a line and keep the result. `inner` is a def inside a
  # def, `boot` runs while the file loads, LIMIT is a class-body line after a
  # method, and `one` is a one-line def.
  RULE_SOURCE = <<~RUBY
    class RuleA
      def self.one(n) = n + 1

      def self.two(n)
        _pad = 0
        x = n * 2
        x + 1
      end

      LIMIT = 3

      def self.safe(n)
        _pad = 0
        Integer(n)
      rescue ArgumentError
        0
      end

      def self.outer(n)
        _pad = 0
        def self.inner(m)
          _pad = 0
          m - 1
        end
        inner(n) + 1
      end

      def self.boot
        _pad = 0
        7
      end

      LOADED = boot
    end
  RUBY

  # A source that no test covers.
  LONELY_SOURCE = <<~RUBY
    class RuleLonely
      def self.work(n)
        _pad = 0
        n - 4
      end
    end
  RUBY

  # A source and test that never load rule.rb, so a partial recapture keeps
  # side_test.rb.
  SIDE_SOURCE = <<~RUBY
    class RuleSide
      def self.go = 1
    end
  RUBY

  # Each test file appends its name here while Coverage runs (a capture).
  SENTINEL = 'File.write(ENV["RULE_SENTINEL"], "#{File.basename(__FILE__)}\n", mode: "a") ' \
             'if ENV["RULE_SENTINEL"] && defined?(Coverage) && Coverage.running?'

  TESTS = {
    "rule_test.rb" => <<~RUBY,
      require "minitest/autorun"
      require_relative "../lib/rule"
      #{SENTINEL}
      class RuleATest < Minitest::Test
        def test_one; assert_equal 2, RuleA.one(1); end
        def test_safe; assert_equal 0, RuleA.safe("x"); end
        def test_outer; assert_equal 3, RuleA.outer(3); end
        def test_loaded; assert_equal 7, RuleA::LOADED; end
      end
    RUBY
    "other_test.rb" => <<~RUBY,
      require "minitest/autorun"
      require_relative "../lib/rule"
      #{SENTINEL}
      class RuleOtherTest < Minitest::Test
        def test_two; assert_equal 5, RuleA.two(2); end
        def test_limit; assert_equal 3, RuleA::LIMIT; end
      end
    RUBY
    "side_test.rb" => <<~RUBY
      require "minitest/autorun"
      require_relative "../lib/side"
      #{SENTINEL}
      class RuleSideTest < Minitest::Test
        def test_go; assert_equal 1, RuleSide.go; end
      end
    RUBY
  }.freeze

  # The saved keys that must equal a full capture.
  KEYS = %w[map load_lines load_methods load_method_bodies def_lines load_line_pairs].freeze

  # Seeds for each mode (seeds 2 to 6 take the partial path in both). The full
  # run (40 each, about 5 minutes) is too slow
  # for every suite run, so it runs when MUTINEER_FULL_RULE_TEST is set.
  SEEDS = if ENV["MUTINEER_FULL_RULE_TEST"]
            { "standalone" => 40, "boot" => 40 }
          else
            { "standalone" => 6, "boot" => 10 }
          end.freeze

  def test_partial_recapture_after_a_body_edit_equals_a_full_capture
    SEEDS.each do |mode, seeds|
      partial = 0
      seeds.times do |seed|
        partial += 1 if assert_seed_equals_full_capture(mode, seed)
      end
      assert_operator partial, :>, 0, "#{mode}: no seed took the partial path"
    end
  end

  # An added line in a def with rescue takes the partial path.
  def test_an_added_line_in_a_def_with_rescue_takes_the_partial_path
    Dir.mktmpdir("mutineer-597-rescue") do |dir|
      write_app(dir)
      run_capture(dir, "cache", "standalone")
      edit(dir, "rule.rb", "safe", :add, 2)
      partial = run_capture(dir, "cache", "standalone")
      refute_includes partial["captured"], "side_test.rb", partial["stderr"]
      assert_equal saved(run_capture(dir, "fresh", "standalone")), saved(partial)
    end
  end

  private

  # Captures, edits one body at random, recaptures, and compares with a full
  # capture of the edited tree. Returns true when the recapture was partial.
  def assert_seed_equals_full_capture(mode, seed)
    Dir.mktmpdir("mutineer-597-rule") do |dir|
      write_app(dir)
      rng = Random.new(seed)
      run_capture(dir, "cache", mode)
      file, name = [["rule.rb", "two"], ["rule.rb", "safe"], ["rule.rb", "outer"], ["rule.rb", "inner"],
                    ["rule.rb", "boot"], ["lonely.rb", "work"]].sample(random: rng)
      op = %i[add remove replace].sample(random: rng)
      edit(dir, file, name, op, rng.rand(1..3))
      partial = run_capture(dir, "cache", mode)
      full = run_capture(dir, "fresh", mode)
      assert_equal saved(full), saved(partial), "#{mode} seed #{seed}: #{op} in #{name}\n#{partial['stderr']}"
      partial?(partial)
    end
  end

  # The recapture was partial when it kept a test. Boot mode loads every test
  # file in the parent while Coverage runs, so there only the stderr count
  # shows it.
  def partial?(result)
    result["stderr"].include?("coverage cache: recaptured") || !result["captured"].include?("side_test.rb")
  end

  def write_app(dir)
    FileUtils.mkdir_p([File.join(dir, "lib"), File.join(dir, "test")])
    File.write(File.join(dir, "lib/rule.rb"), RULE_SOURCE)
    File.write(File.join(dir, "lib/lonely.rb"), LONELY_SOURCE)
    File.write(File.join(dir, "lib/side.rb"), SIDE_SOURCE)
    File.write(File.join(dir, "boot.rb"), %w[rule lonely side].map { |f| "require_relative \"lib/#{f}\"\n" }.join)
    TESTS.each { |name, body| File.write(File.join(dir, "test", name), body) }
  end

  # Edits the `_pad = 0` line of method `name`: adds `count` lines after it,
  # removes it, or replaces it with a line of the same length.
  def edit(dir, file, name, op, count)
    path = File.join(dir, "lib", file)
    lines = File.readlines(path)
    def_at = lines.index { |l| l.include?("def self.#{name}(") || l.include?("def self.#{name}\n") }
    pad_at = (def_at..).find { |i| lines[i].include?("_pad = 0") }
    indent = lines[pad_at][/\A */]
    case op
    when :add then lines.insert(pad_at + 1, *Array.new(count) { "#{indent}_pad = 0\n" })
    when :remove then lines.delete_at(pad_at)
    when :replace then lines[pad_at] = "#{indent}_pad = 1\n"
    end
    File.write(path, lines.join)
  end

  def saved(result)
    result["saved"].slice(*KEYS)
  end

  # Runs one capture in a child Ruby, so boot mode can start Coverage before
  # the boot file loads. Returns the saved coverage.json, the stderr and the
  # test files that ran under capture.
  def run_capture(dir, cache, mode)
    sentinel = File.join(dir, "sentinel")
    File.write(sentinel, "")
    script = <<~RUBY
      require "coverage"
      dir, cache, mode = ARGV
      Coverage.start(lines: true, methods: true) if mode == "boot"
      require File.join(dir, "boot.rb") if mode == "boot"
      require "mutineer"
      opts = { source_paths: %w[lib/rule.rb lib/lonely.rb lib/side.rb],
               test_paths: %w[test/rule_test.rb test/other_test.rb test/side_test.rb],
               cache_dir: File.join(dir, cache), project_root: dir }
      if mode == "boot"
        Mutineer::CoverageMap.new(**opts, boot_path: "boot.rb").build_via_fork
      else
        Mutineer::CoverageMap.new(**opts).build_or_load
      end
    RUBY
    _out, stderr, status = Open3.capture3({ "RULE_SENTINEL" => sentinel }, RbConfig.ruby, "-I#{LIB}", "-e", script,
                                          dir, cache, mode)
    flunk("#{status.exitstatus}: #{stderr}") unless status.success?

    { "saved" => JSON.parse(File.read(File.join(dir, cache, "coverage.json"))), "stderr" => stderr,
      "captured" => File.readlines(sentinel, chomp: true).uniq.sort }
  end
end
