# frozen_string_literal: true

require "rake/testtask"

# With LANG and LC_ALL unset (containers, agent sandboxes) Ruby reads files as
# US-ASCII, and the docs and site tasks fail on this repo's UTF-8 docs (#484).
# The tasks read UTF-8 text, so read it as UTF-8 in any shell. $VERBOSE hides
# the warning Ruby prints under -w, as test/test_helper.rb does since #478.
unless Encoding.default_external == Encoding::UTF_8
  verbose = $VERBOSE
  $VERBOSE = nil
  Encoding.default_external = Encoding::UTF_8
  $VERBOSE = verbose
end

# Rails-dependent daemon integration tests: they spawn a daemon under the fixture
# app's OWN bundle, so they belong with the dogfood job, never the Rails-free suite.
DAEMON_TESTS = %w[
  test/daemon_client_test.rb
  test/runner_daemon_test.rb
  test/daemon_worker_db_test.rb
  test/runner_daemon_parallel_test.rb
  test/daemon_coverage_test.rb
  test/rails_dogfood_daemon_test.rb
  test/rails_full_reload_daemon_test.rb
  test/rails_callback_restore_test.rb
  test/daemon_postgres_test.rb
  test/daemon_mysql_test.rb
  test/daemon_isolation_test.rb
  test/rails_macro_test_command_test.rb
  test/rails_macro_full_reload_test.rb
].freeze

Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  # Fixtures include *_test.rb files that are loaded into forked children by
  # the runner — they are not part of Mutineer's own suite. The daemon tests need
  # the Rails fixture bundle, so they run via `test:daemon` (rails-integration job).
  t.test_files = FileList["test/**/*_test.rb", ".claude/skills/**/*_test.rb"].exclude("test/fixtures/**/*", *DAEMON_TESTS)
  t.warning = false
end

namespace :test do
  desc "Daemon integration tests (require the Rails fixture app bundle installed)"
  Rake::TestTask.new(:daemon) do |t|
    t.libs << "lib" << "test"
    t.test_files = FileList[*DAEMON_TESTS]
    t.warning = false
  end
end

begin
  require "yard"

  YARD::Rake::YardocTask.new(:yard) do |t|
    t.stats_options = ["--list-undoc"]
  end

  namespace :yard do
    desc "Fail unless every object (incl. private) is documented. Writes no files"
    # No dependency on :yard, and --no-save: the check reads the source and
    # leaves no doc/ and no .yardoc/ behind. `rake yard` still writes the HTML.
    task :strict do
      require "open3"
      out, = Open3.capture2("yard", "stats", "--list-undoc", "--private", "--protected", "--no-save")
      puts out
      coverage = out[/([\d.]+)% documented/, 1]&.to_f
      abort "yard:strict could not parse coverage from `yard stats` output" if coverage.nil?
      abort "yard:strict failed: #{coverage}% documented (< 100%)" if coverage < 100.0
    end
  end
rescue LoadError
  # YARD is a development dependency; its tasks are simply unavailable without it.
end

require_relative "rake/site_docs"

namespace :docs do
  desc "Regenerate llms.txt lists and the exit-code contract splices"
  task :generate do
    MutineerSiteDocs.generate!
  end

  desc "Fail unless committed docs files match a fresh render"
  task :check do
    stale = MutineerSiteDocs.stale_files
    abort "docs:check stale: #{stale.join(', ')}. Run `rake docs:generate`." unless stale.empty?
  end
end

namespace :site do
  desc "Build the published GitHub Pages tree into _site"
  task :build do |_, args|
    # The destination argument is gone (#162). Fail, not ignore it, so an old
    # caller does not look for its output in the wrong place.
    abort "site:build takes no destination (argument or SITE_BUILD_DEST); it always builds into _site" if args.extras.any? || ENV["SITE_BUILD_DEST"]
    require_relative "rake/site_build"
    SiteBuild.generate!
  end
end

namespace :fizzy do
  desc "Run this checkout on the pinned Fizzy sample and compare counts (clone and gems cache in " \
       "$XDG_CACHE_HOME/mutineer/fizzy-sample, or ~/.cache/mutineer/fizzy-sample when it is unset; the first run clones and installs gems, so it takes longer)"
  task :sample do
    require_relative "rake/fizzy_sample"
    FizzySample.sample!
  rescue FizzySample::Error => e
    abort e.message
  end

  desc "Store the last fizzy:sample run's counts and survivor ids in rake/fizzy_sample.json"
  task :record do
    require_relative "rake/fizzy_sample"
    FizzySample.record!
  rescue FizzySample::Error => e
    abort e.message
  end
end

task default: :test
