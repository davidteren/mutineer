# frozen_string_literal: true

require "json"
require "digest"
require "fileutils"
require "rbconfig"
require "coverage"
require "set"
require_relative "minitest_integration"
require_relative "minitest_failure_report"
require_relative "test_runners"
require_relative "child_stdout"
require_relative "orphan_guard"
require_relative "redaction"
require_relative "child_cause"
require_relative "project_path"
require_relative "pairing"
require_relative "work_tree"
require_relative "coverage_map/failed_test_blame"
require_relative "coverage_map/capture_reuse"
require_relative "coverage_map/capture"
require_relative "coverage_map/cache"
require_relative "coverage_map/work_tree_check"
require_relative "coverage_map/skeleton_digest"
require_relative "coverage_map/recording"
require_relative "coverage_map/clean_check"
require_relative "coverage_map/child_scripts"

module Mutineer
  # A `--coverage-from` capture that cannot be read, or does not fit this run.
  class CoverageFromError < StandardError; end

  # Maps `(source_file, line) -> [test_files]` so each mutant runs only against
  # the tests that actually exercise its line. Built once, then queried per
  # mutant via #tests_for. Persisted to .mutineer/coverage.json with a
  # content-based digest. A later run recaptures every test when a run input,
  # a loaded file, or the shape of a source changes. A change that stays inside
  # method bodies, without moving a line or editing a method that ran at load,
  # recaptures only the tests in that source's map entries (#421).
  #
  # Keys are "file:line" strings (relative to project_root) everywhere, in
  # memory and on disk, so load/save needs no key transformation.
  class CoverageMap
    # False when the prism gem does not load: the daemon loads this file in the
    # app's bundle, which can lack it (#777). Only the partial recapture needs
    # it. Not a check for a Prism constant, because an app can define its own.
    PRISM_LOADED = begin
      require "prism"
      true
    rescue LoadError
      false
    end

    include FailedTestBlame
    include CaptureReuse
    include Capture
    include Cache
    include WorkTreeCheck
    include SkeletonDigest
    include Recording
    include CleanCheck
    include ChildScripts

    # The folder inside the cache directory where a run that `since_paired_tests`
    # narrowed keeps its map (#553). The daemon loads this file without JobPlan,
    # so the name lives here.
    SINCE_DIR = "since"

    # True when `path` holds a coverage map Mutineer wrote: a JSON object with
    # a `digest` string and a `map` object. A missing file, or a user file
    # such as a saved report, gives false, so Mutineer never writes over it
    # or hides its changes (#553).
    #
    # @param path [String] file path.
    # @return [Boolean]
    def self.map_file?(path)
      data = JSON.parse(File.read(path, encoding: "UTF-8"))
      data.is_a?(Hash) && data["digest"].is_a?(String) && data["map"].is_a?(Hash)
    rescue SystemCallError, JSON::ParserError, EncodingError
      false
    end

    # Seconds per coverage subprocess before the parent kills it.
    DEFAULT_CAPTURE_TIMEOUT = 120

    # The combined clean check runs the clean-check test files in one process.
    # Its deadline is this factor times the summed capture seconds of those
    # files, and never less than the capture timeout.
    COMBINED_TIMEOUT_FACTOR = 1.5

    # The name {#verify_fallback_clean} gives a red or timed-out check in
    # {#failed_clean_tests}: it ran every --test file together (#729).
    FALLBACK_CLEAN_LABEL = "combined suite (every --test file)"

    # The shortest deadline of a clean check before a fallback that runs every
    # --test file with each mutant, as a multiple of the capture timeout
    # (#736). A build that failed early measured no test, so the usual
    # deadline would be one capture timeout for the whole suite.
    FALLBACK_CLEAN_TIMEOUT_FACTOR = 5

    # File descriptor in a capture subprocess that carries the JSON result to
    # the parent. Stdout stays free for test output, which goes to File::NULL.
    RESULT_FD = 3

    # Seconds a capture waits for its result after the child exits in time.
    # The result is already in the pipe then; the wait only lets the reader
    # thread run, even when the capture deadline has passed (#129).
    RESULT_GRACE = 1
    # The redaction module, by absolute path, for the subprocess scripts: they
    # write a failing test's report, or a load error, to the inherited stderr,
    # and either can quote DATABASE_URL.
    REDACTION_PATH = File.expand_path("redaction.rb", __dir__)

    # Cap for a failing clean-suite report on the SmokeCheckError line (#360).
    CLEAN_FAILURE_DETAIL_LIMIT = 800

    # Key in coverage.json that marks a map built after #426. Standalone
    # capture no longer credits every test with lines that ran only while the
    # sources loaded. A standalone cache without this key was built the old
    # way and is rebuilt once. Boot and daemon maps already omitted those
    # lines; a hit there does not read the key.
    NARROW_LOAD_LINES = "narrow_load_lines"

    # Part of both cache digests. Bump it when a change alters what a capture
    # records with no change to a digested file, so an older map is not
    # reused, in full or in part. 1: a daemon worker keeps its own database
    # after a `connects_to` (#673), so an older map may come from the base
    # database. 2: a map that the partial recapture of #726 saved after
    # lines moved can hold stale entries under a current digest, and that
    # code was reverted, so every older map is rebuilt once. 3: a def line
    # that two copies of one method share is credited (#743), so an older map
    # can hold that line as not covered. The same revision covers #742: a redefine
    # run with a boot file now loads unloaded sources before the boot read, so an older
    # map can credit their file-level lines to a test. 4: under redefine with a
    # boot file, a def that a computed `module_function` name copies is
    # credited for its instance copy, the one redefine mutates. 5: under
    # full_reload, a test that called a method of a class with no name from
    # before the reload loses its credit (#668), so an older map can hold it.
    CAPTURE_REVISION = 5

    # Keys a cache needs before a method-body edit can recapture part of the
    # map (#421). A cache saved before these keys existed is rebuilt once.
    PARTIAL_CACHE_KEYS = %w[run_inputs sources skeletons tests load_method_bodies].freeze

    # A cache saved before one method entry per def (start line and start
    # column, summed across owners) is rebuilt once. Two owners of one def
    # used to look like two methods on the line, so the line was skipped.
    DEF_ENTRY = "def_entry"

    # Key for the tests that kept load-only lines when the map was saved.
    # That list is the conventionally paired tests ({Pairing.infer_tests})
    # in this run, plus the tests a `tests:` map entry adds for that source
    # when a convention test is in the run (#467). {Pairing.infer_tests}
    # reads files that are not in this run. An exact spec replaces split
    # tests, and the content digest does not see a file the run did not
    # select. A standalone hit rebuilds when this list no longer matches.
    LOAD_LINE_PAIRS = "load_line_pairs"

    attr_reader :project_root, :cache_dir, :failed_test_files, :failed_clean_tests, :failed_clean_details,
                :phase_a_ran, :map

    # Clean checks that hit their deadline, keyed like {#failed_clean_tests},
    # with the deadline in seconds. Each key is also in {#failed_clean_tests},
    # so the run still stops, but {JobPlan.abort_if_unclean!} reports a
    # timeout, not a red suite.
    #
    # @return [Hash{String => Numeric}]
    attr_reader :clean_timeouts

    # Seconds the separate clean checks ran tests ({#verify_cached_clean},
    # {#verify_combined_clean}), or nil when neither ran a test (#495). On a
    # cache miss each test also ran alone during capture; that time is in the
    # capture, not here.
    #
    # @return [Float, nil]
    attr_reader :clean_check_seconds

    # Tests that called a method of a class from before a full reload, and the
    # sources they reached that way. Those tests get no credit for those sources.
    #
    # @return [Hash{String => Array<String>}] project-relative test path to source paths.
    attr_reader :stale_reach

    # The project-relative test files of the narrowed clean check, when they
    # failed together under `--since` and the tests of every source then
    # passed together, so the run went on (#722). A mutant that runs several
    # of them together can count as killed by mistake. nil when that did not
    # happen. The JSON report shows it as `summary.narrowed_clean_failed` (#728).
    #
    # @return [Array<String>, nil]
    attr_reader :narrowed_clean_failed

    # The source lines that ran while the app booted or the sources and the
    # `--require` files loaded, before any test ran, as a Set of "file:line"
    # keys like {#map}'s (#187, #217).
    # A mutant on such a line can change a value computed before the mutant was
    # applied, so its verdict is not trusted (`ran_at_load`).
    #
    # @return [Set<String>]
    attr_reader :load_lines

    # The source methods that were called while the app booted or the sources
    # and the `--require` files loaded, as a Set of "file:line:column" keys of
    # their `def` (#209). Line coverage cannot tell this for a one-line or
    # endless method: its `def` line counts when the method is defined.
    #
    # @return [Set<String>]
    attr_reader :load_methods

    # Seconds each test file took to capture, keyed by project-relative path
    # (#203). {#order_tests} runs the cheaper files first.
    #
    # @return [Hash{String => Float}]
    attr_reader :timings

    # Capture seconds shipped beside a daemon map for a macro mutant's deadline
    # (#397). {#order_tests} does not read these: on the daemon they would
    # reorder a method mutant's tests.
    #
    # @return [Hash{String => Numeric}]
    def capture_timings
      @capture_timings || {}
    end

    # @param timings [Hash] project-relative path to capture seconds.
    # @return [Hash]
    def capture_timings=(timings)
      @capture_timings = timings.is_a?(Hash) ? timings : {}
    end

    # Build a QUERY-ONLY map from data captured elsewhere (the daemon builds the
    # map app-side and ships `map` + `failed_test_files` over IPC; the tool
    # reconstructs it here for per-mutant selection). Skips the capture machinery
    # entirely: only the three fields #tests_for / #method_uncapturable? read are
    # set.
    #
    # @param map [Hash] the "file:line" => [test_files] map.
    # @param failed_test_files [Array<String>] test files whose capture failed.
    # @param project_root [String] project root (for path relativization).
    # @param failed_clean_tests [Array<String>] test files whose unmutated run failed.
    # @param failed_clean_details [Hash{String => String}] capped failure report per
    #   failed clean test (issue #360).
    # @param load_lines [Array<String>, Set<String>] "file:line" keys that ran at load ({#load_lines}).
    # @param load_methods [Array<String>, Set<String>] "file:line:column" keys of methods called at load
    #   ({#load_methods}).
    # @param timings [Hash{String => Float}] capture seconds per test file ({#timings}).
    # @param clean_timeouts [Hash{String => Numeric}] clean checks that timed out ({#clean_timeouts}).
    # @param clean_check_seconds [Float, nil] seconds the clean checks ran ({#clean_check_seconds}).
    # @param stale_reach [Hash] tests that called a pre-reload class ({#stale_reach}).
    # @param fallback [Boolean] the daemon could not build a map ({#fallback?}).
    # @param narrowed_clean_failed [Array<String>, nil] see {#narrowed_clean_failed}.
    # @return [Mutineer::CoverageMap] a query-only map.
    def self.from_data(map:, failed_test_files:, project_root:, failed_clean_tests: [],
                       failed_clean_details: {}, load_lines: [],
                       load_methods: [], timings: {}, clean_timeouts: {}, clean_check_seconds: nil,
                       stale_reach: {}, fallback: false, narrowed_clean_failed: nil)
      instance = allocate
      instance.instance_variable_set(:@narrowed_clean_failed, narrowed_clean_failed)
      instance.instance_variable_set(:@fallback, fallback)
      instance.instance_variable_set(:@map, map || {})
      instance.instance_variable_set(:@timings, timings || {})
      instance.instance_variable_set(:@load_lines, Set.new(load_lines || []))
      instance.instance_variable_set(:@load_methods, Set.new(load_methods || []))
      instance.instance_variable_set(:@failed_test_files, failed_test_files || [])
      instance.instance_variable_set(:@failed_clean_tests, failed_clean_tests || [])
      instance.instance_variable_set(:@failed_clean_details, failed_clean_details || {})
      instance.instance_variable_set(:@clean_timeouts, clean_timeouts || {})
      instance.instance_variable_set(:@clean_check_seconds, clean_check_seconds)
      instance.instance_variable_set(:@stale_reach, stale_reach.is_a?(Hash) ? stale_reach : {})
      instance.instance_variable_set(:@project_root, FsPath.read(project_root))
      instance
    end

    # @param tests_by_source [Hash{String => Array<String>}] the paired tests of
    #   each source, used by a standalone map only (#467). A map with
    #   `boot_path:` ignores it. With no convention test in the run, every
    #   test keeps the load-only lines, whatever the row holds. Rows whose
    #   sources normalize to the same real path (a symlink and its target)
    #   merge their test lists.
    def initialize(source_paths:, test_paths:, cache_dir: ".mutineer",
                   load_paths: ["lib"], project_root: Dir.pwd,
                   capture_timeout: DEFAULT_CAPTURE_TIMEOUT, boot_path: nil,
                   framework: "minitest", verbose: false, require_paths: [], coverage_from: nil,
                   extra_load_paths: [], own_paths: [], work_tree: nil, preloaded_owners: false,
                   strategy: nil, check_every_test: false, tests_by_source: {},
                   mutant_sources: nil)
      # True for a full_reload capture: only a class the reload built counts,
      # and a test that called a class from before the reload loses that file.
      @full_reload = strategy == "full_reload"
      # A macro job runs the test files of the run, except a failed capture and
      # a stale-reach file, so each clean check covers every test file (#397).
      @check_every_test = check_every_test == true
      @stale_reach = {}
      # True when the parent loaded every source's class before the capture
      # (redefine with a boot file, Runner.preload_owners). Those class bodies
      # then run in no test, so the map differs from one without the preload;
      # part of the cache key (#596).
      @preloaded_owners = preloaded_owners
      # The sources that hold a mutant of this run, known first only under
      # --since (#594); nil means not known. It narrows the clean check and is
      # not part of the cache key: it does not change the map.
      @mutant_sources = mutant_sources && Array(mutant_sources).map { |path| FsPath.read(path) }
      # Files of this run that no test reads: the report and the baseline (#595).
      @own_paths = Array(own_paths).compact.map { |path| FsPath.read(path) }
      # The work-tree record of this run (#595), taken before the app booted.
      @work_tree = work_tree
      @source_paths = Array(source_paths).map { |path| FsPath.read(path) }
      @require_paths = Array(require_paths).map { |path| FsPath.read(path) }
      @test_paths   = Array(test_paths).map { |path| FsPath.read(path) }
      @cache_dir    = FsPath.read(cache_dir)
      @coverage_from = coverage_from && FsPath.read(coverage_from)
      @load_paths   = Array(load_paths).map { |path| FsPath.read(path) }
      # The user's load_path directories (#491), in order; part of the cache key.
      @extra_load_paths = Array(extra_load_paths).map { |path| FsPath.read(path) }
      @project_root = FsPath.read(project_root)
      # The paired tests of each source, for a standalone map only (#467).
      # A map built with `boot_path:` never credits a load-only line, so the
      # value does not change that map. With no convention test in the run,
      # every test keeps the lines, whatever the row holds. A symlink spelling
      # and its target share one key: their mapped tests are unioned.
      @tests_by_source = tests_by_source.each_with_object({}) do |(source, tests), normalized|
        key = relativize(absolute(source))
        mapped = Array(tests).map { |test| relativize(absolute(test)) }
        normalized[key] = (normalized[key] || []) | mapped
      end
      @capture_timeout = capture_timeout
      @boot_path    = boot_path
      @framework    = framework || "minitest"
      @verbose      = verbose
      @map          = {}
      @failed_test_files = []
      @failed_clean_tests = []
      @failed_clean_details = {}
      @clean_timeouts = {}
      @clean_check_seconds = nil
      # Set once a --since run's wide set passed together after its narrowed set failed (#722).
      @narrowed_clean_failed = nil
      @load_lines   = Set.new
      @load_methods = Set.new
      @timings      = {}
      @loaded_dependencies = {}
      @phase_a_ran  = false
    end

    # Standalone entry: load the cached map when the content digest matches,
    # otherwise rebuild from subprocesses and overwrite the cache.
    def build_or_load
      warn_external_sources
      cached_or { run_phase_a }
    end

    # Boot-mode build: Coverage is already running in the parent (started before
    # the app booted, so booted source lines are instrumented). A clean `ruby`
    # subprocess has no booted env, so per-test coverage is captured by FORKING
    # the booted parent instead. Inverts into the same map #tests_for reads, and
    # reuses the digest cache (the digest mixes in the boot file so a boot cache
    # never collides with a standalone one).
    #
    # The lines that ran during boot are read here on every run, cache or not:
    # the boot runs every time, and no test is credited with those lines.
    def build_via_fork(after_fork: nil)
      warn_external_sources
      # Matched by real path in #record_load: a Coverage key is the path as
      # required, which can differ from the configured one (/var, /private/var).
      booted = Coverage.running? ? Coverage.peek_result : {}
      record_load(booted.transform_values { |v| v.is_a?(Hash) ? load_entry(v[:lines], v[:methods]) : v })
      cached_or(after_fork: after_fork) { run_phase_a_via_fork(after_fork: after_fork) }
    end

    # Runs every --test file the run kept together once, unmutated, and records a red
    # result or a timeout in {#failed_clean_tests}. The daemon calls it when
    # the map build raised: its fallback then runs every --test file with each
    # mutant, and the build's own clean check may have skipped some of them
    # (--since) or not run at all, so a red test would read as a kill (#729).
    # Its deadline is at least {FALLBACK_CLEAN_TIMEOUT_FACTOR} capture
    # timeouts, so a slow green suite is not stopped when the build failed
    # before it measured any test (#736).
    #
    # @param after_fork [Proc, nil] boot-mode fork hook.
    # @return [void]
    def verify_fallback_clean(after_fork: nil)
      ok, detail, timeout = combined_clean_pass(@test_paths, after_fork, timeout: fallback_clean_timeout)
      if timeout
        record_clean_timeout(FALLBACK_CLEAN_LABEL, timeout)
      elsif !ok
        record_failed_clean(FALLBACK_CLEAN_LABEL, detail)
      end
    end

    # The deadline of a clean check that runs every --test file together. The
    # daemon also sends it, for the check on a worker (#758).
    #
    # @return [Numeric] seconds.
    def fallback_clean_timeout
      [combined_clean_timeout(@test_paths), @capture_timeout * FALLBACK_CLEAN_TIMEOUT_FACTOR].max
    end

    # True for the map the daemon returns when it could not build one: it
    # holds only boot lines, and every mutant runs every test the run kept
    # ({DaemonBackend.job_result}). Any other map, an empty one included,
    # selects tests by coverage (#496).
    #
    # @return [Boolean]
    def fallback? = @fallback == true

    # Lookup: the test files that cover `file:line`, or [] when none do.
    # Per-file granularity; upgrade to per-method when throughput warrants
    # (requires Minitest method isolation + finer Coverage tracking).
    def tests_for(file, line)
      @map["#{relativize(file)}:#{line}"] || []
    end

    # The covering `tests` of a mutant in `file`, in the order a mutant run
    # loads them (#203): the files {Pairing.infer_tests} pairs with `file`
    # first, then the cheapest by {#timings}. A file with no timing comes
    # after the timed ones, and the path breaks a tie, so the same cache gives
    # the same order on every run. Costs compare in doubling buckets
    # (`log2(seconds - fastest + 1)`), so files of close cost keep their path
    # order when a rebuild measures them again. Taking off the fastest
    # captured file's time removes the startup cost every standalone capture
    # pays; a failed capture is timed again on each run, so it does not count,
    # and its own cost below that floor counts as the floor.
    # A run that stops at the first failure then reaches a fast killing test
    # before a slow file uses up the timeout.
    #
    # @param file [String] the mutated source file path.
    # @param tests [Array<String>] project-relative test paths from {#tests_for}.
    # @return [Array<String>] the same paths, reordered.
    def order_tests(file, tests)
      rel = relativize(absolute(file))
      @paired ||= {}
      paired = @paired[rel] ||= Pairing.infer_tests(rel, project_root: @project_root,
                                                         prefer: @framework || "minitest")
      base = @timings.except(*@failed_test_files).values.min || 0
      tests.sort_by do |t|
        cost = @timings[t]
        [paired.include?(t) ? 0 : 1, cost ? Math.log2([cost - base, 0].max + 1).floor : Float::INFINITY, t]
      end
    end

    # True when `file:line` ran while the app booted or the sources loaded
    # (see {#load_lines}).
    #
    # @param file [String] source file path.
    # @param line [Integer] 1-based line.
    # @return [Boolean]
    def ran_at_load?(file, line)
      @load_lines.include?("#{relativize(file)}:#{line}")
    end

    # True when the method whose `def` starts at `line` and `column` of `file`
    # was called while the app booted or the sources loaded (see {#load_methods}).
    #
    # @param file [String] source file path.
    # @param line [Integer] 1-based line of the `def`.
    # @param column [Integer] 0-based byte column of the `def`.
    # @return [Boolean]
    def method_ran_at_load?(file, line, column)
      @load_methods.include?("#{relativize(file)}:#{line}:#{column}")
    end

    # Is this source file's empty coverage the result of an *errored* capture
    # rather than a genuine coverage gap? True iff some capture failed this run
    # AND this file got zero coverage from any successful capture AND a failed
    # test file maps to it by the _test/_spec/test_ naming convention. Derived
    # from already-persisted state (@map keys + @failed_test_files). A split
    # name checks the longer source files that existed when that check first
    # ran for this map. Adding or deleting one of those files changes the
    # coverage digest, so the next run captures again instead of retargeting
    # a stored failure.
    #
    # File-level, convention-based attribution. A line covered only by a failed
    # test in an otherwise-covered file stays no_coverage (condition 2), and a
    # source with no naming-convention test match is never tainted. Upgrade path:
    # persist per-file coverage per successful run and diff against the failed
    # set, or record test->source targets explicitly.
    def uncapturable_source?(file)
      return false if @failed_test_files.empty?

      rel = relativize(absolute(file))
      return false if covered_source_files.include?(rel)

      failed_test_blames?(rel)
    end

    # Per-method taint. A mutant on a line whose enclosing method got zero
    # successful coverage, in a file a failed sibling test targets, is
    # :uncapturable (the capture that would have covered it errored), NOT a
    # genuine gap. A method with any covered line means its uncovered lines are a
    # real :no_coverage. A failed capture emits no coverage, so per-line intent is
    # unknowable; method-range + successful coverage is the finest derivable
    # signal. Fully-failed files behave exactly as uncapturable_source? did
    # (every method range has zero coverage).
    #
    # @param file [String] source file path.
    # @param line_range [Range] 1-based enclosing-method line range.
    # @return [Boolean]
    def method_uncapturable?(file, line_range)
      return false if @failed_test_files.empty?

      rel = relativize(absolute(file))
      return false unless failed_test_blames?(rel)

      line_range.none? { |ln| @map.key?("#{rel}:#{ln}") }
    end

    private

    # Loads the test files and installs {MinitestIntegration::FileOrder} so the
    # subprocess clean check and coverage capture shuffle each file the same
    # way as {MinitestIntegration.run} (#282). The child requires only the
    # file-order file, not the rest of the runner.
    #
    # @api private
    # @param files_list_source [String] Ruby source for the path arguments,
    #   one inspected string or several joined by commas.
    # @return [String] Ruby script text.
    def minitest_file_order_setup(files_list_source)
      path = File.expand_path("minitest_integration/file_order.rb", __dir__)
      <<~RUBY.chomp
        _rank = {}
        [#{files_list_source}].each_with_index do |_f, _i|
          load _f
          Minitest::Runnable.runnables.each { |_klass| _rank[_klass] ||= _i }
        end
        require #{path.inspect}
        Mutineer::MinitestIntegration.keep_file_order(_rank)
      RUBY
    end

    # Installs the RSpec seed watcher. The subprocess must do this before it
    # loads `--require` files, so a `config.seed=` there is recorded (#282).
    #
    # @api private
    # @return [String] Ruby script text.
    def rspec_seed_install
      seed = File.expand_path("test_runners/rspec_seed.rb", __dir__)
      <<~RUBY.chomp
        require #{seed.inspect}
        Mutineer::TestRunners::RSpecSeed.install!
      RUBY
    end

    # Ruby source that keeps spec files in the order given, the same hook as
    # {TestRunners::RSpec.run}. The seed watcher is installed earlier, before
    # the preloads ({#rspec_seed_install}).
    #
    # @api private
    # @param spec_list_source [String] Ruby source for the spec path arguments.
    # @return [String] Ruby script text.
    def rspec_order_preamble(spec_list_source)
      runner = File.expand_path("test_runners/rspec.rb", __dir__)
      <<~RUBY.chomp
        require #{runner.inspect}
        Mutineer::TestRunners::RSpec.keep_file_order([#{spec_list_source}])
      RUBY
    end

    # Returns absolute source paths.
    #
    # @return [Array<String>] absolute source paths.
    def abs_source_paths = @source_paths.map { |p| absolute(p) }

    # The sources, then the `--require` files, in the order standalone
    # {Runner.execute} requires them before it forks the mutants (#217).
    #
    # @api private
    # @return [Array<String>] absolute paths.
    def abs_preload_paths = abs_source_paths + @require_paths.map { |p| absolute(p) }

    # Returns absolute load paths.
    #
    # @return [Array<String>] absolute load paths.
    def abs_load_paths   = @load_paths.map { |p| absolute(p) }

    # Relativizes a path against the project root (see {ProjectPath.relative}).
    #
    # @api private
    # @param path [String] path to relativize.
    # @return [String] relative path, or an absolute path when outside the root.
    def relativize(path) = ProjectPath.relative(path, @project_root)

    # Expands a path relative to the project root (see {ProjectPath.absolute}).
    #
    # @api private
    # @param path [String] path to expand.
    # @return [String] absolute path.
    def absolute(path) = ProjectPath.absolute(path, @project_root)
  end
end
