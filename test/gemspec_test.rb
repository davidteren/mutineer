# frozen_string_literal: true

require_relative "test_helper"

# #315: the gem ships the agent skill and opts in as a Rails Hyperdrive
# companion, so `bin/rails hyperdrive:init` installs the skill into a Rails app.
# CI builds the gem but never looks inside it; this pins what the gemspec packages.
class GemspecTest < Minitest::Test
  SPEC = Gem::Specification.load("mutineer.gemspec")

  def test_ships_the_agent_skill
    assert_includes SPEC.files, "skills/mutineer/SKILL.md"
  end

  # #777: from Ruby 4.1, a bundle gets prism only through this dependency. The
  # range starts at the Prism that Ruby 3.4.0 ships, so `gem install mutineer`
  # needs no other gem on Ruby 3.4 and 4.0.
  def test_prism_is_the_one_runtime_dependency
    assert_equal %w[prism], SPEC.runtime_dependencies.map(&:name)
    range = SPEC.runtime_dependencies.first.requirement
    { "1.1.0" => false, "1.2.0" => true, "1.9.0" => true, "2.0.0" => true, "2.3.0" => true, "3.0.0" => false }
      .each { |version, fits| assert_equal fits, range.satisfied_by?(Gem::Version.new(version)), "prism #{version}" }
  end

  # Hyperdrive treats any non-blank hyperdrive_targets as the opt-in. The value
  # ("*" today) only steers `hyperdrive:discover` suggestions, so it is not pinned.
  def test_opts_in_as_a_rails_hyperdrive_companion
    refute_empty SPEC.metadata["hyperdrive_targets"].to_s.strip
  end
end
