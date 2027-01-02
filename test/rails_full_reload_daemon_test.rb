# frozen_string_literal: true

require_relative "test_helper"
require "mutineer/config"
require "mutineer/rails_worker_db"
require "mutineer/runner"

# Daemon proof for --strategy full_reload (#389, #479). The fixture app has
# its own bundle. The daemon child uses that Gemfile.
class RailsFullReloadDaemonTest < Minitest::Test
  APP = File.expand_path("fixtures/rails_app", __dir__)
  KEPT_SOURCES = %w[
    app/models/stamped_note.rb app/models/block_note.rb app/models/ranged_note.rb
    app/models/object_note.rb app/models/anonymous_note.rb app/models/once_note.rb
  ].freeze
  KEPT_TESTS = %w[
    test/models/kept/stamped_note_count_test.rb test/models/kept/block_note_test.rb
    test/models/kept/ranged_note_test.rb test/models/kept/object_note_test.rb
    test/models/kept/anonymous_note_test.rb test/models/kept/once_note_test.rb
  ].freeze
  KEPT_CLASSES = %w[StampedNote BlockNote RangedNote ObjectNote AnonymousNote OnceNote].freeze
  SHARED = %w[order postage parcel shipment billing/fee].freeze

  def test_each_kept_callback_case_runs_once_under_full_reload
    aggregate, _ignored, extras = run_app(KEPT_SOURCES, KEPT_TESTS)

    assert_equal 0, aggregate.killed_count
    assert_equal 0, aggregate.errored_count
    assert_equal [], extras[:callback_growth]
    KEPT_SOURCES.each do |path|
      rows = for_file(aggregate, path)
      refute_empty rows, path
      if path.end_with?("ranged_note.rb")
        assert rows.all?(&:ran_at_load?), rows.map(&:status).tally.inspect
        assert rows.all?(&:tested_at_load?), "floor ran at load and a test called it"
      else
        assert rows.all?(&:survived?), rows.map(&:status).tally.inspect
      end
    end
  end

  def test_reload_still_names_each_kept_callback_class
    _aggregate, _ignored, extras = run_app(KEPT_SOURCES, KEPT_TESTS, strategy: "reload")

    names = extras[:callback_growth].map(&:first)
    KEPT_CLASSES.each { |name| assert_includes names, name }
  end

  def test_a_fresh_process_says_survived_for_each_kept_callback_case
    aggregate = fresh_process(KEPT_SOURCES, KEPT_TESTS)

    assert aggregate.results.all?(&:survived?), aggregate.results.map(&:status).tally.inspect
    assert aggregate.results.none?(&:skipped?)
  end

  def test_full_reload_matches_reload_on_the_shared_models
    sources = SHARED.map { |name| "app/models/#{name}.rb" }
    tests = SHARED.map { |name| "test/models/#{name}_test.rb" }
    with_env("MUTINEER_EAGER_LOAD" => "1") do
      one = two = full_one = full_two = nil
      capture_subprocess_io do
        one, = run_app(sources, tests, strategy: "reload", jobs: 1)
        two, = run_app(sources, tests, strategy: "reload", jobs: 2)
        full_one, = run_app(sources, tests, jobs: 1)
        full_two, = run_app(sources, tests, jobs: 2)
      end
      assert_equal ids(one), ids(two)
      assert_equal ids(one), ids(full_one)
      assert_equal ids(one), ids(full_two)
    end
  end

  def test_full_reload_kills_a_hook_block_def_that_reload_cannot_place
    source = ["app/models/concerns/loudness.rb"]
    test = ["test/models/loud_note_test.rb"]
    reloaded = full = nil
    capture_subprocess_io do
      reloaded, = run_app(source, test, strategy: "reload")
      full, = run_app(source, test)
    end

    refute_empty reloaded.results
    refute_empty full.results
    assert reloaded.results.all?(&:unplaceable?), reloaded.results.map(&:status).tally.inspect
    assert full.results.all?(&:killed?), full.results.map(&:status).tally.inspect
  end

  # The block has an `alias_method`, so a reload does not run it again on the
  # class it keeps. Full reload builds a new class from the mutated file.
  def test_full_reload_kills_a_def_in_a_kept_builder_block
    source = ["app/models/builder_note.rb"]
    test = ["test/models/builder_note_test.rb"]
    reloaded = full = nil
    capture_subprocess_io do
      reloaded, = run_app(source, test, strategy: "reload")
      full, = run_app(source, test)
    end

    refute_empty reloaded.results
    assert reloaded.results.all?(&:unplaceable?), reloaded.results.map(&:status).tally.inspect
    assert_equal reloaded.results.size, full.results.size
    assert full.results.all?(&:killed?), full.results.map(&:status).tally.inspect
  end

  # #655: the constant outlives the reload, so its `||=` does not build the
  # mutated class. That is an error with its cause, never a survivor.
  def test_full_reload_reports_an_error_when_a_stored_lambda_has_built_its_constant
    full = nil
    with_env("MUTINEER_EAGER_LOAD" => "1") do
      capture_subprocess_io do
        full, = run_app(["app/models/lazy_level.rb"], ["test/models/lazy_level_test.rb"])
      end
    end

    refute_empty full.results
    assert full.results.all?(&:error?), full.results.map(&:status).tally.inspect
    assert full.results.all? { |result| result.details.to_s.include?("::LazyLevelValue is already set") },
           full.results.map(&:details).inspect
    assert full.results.all? { |result| result.details.to_s.include?(Mutineer::ReloadGuards::RELOAD_ADVICE) },
           full.results.map(&:details).inspect
  end

  def test_full_reload_places_a_superclass_block_def_and_a_load_time_skip
    sources = %w[app/models/superclass_block_note.rb app/models/load_skip_note.rb]
    tests = %w[test/models/superclass_block_note_test.rb test/models/load_skip_note_test.rb]
    fresh = fresh_process(sources, tests)
    full = reloaded = nil
    capture_subprocess_io do
      full, = run_app(sources, tests)
      reloaded, = run_app(sources, tests, strategy: "reload")
    end

    # A line the reload runs again has no verdict yet: a fresh process kills it and
    # full_reload records ran_at_load (limit L2, #669). Every other mutant matches.
    fresh_status = fresh.results.to_h { |result| [result.id, result.status] }
    full.results.each do |result|
      if result.ran_at_load?
        assert_equal :killed, fresh_status[result.id], result.id
      else
        assert_equal fresh_status[result.id], result.status, result.id
      end
    end
    assert full.results.none?(&:unplaceable?)
    assert reloaded.results.any?(&:unplaceable?)
  end

  def test_full_reload_does_not_mark_a_define_callbacks_def_unplaceable
    source = ["app/models/helper_chain_note.rb"]
    test = ["test/models/helper_chain_note_test.rb"]
    reloaded = full = nil
    capture_subprocess_io do
      reloaded, = run_app(source, test, strategy: "reload")
      full, = run_app(source, test)
    end

    reload_notes = named(reloaded, "note_callbacks")
    full_notes = named(full, "note_callbacks")
    refute_empty reload_notes
    assert reload_notes.all?(&:unplaceable?)
    refute_empty full_notes
    assert full_notes.none?(&:unplaceable?)
    assert full_notes.none?(&:error?)
    assert full_notes.all?(&:ran_at_load?)
  end

  def test_an_app_that_loses_state_on_reload_stops_the_run
    error = nil
    with_env("MUTINEER_RELOAD_UNSAFE" => "1") do
      error = assert_raises(Mutineer::SmokeCheckError) do
        capture_subprocess_io { run_app(["app/models/stale_note.rb"], ["test/models/stale_note_test.rb"]) }
      end
    end

    assert_includes error.message, "stale_note_test.rb"
    assert_includes error.message, "full_reload"
    assert_includes error.message, "to_prepare"
  end

  def test_a_reload_that_raises_stops_the_run
    error = nil
    with_env("MUTINEER_RELOAD_RAISES" => "1") do
      error = assert_raises(Mutineer::SmokeCheckError) do
        capture_subprocess_io { run_app(["app/models/order.rb"], ["test/models/order_test.rb"]) }
      end
    end

    assert_includes error.message, "full_reload"
  end

  def test_a_test_that_ran_the_old_class_gets_no_credit
    Dir.mktmpdir do |cache|
      with_env("MUTINEER_STALE_REGISTRY" => "1") do
        %w[test/models/stale_note_test.rb test/models/stale_mixed_test.rb].each do |test|
          aggregate = nil
          _out, err = capture_subprocess_io do
            aggregate, = run_app(["app/models/stale_note.rb"], [test], cache: cache, verbose: true)
          end
          assert aggregate.results.all?(&:no_coverage?), aggregate.results.map(&:status).tally.inspect
          assert aggregate.results.none?(&:survived?)
          assert_includes err, File.basename(test)
          assert_includes err, "stale_note.rb"
        end
        _out, err = capture_subprocess_io do
          run_app(["app/models/stale_note.rb"], ["test/models/stale_note_test.rb"], cache: cache, verbose: true)
        end
        assert_includes err, "stale_note_test.rb"
        assert_includes err, "stale_note.rb"
      end
    end
  end

  # The class has no name, so its name cannot tell old from new (#668).
  def test_a_test_that_ran_an_old_class_with_no_name_gets_no_credit
    source = ["app/models/held_shape.rb"]
    test = ["test/models/held_shape_test.rb"]
    held = fresh = nil
    _out, held_err = with_env("MUTINEER_STALE_REGISTRY" => "1") do
      capture_subprocess_io { held, = run_app(source, test, verbose: true) }
    end
    _out, fresh_err = capture_subprocess_io { fresh, = run_app(source, test, verbose: true) }

    refute_empty held.results
    assert held.results.all?(&:no_coverage?), held.results.map(&:status).tally.inspect
    assert_includes held_err, "through a class from before the reload"
    assert_match(/held_shape\.rb \(.*held_shape_test\.rb\)/, held_err)
    refute_empty fresh.results
    assert fresh.results.all?(&:killed?), fresh.results.map(&:status).tally.inspect
    refute_includes fresh_err, "through a class from before the reload"
  end

  def test_a_source_the_autoloader_does_not_manage_is_unplaceable
    aggregate = nil
    _out, err = capture_subprocess_io do
      aggregate, = run_app(["lib/fixture_rounding.rb"], ["test/models/fixture_rounding_test.rb"])
    end

    assert aggregate.results.all?(&:unplaceable?), aggregate.results.map(&:status).tally.inspect
    assert_includes err, "fixture_rounding.rb"
    refute_includes err, "through a class from before the reload"
  end

  def test_a_source_that_rails_does_not_eager_load_is_scored
    aggregate = nil
    with_env("MUTINEER_AUTOLOAD_ONLY" => "1") do
      _out, err = capture_subprocess_io do
        aggregate, = run_app(["extras/extra_rule.rb"], ["test/models/extra_rule_test.rb"])
      end
      assert_equal 0, aggregate.errored_count, err
    end

    assert aggregate.results.any?(&:killed?), aggregate.results.map(&:status).tally.inspect
    assert aggregate.results.none?(&:error?)
  end

  def test_the_worker_database_survives_connects_to
    log = nil
    with_env("MUTINEER_CONNECTS_TO" => "writing") do
      Dir.mktmpdir do |dir|
        log = File.join(dir, "routes")
        with_env("MUTINEER_ROUTE_LOG" => log) do
          capture_subprocess_io { run_app(["app/models/order.rb"], ["test/models/route_probe_test.rb"], jobs: 2) }
        end
        lines = File.readlines(log, chomp: true)
        assert_equal worker_database_names.sort, lines.uniq.sort
      end
    end
    refute File.exist?(File.join(APP, "storage", "test-0-0.sqlite3"))
  end

  def test_a_full_reload_boot_refuses_when_reloading_stays_off
    error = nil
    with_env("MUTINEER_RELOAD_OFF" => "1") do
      error = assert_raises(Mutineer::DaemonBootError) do
        capture_subprocess_io { run_app(["app/models/order.rb"], ["test/models/order_test.rb"]) }
      end
    end

    assert_match(/reloading is off/, error.message)
    assert_includes error.message, "cache_classes"
    assert_includes error.message, "run without --strategy full_reload"
  end

  def test_a_one_line_hook_def_with_two_includers_is_scored
    source = ["app/models/concerns/shared_loud.rb"]
    test = ["test/models/shared_loud_test.rb"]
    with_env("MUTINEER_EAGER_LOAD" => "1") do
      reloaded = full = nil
      capture_subprocess_io do
        reloaded, = run_app(source, test, strategy: "reload")
        full, = run_app(source, test)
      end
      [reloaded, full].each do |aggregate|
        assert aggregate.results.any?(&:killed?), aggregate.results.map(&:status).tally.inspect
        assert aggregate.results.none?(&:no_coverage?)
      end
    end
  end

  # #507 limit 1. Eager load stores the macro's blocks before the mutant, as an
  # in-process redefine run does. full_reload builds the calling class again.
  # `limits[:language] = 35` still has no test after the load (#669).
  LANGUAGE_STALE = {
    "call_to_receiver value.strip" => "ran_at_load",
    "comparison ==" => "ran_at_load",
    "call_to_receiver record.language" => "ran_at_load",
    "call_to_receiver record.language.downcase" => "ran_at_load",
    "call_to_receiver record.errors" => "ran_at_load",
    "statement_removal normalizers[:language] = ->(value) { value.strip }" => "ran_at_load",
    "statement_removal limits[:language] = 35" => "ran_at_load",
    "comparison >" => "survived",
    "statement_removal @language = self.class.normalizers[:language].call(language)" => "killed",
    "statement_removal @errors = []" => "killed",
    "statement_removal self.class.checks.each { |check| check.call(self) }" => "killed",
    "call_to_receiver self.class.normalizers[:language].call(language)" => "killed",
    "call_to_receiver self.class.normalizers" => "killed",
    "call_to_receiver self.class.checks.each { |check| check.call(self) }" => "killed",
    "call_to_receiver check.call(self)" => "killed",
    "call_to_receiver @language.size" => "killed",
    "call_to_receiver self.class.limits" => "killed"
  }.freeze

  LANGUAGE_FRESH = LANGUAGE_STALE.merge(
    "call_to_receiver value.strip" => "killed",
    "comparison ==" => "killed",
    "call_to_receiver record.language" => "killed",
    "call_to_receiver record.language.downcase" => "killed",
    "call_to_receiver record.errors" => "killed",
    "statement_removal normalizers[:language] = ->(value) { value.strip }" => "killed"
  ).freeze

  def test_full_reload_gives_a_stored_block_of_another_file_its_verdict
    sources = %w[app/models/language_record.rb app/models/language_product.rb]
    tests = ["test/models/language_product_test.rb"]
    operators = %w[comparison statement_removal call_to_receiver]
    reloaded = full = nil
    with_env("MUTINEER_EAGER_LOAD" => "1") do
      capture_subprocess_io do
        reloaded, = run_app(sources, tests, strategy: "reload", operators: operators)
        full, = run_app(sources, tests, operators: operators)
      end
    end

    assert_equal LANGUAGE_STALE, language_rows(reloaded)
    assert_equal LANGUAGE_FRESH, language_rows(full)
    limits = full.results.find { |result| language_key(result) == "statement_removal limits[:language] = 35" }
    assert limits.ran_at_load?
    refute limits.tested_at_load?, "no test is selected for a line that runs only at load (#669)"
  end

  def language_key(result)
    mutation = result.mutation
    text = File.read(result.subject.file)
    snippet = text.byteslice(mutation.start_offset, mutation.end_offset - mutation.start_offset)
    "#{mutation.operator} #{snippet}"
  end

  def language_rows(aggregate)
    rows = aggregate.results.to_h { |result| [language_key(result), result.status.to_s] }
    assert_equal rows.size, aggregate.results.size, "two mutants share a name: #{rows.keys}"
    rows
  end

  # Runs the daemon on the fixture app. `strategy` defaults to full_reload.
  #
  # @return [Array] Runner.execute's aggregate, ignored list and extras.
  def run_app(sources, tests, strategy: "full_reload", jobs: 1, cache: nil, verbose: false, operators: nil)
    Dir.mktmpdir do |dir|
      options = {}
      options[:operators] = operators if operators
      config = Mutineer::Config.new(
        sources: sources.map { |path| File.join(APP, path) },
        tests: tests.map { |path| File.join(APP, path) },
        project_root: APP, boot: "config/environment",
        rails: true, daemon: true, strategy: strategy, framework: "minitest", jobs: jobs,
        cache_dir: cache || dir, verbose: verbose, **options
      )
      return Mutineer::Runner.execute(config)
    end
  end

  # A fresh process for each mutant, through the app's own bundle.
  #
  # @return [Mutineer::AggregateResult]
  def fresh_process(sources, tests)
    config = Mutineer::Config.new(
      sources: sources.map { |path| File.join(APP, path) },
      tests: tests.map { |path| File.join(APP, path) },
      project_root: APP, jobs: 1,
      cache_dir: File.join(APP, "tmp", "mutineer-full-reload-fresh"),
      test_command: "bundle exec ruby -Itest -e 'ARGV.each { |f| require File.expand_path(f) }' %{files}"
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

  def for_file(aggregate, path)
    base = File.basename(path)
    aggregate.results.select { |result| result.subject&.file&.end_with?(base) }
  end

  def named(aggregate, name)
    aggregate.results.select { |result| result.subject&.name.to_s == name }
  end

  def ids(aggregate)
    aggregate.results.map { |result| [result.id, result.status] }.sort
  end

  # Names the route probe logs for worker 0 and worker 1. The probe writes
  # `File.basename` of the database, which is the worker name on Postgres and MySQL.
  #
  # @return [Array<String>]
  def worker_database_names
    db = Mutineer::RailsWorkerDb
    case ENV["DB"]
    when "postgres"
      base = ENV.fetch("PGDATABASE", "mutineer_rails_test")
      [0, 1].map { |slot| db.postgres_worker_database(base, slot) }
    when "mysql"
      base = ENV.fetch("MYSQL_DATABASE", "mutineer_rails_test")
      [0, 1].map { |slot| db.mysql_worker_database(base, slot) }
    else
      %w[test-0.sqlite3 test-1.sqlite3]
    end
  end

  def with_env(pairs)
    prior = pairs.keys.to_h { |key| [key, ENV[key]] }
    pairs.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    prior.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
