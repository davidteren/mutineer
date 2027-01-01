# frozen_string_literal: true

require_relative "test_helper"
require "mutineer/daemon_backend"

# Rails proof that a full-reload daemon scores a macro mutant the way a fresh
# process does (#397). The fixture app has its own bundle.
class RailsMacroFullReloadTest < Minitest::Test
  APP = File.expand_path("fixtures/rails_app", __dir__)
  CRATE = File.join(APP, "app/models/crate.rb")
  STAMPED = File.join(APP, "app/models/concerns/stamped.rb")
  STRONG = File.join(APP, "test/models/crate_strong_test.rb")
  WEAK = File.join(APP, "test/models/crate_weak_test.rb")
  CASCADE = File.join(APP, "test/models/crate_item_cascade_test.rb")
  COUNT = File.join(APP, "test/models/crate_count_test.rb")
  OPERATORS = %w[macro_removal macro_option_removal].freeze

  def test_crate_macro_mutants_match_the_fresh_process_by_id
    sources = [CRATE, STAMPED]
    strong = fresh(sources, [STRONG])
    weak = fresh(sources, [WEAK])
    daemon_strong, daemon_weak = nil
    capture_subprocess_io do
      daemon_strong = daemon(sources, [STRONG])
      daemon_weak = daemon(sources, [WEAK])
    end

    assert_equal status_by_id(strong), status_by_id(daemon_strong), report(daemon_strong)
    assert_equal status_by_id(weak), status_by_id(daemon_weak), report(daemon_weak)
    refute_empty daemon_strong.results, report(daemon_strong)
    refute_empty daemon_weak.results, report(daemon_weak)
    assert daemon_strong.results.all?(&:killed?), report(daemon_strong)
    assert daemon_weak.results.all?(&:survived?), report(daemon_weak)
  end

  def test_a_test_of_another_file_kills_a_macro_mutant
    weak = nil
    combined = nil
    _out, err = capture_subprocess_io do
      weak = daemon([CRATE], [WEAK])
      combined = daemon([CRATE], [WEAK, CASCADE])
    end
    option = weak.results.find { |result| token(result) == "dependent: :destroy" }
    refute_nil option, report(weak)
    refute_empty weak.results, report(weak)
    assert_predicate option, :survived?
    match = combined.results.find { |result| result.id == option.id }
    refute_nil match, report(combined)
    assert_predicate match, :killed?
    refute_includes err, "every mutant that did not run at load scores no_coverage"

    map = nil
    capture_subprocess_io do
      map = Mutineer::DaemonBackend.build_coverage_map(daemon_config([CRATE], [CASCADE]), [CASCADE])
    end
    refute_nil map, "the cascade capture built a map"
    assert_empty lines_ran_by(map, CRATE)
    refute_includes map.failed_test_files, "test/models/crate_item_cascade_test.rb"
  end

  def test_a_macro_in_a_concern_hook_block_is_placed
    aggregate = nil
    capture_subprocess_io { aggregate = daemon([STAMPED], [STRONG]) }
    placed = aggregate.results.select { |result| result.subject.qualified_name == "Stamped.before_validation(:stamp)" }
    assert_equal [:killed], placed.map(&:status), report(aggregate)
  end

  def test_the_combined_clean_check_covers_each_test_file
    # The run comes first: on MySQL and PostgreSQL it makes the worker
    # database that the direct build below uses.
    _out, err = capture_subprocess_io { daemon([STAMPED], [STRONG, COUNT]) }
    refute_includes err, "the together check covers only"

    map = nil
    capture_subprocess_io do
      map = Mutineer::DaemonBackend.build_coverage_map(daemon_config([STAMPED], [STRONG, COUNT]), [STRONG, COUNT])
    end
    refute_nil map
    covered = lines_ran_by(map, STAMPED)
    assert_includes covered, "test/models/crate_strong_test.rb"
    refute_includes covered, "test/models/crate_count_test.rb"
  end

  def test_the_daemon_with_reload_refuses_macro_operators
    config = daemon_config([CRATE], [STRONG])
    config.strategy = "reload"
    error = assert_raises(Mutineer::ConfigError) { Mutineer::Runner.execute(config) }
    assert_includes error.message, "--strategy full_reload"
    assert_includes error.message, "--test-command"
  end

  def fresh(sources, tests)
    config = Mutineer::Config.new(
      sources: sources, tests: tests, operators: OPERATORS, jobs: 1, project_root: APP,
      cache_dir: File.join(APP, "tmp", "mutineer-macro-fresh"),
      test_command: "bin/rails test %{files}"
    )
    aggregate = nil
    Dir.chdir(APP) do
      aggregate, = Bundler.with_unbundled_env do
        prior = ENV.delete("DB")
        begin
          Mutineer::Runner.execute(config)
        ensure
          ENV["DB"] = prior unless prior.nil?
        end
      end
    end
    aggregate
  end

  def daemon(sources, tests)
    Dir.mktmpdir do |dir|
      aggregate, = Mutineer::Runner.execute(daemon_config(sources, tests, cache_dir: dir))
      return aggregate
    end
  end

  def daemon_config(sources, tests, cache_dir: File.join(APP, "tmp", "mutineer-macro-daemon"))
    Mutineer::Config.new(
      sources: sources, tests: tests, operators: OPERATORS, jobs: 1, project_root: APP,
      boot: "config/environment", rails: true, daemon: true, strategy: "full_reload",
      framework: "minitest", cache_dir: cache_dir
    )
  end

  def lines_ran_by(map, file)
    found = []
    File.foreach(file).with_index(1) do |_line, number|
      map.tests_for(file, number).each { |test| found << test unless found.include?(test) }
    end
    found
  end

  def status_by_id(aggregate)
    aggregate.results.to_h { |result| [result.id, result.status] }
  end

  def token(result)
    source = File.read(result.subject.file)
    source.byteslice(result.mutation.start_offset...result.mutation.end_offset)
  end

  def report(aggregate)
    aggregate.results.map { |result| "#{result.id} #{result.subject&.qualified_name} #{result.status}" }.join(", ")
  end
end
