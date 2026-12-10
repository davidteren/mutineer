# frozen_string_literal: true

module Mutineer
  class CoverageMap
    # Checks if the cached map is still current, and applies a full cache hit
    # or a partial recapture of the tests that a changed source affects.
    #
    # These are private methods of {Mutineer::CoverageMap}. They read and write
    # its instance variables.
    #
    # @api private
    module Cache
      # The reason when the saved map lacks a record that partial recapture
      # reads, or a record has the wrong shape (#558).
      OLDER_MAP = "the saved map is from an older Mutineer or is malformed"

      # The reason when the tests that pair with a source by name differ
      # from the saved map's: load-only lines would move (#426, #421).
      PAIRING_CHANGED = "the tests that pair with a source by name differ from the saved map"

      # The reason when a recaptured test ran other lines while the files
      # loaded than the saved map records, so the kept entries may be stale.
      LOAD_LINES_DIVERGED = "a recaptured test ran other lines while the files loaded than the saved map records"

      # The reason when {#run_inputs_digest} differs from the saved map's.
      RUN_INPUTS_CHANGED = "a --require file, the boot file, the strategy, the load paths or a file in them, " \
                           "the framework, the test seed or another run input differs from the saved map, or " \
                           "this Mutineer version records the map another way"

      private

      # Byte fingerprint of a file for cache dependency checks.
      #
      # @api private
      # @param abs [String] absolute path.
      # @return [String] hex digest.
      def file_fingerprint(abs)
        content = File.binread(abs)
        Digest::SHA256.hexdigest("#{content.bytesize}\0#{content}")
      end

      # True when the cached map recorded support-file fingerprints and they still
      # match. Missing validity data is a miss (rebuild).
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @param except [Array<String>] project-relative paths whose fingerprint
      #   may differ. A method-body edit of a run source is checked by the
      #   skeleton instead (#421). Any other loaded file still has to match.
      # @return [Boolean]
      def dependencies_match?(cached, except: [])
        cached["dependencies"].is_a?(Hash) && changed_dependency(cached, except: except).nil?
      end

      # The first file the saved map loaded that changed or is gone (#558).
      #
      # @api private
      # @param cached [Hash] parsed coverage.json with a `"dependencies"` Hash.
      # @param except [Array<String>] project-relative paths to skip.
      # @return [String, nil] project-relative path, or nil when none changed.
      def changed_dependency(cached, except: [])
        skip = except.to_set
        cached["dependencies"].each do |rel, fingerprint|
          next if skip.include?(rel)

          abs = absolute(rel)
          return rel unless File.file?(abs) && file_fingerprint(abs) == fingerprint
        end
        nil
      end

      # True when `cached` is a complete map for this exact run: same digest,
      # same loaded files, and the keys a later partial recapture needs.
      #
      # @api private
      # @param cached [Hash, nil] parsed coverage.json.
      # @return [Boolean]
      def cache_hit?(cached)
        cached && cached["digest"] == @digest && dependencies_match?(cached) &&
          cached.key?("load_methods") && cached.key?("timings") && well_formed_timings?(cached["timings"]) &&
          parallel_workers_match?(cached) && standalone_load_lines_current?(cached) &&
          partial_cache?(cached)
      end

      # True when `timings` is nil or a Hash of finite, non-negative numbers, so a
      # hand-edited cache cannot raise in test ordering (#546).
      #
      # @api private
      # @param timings [Object] the `"timings"` entry of a parsed coverage.json.
      # @return [Boolean]
      def well_formed_timings?(timings)
        timings.nil? || (timings.is_a?(Hash) && timings.values.all? { |t| t.is_a?(Numeric) && t.finite? && !t.negative? })
      end

      # True when `cached` has the keys {PARTIAL_CACHE_KEYS} names.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @return [Boolean]
      def partial_cache?(cached)
        PARTIAL_CACHE_KEYS.all? { |key| cached.key?(key) }
      end

      # Copies a saved map into this object. Boot mode keeps the load lines it
      # just read from the live boot.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @return [void]
      def apply_cache(cached)
        @map = cached["map"] || {}
        @timings = cached["timings"] || {}
        unless @boot_path
          @load_lines = Set.new(cached["load_lines"])
          @load_methods = Set.new(cached["load_methods"])
        end
        @failed_test_files = Array(cached["failed_test_files"])
        @failed_clean_tests = []
        @failed_clean_details = {}
        @clean_timeouts = {}
        @clean_check_seconds = nil
        @loaded_dependencies = cached["dependencies"] || {}
      end

      # How to recapture part of `cached`, or why the run must capture every
      # test (#558). The reason covers a class-body edit, a load-time method
      # whose body changed, a loaded file outside the run's sources, a run
      # input, and a change to which tests pair with a source (#421). A body
      # edit that adds or removes lines moves the saved load lines of that
      # source to their new place (#597), in a copy of `cached` under
      # `"cached"`. A project file that calls `caller`, `caller_locations`,
      # `source_location` or `const_source_location` refuses moved lines. A
      # line number read outside the project can still keep an old entry (#723).
      #
      # @api private
      # @param cached [Hash, nil] parsed coverage.json.
      # @return [Hash, String, nil] a plan with `"removed"`, `"recapture"`,
      #   `"changed_sources"` and `"cached"`; a reason String for the
      #   `[mutineer] coverage cache:` line; nil when there is no saved map.
      def partial_plan(cached)
        return nil unless cached.is_a?(Hash)

        tests = cached["tests"]
        sources = cached["sources"]
        skeletons = cached["skeletons"]
        unless partial_cache?(cached) && cached.key?("load_methods") && cached.key?("timings") &&
               well_formed_timings?(cached["timings"]) && cached["dependencies"].is_a?(Hash) &&
               cached["load_method_bodies"].is_a?(Hash) &&
               tests.is_a?(Hash) && sources.is_a?(Hash) && skeletons.is_a?(Hash) &&
               (@boot_path || (cached[NARROW_LOAD_LINES] == true && cached[LOAD_LINE_PAIRS].is_a?(Hash)))
          return OLDER_MAP
        end

        current_sources = source_fingerprints
        list = source_list_change(sources.keys, current_sources.keys)
        return list if list
        unless parallel_workers_match?(cached)
          shown = ->(value) { value.nil? ? "unset" : value.inspect }
          return "PARALLEL_WORKERS is #{shown.(ENV.fetch('PARALLEL_WORKERS', nil))} and the saved map has " \
                 "#{cached.key?('parallel_workers') ? shown.(cached['parallel_workers']) : 'no value'}"
        end
        return RUN_INPUTS_CHANGED unless cached["run_inputs"] == run_inputs_digest
        return PAIRING_CHANGED unless standalone_load_lines_current?(cached)

        outside = changed_dependency(cached, except: source_rels.to_a)
        if outside
          return "#{printable_path(outside)} changed or is gone since the saved map; it is not one of the run's " \
                 "sources, and Mutineer cannot tell which tests load it"
        end

        current_tests = test_fingerprints
        current_skeletons = source_skeletons
        changed_sources = []
        current_sources.each do |rel, fingerprint|
          next if sources[rel] == fingerprint

          skeleton = current_skeletons[rel]
          return "#{printable_path(rel)} cannot be parsed" if skeleton.nil?
          return "#{printable_path(rel)} changed outside a method body" if skeletons[rel] != skeleton

          changed_sources << rel
        end
        moved = moved_sources(cached["def_lines"], changed_sources)
        return moved if moved.is_a?(String)

        reader = run_time_line_reader(cached, moved)
        if reader
          return "lines moved in #{printable_path(moved.keys.first)} and #{printable_path(reader)} " \
                 "reads a line number at run time"
        end

        cached = remap_moved_lines(cached, moved)
        return cached if cached.is_a?(String)

        changed_load = changed_sources.find do |rel|
          !load_method_bodies_unchanged?(cached, [rel]) || (@boot_path && load_record_changed?(cached, [rel]))
        end
        return load_change_reason(changed_load, moved) if changed_load

        old_rels = tests.keys
        new_rels = current_tests.keys
        return PAIRING_CHANGED if pairing_sets_changed?(old_rels, new_rels)

        removed = old_rels - new_rels
        added = new_rels - old_rels
        edited = (new_rels & old_rels).select { |rel| tests[rel] != current_tests[rel] }
        failed = Array(cached["failed_test_files"]) & new_rels
        touching = tests_in_source_entries(cached["map"], changed_sources) & new_rels
        recapture = (added + edited + failed + touching).uniq
        # Keeping nothing is a full capture. It rebuilds load lines in one pass.
        if removed.empty? && recapture.size == new_rels.size
          return "every test is new, changed, failed in the last capture or covers a changed source"
        end

        { "removed" => removed, "recapture" => recapture, "changed_sources" => changed_sources, "cached" => cached }
      end

      # The reason when the run's sources are not the saved map's, or nil.
      # Standalone capture loads every source, so another source list
      # changes what each test ran (#558). A source added or removed in the
      # same folders also differs, so the line gives no fix.
      #
      # @api private
      # @param saved [Array<String>] project-relative sources of the saved map.
      # @param current [Array<String>] project-relative sources of this run.
      # @return [String, nil]
      def source_list_change(saved, current)
        added = current - saved
        gone = saved - current
        return nil if added.empty? && gone.empty?

        name = lambda do |rels|
          shown = rels.sort.first(WorkTreeCheck::WORK_TREE_NAMES).map { |rel| printable_path(rel) }
          more = rels.size - shown.size
          "#{shown.join(', ')}#{" and #{more} more" if more.positive?}"
        end
        parts = []
        parts << "adds #{name.(added)}" if added.any?
        parts << "drops #{name.(gone)}" if gone.any?
        "the run's source list differs from the saved map (it #{parts.join(' and ')})"
      end

      # The reason when a method that ran while `rel` loaded changed (#597).
      #
      # @api private
      # @param rel [String] project-relative source path.
      # @param moved [Hash] from {#moved_sources}.
      # @return [String]
      def load_change_reason(rel, moved)
        return "a method that ran while #{printable_path(rel)} loaded changed" unless moved.key?(rel)

        "lines moved in #{printable_path(rel)} and a method that ran while the file loaded changed"
      end

      # The changed sources whose method bodies gained or lost lines, each
      # with its saved and current line tables, or the reason the lines
      # cannot be moved: a saved table is missing, malformed or has another
      # row count, or a moved source reads `__LINE__` (#597, limit #724).
      # An added or removed method changes the skeleton, which the caller
      # checks first, so a row count that differs means a damaged table.
      #
      # @api private
      # @param saved [Object] the `"def_lines"` entry of a parsed coverage.json.
      # @param changed_sources [Array<String>] project-relative source paths.
      # @return [Hash{String => Array(Array, Array)}, String] rel to
      #   `[old_table, new_table]`, or a reason.
      def moved_sources(saved, changed_sources)
        return {} if changed_sources.empty?
        return OLDER_MAP unless saved.is_a?(Hash)

        changed_sources.each_with_object({}) do |rel, moved|
          old_table = saved[rel]
          new_table = body_line_table(absolute(rel))
          return OLDER_MAP unless well_formed_line_table?(old_table)
          return "#{printable_path(rel)} cannot be parsed" unless new_table
          return OLDER_MAP unless old_table.size == new_table.size
          next if old_table == new_table

          return "lines moved in #{printable_path(rel)} and it reads __LINE__" if reads_line?(absolute(rel))

          moved[rel] = [old_table, new_table]
        end
      end

      # True when `table` is an array of `[first, last]` rows of positive
      # integers, with first not above last.
      #
      # @api private
      # @param table [Object] one saved line table.
      # @return [Boolean]
      def well_formed_line_table?(table)
        table.is_a?(Array) && table.all? do |row|
          row.is_a?(Array) && row.size == 2 && row.all? { |n| n.is_a?(Integer) && n.positive? } && row[0] <= row[1]
        end
      end

      # A copy of `cached` whose `load_lines`, `load_methods` and
      # `load_method_bodies` keys of each moved source name the new lines. The
      # column stays. Returns `cached` itself when nothing moved, and the
      # reason when a key has no new place.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @param moved [Hash{String => Array(Array, Array)}] from {#moved_sources}.
      # @return [Hash, String]
      def remap_moved_lines(cached, moved)
        return cached if moved.empty?

        stuck = nil
        move = lambda do |key|
          rel = key_source(key)
          tables = moved[rel]
          next key unless tables

          line, *rest = key.delete_prefix("#{rel}:").split(":")
          new_line = moved_line(*tables, line.to_i)
          stuck ||= rel unless new_line
          [rel, new_line, *rest].join(":")
        end
        copy = cached.merge(
          "load_lines" => Array(cached["load_lines"]).map { |key| key.is_a?(String) ? move.call(key) : key },
          "load_methods" => Array(cached["load_methods"]).map { |key| key.is_a?(String) ? move.call(key) : key }
        )
        bodies = cached["load_method_bodies"]
        copy["load_method_bodies"] = bodies.to_h { |key, digest| [move.call(key), digest] } if bodies.is_a?(Hash)
        return copy unless stuck

        "lines moved in #{printable_path(stuck)} and a line that ran while the file loaded holds part of a " \
          "method body that gained or lost lines"
      end

      # Rebuilds the tests in `plan` and keeps the rest. Returns false when the
      # recaptured load snapshot disagrees with the cache: the caller then
      # captures every test. A kept test is not credited with another source's
      # load-only lines, because those entries are left as the full capture
      # stored them and {#record_paired_load_lines} does not add them back.
      #
      # @api private
      # @param plan [Hash] the plan from {#partial_plan}.
      # @param cached [Hash] parsed coverage.json.
      # @param after_fork [Proc, nil] boot-mode fork hook.
      # @return [Boolean] true when the partial map was saved.
      def apply_partial(plan, cached, after_fork)
        apply_cache(cached)
        removed = plan["removed"]
        recapture = plan["recapture"]
        (removed + recapture).each { |rel| drop_test(rel) }
        @failed_test_files -= (removed + recapture)
        @collect_load = true
        @seen_load_lines = nil
        @seen_load_methods = nil
        @test_paths.each do |path|
          capture_one(path, after_fork) if recapture.include?(relativize(path))
        end
        @collect_load = false
        return false if !@boot_path && recapture.any? && partial_load_diverged?(cached)

        refresh_dependency_fingerprints(plan["changed_sources"] + recapture)
        # A removed test keeps its fingerprint: a kept test may still load
        # that file, and the map does not record which test loaded what.
        sort_map_entries
        @phase_a_ran = true if recapture.any?
        warn_recaptured(recapture.size, @test_paths.size)
        checked = clean_check_test_paths
        verify_cached_clean(after_fork: after_fork,
                            test_paths: checked.reject { |test| recapture.include?(relativize(test)) })
        verify_combined_clean(after_fork: after_fork)
        warn_unchecked("coverage cache", checked, recaptured: recapture)
        save
        true
      end

      # Removes `rel` from every map entry and forgets its timing.
      #
      # @api private
      # @param rel [String] project-relative test path.
      # @return [void]
      def drop_test(rel)
        @map.each_value { |tests| tests.delete(rel) if tests.is_a?(Array) }
        @map.delete_if { |_key, tests| !tests.is_a?(Array) || tests.empty? }
        @timings.delete(rel)
      end

      # Puts every map entry in `@test_paths` order, which is the order a full
      # capture records tests.
      #
      # @api private
      # @return [void]
      def sort_map_entries
        @map.each_value { |tests| tests.sort_by! { |test| test_index(test) } if tests.is_a?(Array) }
      end

      # True when this boot's load lines or load methods for `changed_sources`
      # differ from the cache. The method body then changed what ran at boot,
      # so a kept test's coverage is not trusted.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @param changed_sources [Array<String>] project-relative source paths.
      # @return [Boolean]
      def load_record_changed?(cached, changed_sources)
        wanted = changed_sources.to_set
        pick = lambda do |keys|
          Array(keys).select { |key| wanted.include?(key_source(key)) }.to_set
        end
        pick.call(@load_lines) != pick.call(cached["load_lines"]) ||
          pick.call(@load_methods) != pick.call(cached["load_methods"])
      end

      # True when a recaptured standalone test saw different load lines than
      # the cache recorded. The body change reached load time.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @return [Boolean]
      def partial_load_diverged?(cached)
        return false unless @seen_load_lines

        @seen_load_lines != Set.new(Array(cached["load_lines"])) ||
          @seen_load_methods != Set.new(Array(cached["load_methods"]))
      end

      # Writes the current fingerprint of each `rels` entry over the cached one.
      # Only a path the cache already lists is refreshed: a test file that no
      # test loads is tracked by the "tests" fingerprints, as on a full capture.
      #
      # @api private
      # @param rels [Array<String>] project-relative paths.
      # @return [void]
      def refresh_dependency_fingerprints(rels)
        rels.each do |rel|
          next unless @loaded_dependencies.key?(rel)

          abs = absolute(rel)
          next unless File.file?(abs)

          @loaded_dependencies[rel] = file_fingerprint(abs)
        end
      end

      # Tests in `map` entries whose source is one of `source_rels`.
      #
      # @api private
      # @param map [Hash, nil] a "file:line" => [test files] map.
      # @param source_rels [Array<String>] project-relative source paths.
      # @return [Array<String>] project-relative test paths.
      def tests_in_source_entries(map, source_rels)
        return [] unless map.is_a?(Hash)

        wanted = source_rels.to_set
        map.each_with_object([]) do |(key, tests), list|
          next unless wanted.include?(key_source(key))

          Array(tests).each { |test| list << test if test.is_a?(String) && !list.include?(test) }
        end
      end

      # True when the conventional pair for any run source is a different set
      # of tests than the cache was built with. Load-only lines would move.
      #
      # @api private
      # @param old_rels [Array<String>] project-relative tests in the cache.
      # @param new_rels [Array<String>] project-relative tests in this run.
      # @return [Boolean]
      def pairing_sets_changed?(old_rels, new_rels)
        old_set = old_rels.to_set
        new_set = new_rels.to_set
        source_rels.any? { |rel| paired_among(rel, old_set) != paired_among(rel, new_set) }
      end

      # Conventional tests for `source_rel` that are in `test_rels`.
      #
      # @api private
      # @param source_rel [String] project-relative source path.
      # @param test_rels [Set<String>] project-relative test paths.
      # @return [Array<String>]
      def paired_among(source_rel, test_rels)
        Pairing.infer_tests(source_rel, project_root: @project_root, prefer: @framework || "minitest")
               .select { |path| test_rels.include?(path) }
               .sort
      end

      # Project-relative paths of this run's sources.
      #
      # @api private
      # @return [Set<String>]
      def source_rels
        @source_rels ||= @source_paths.to_set { |path| relativize(absolute(path)) }
      end

      # Fingerprint of each test file, by project-relative path.
      #
      # @api private
      # @return [Hash{String => String}]
      def test_fingerprints
        @test_paths.to_h { |path| [relativize(absolute(path)), file_fingerprint(absolute(path))] }
      end

      # Adds the load_path directories (#491) to `digest`, in the written
      # order, with the name and content of every file under each (#548:
      # data such as YAML or JSON too, and a name that starts with a dot).
      # A `.git` folder or file is left out: git rewrites it on its own. The
      # glob does not enter a folder reached through a symlink (#602). A
      # directory can change which file a test loads while every file the
      # last capture loaded stays the same: a reorder (#536), a new file
      # that shadows one in a later directory (#544), an edit outside the
      # project root, where loaded files are not fingerprinted (#539).
      # Each forces a full capture. The run's sources and tests are left
      # out: their own fingerprints decide a partial recapture (#421).
      # Mutineer's own files are left out too (the cache file, the report,
      # the baseline, {WorkTreeCheck#own_path?}, and those of the saved map,
      # {#saved_own_rels}): a run writes them, so the next run would capture
      # every test again. Adds nothing without load_path, so those runs keep
      # their digest. The files are read once for each map, though a run
      # computes its digests more than once.
      #
      # @api private
      # @param digest [Digest::SHA256]
      # @return [void]
      def digest_extra_load_dirs(digest)
        return if @extra_load_paths.empty?

        digest.update(@extra_load_dirs_key ||= extra_load_dirs_key)
      end

      # Hex digest of the load_path directories and their files, for
      # {#digest_extra_load_dirs}.
      #
      # @api private
      # @return [String]
      def extra_load_dirs_key
        own = (@source_paths + @test_paths + [cache_path, "#{cache_path}.tmp", @coverage_from] + @own_paths +
               saved_own_rels).compact.to_set { |path| absolute(path) }
        key = Digest::SHA256.new
        @extra_load_paths.each do |dir|
          root = absolute(dir)
          key.update("extraload\0#{dir}\0")
          Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort.each do |rel|
            path = File.join(root, rel)
            # A name that is not UTF-8 is read by its converted text, as {#own_path?} does.
            name = WorkTree.json_name(rel)
            next if File.directory?(path) || name.split("/").include?(".git") || own.include?(absolute(path))
            next if own_path?(name)

            key.update("extrafile\0#{rel}\0")
            hex = begin
              File.file?(path) && File.readable?(path) ? Digest::SHA256.file(path).hexdigest : "unreadable"
            rescue SystemCallError # removed or replaced between the glob and the read
              "unreadable"
            end
            key.update(hex)
          end
        end
        "extraloaddirs\0#{key.hexdigest}\0"
      end

      # The own files that the map this run compares with recorded ({#save}):
      # those of the `--coverage-from` capture, or of the cache file. That
      # run's report, written after it took its key, is then not a load_path
      # change for this run, as {WorkTreeCheck} reads the same list. Only
      # one run back: {#save} records this run's own files only, so a path
      # that stops being Mutineer output counts again a run later. Empty
      # when the file is missing, unreadable or has no git record.
      #
      # @api private
      # @return [Array<String>] project-relative paths.
      def saved_own_rels
        @saved_own_rels ||= begin
          data = JSON.parse(File.read(@coverage_from || cache_path, encoding: "UTF-8"))
          own = data.is_a?(Hash) && data["work_tree"].is_a?(Hash) ? data["work_tree"]["own"] : nil
          own.is_a?(Array) ? own.grep(String) : []
        rescue SystemCallError, JSON::ParserError
          []
        end
      end

      # Digest of everything that forces a full capture except source and test
      # contents (#421). The source list is included, so adding a source still
      # captures every test: standalone capture loads every source.
      #
      # @api private
      # @return [String] hex digest.
      def run_inputs_digest
        digest = Digest::SHA256.new
        source_rels.to_a.sort.each do |rel|
          digest.update("source\0")
          digest.update(rel)
          digest.update("\0")
        end
        @require_paths.each { |path| digest_group(digest, "require", [digest_path(path)]) }
        digest_group(digest, "boot", [digest_path(@boot_path)]) if @boot_path
        ownership_paths.each do |rel|
          digest.update("owner\0")
          digest.update(rel)
          digest.update("\0")
        end
        @load_paths.sort.each { |load_path| digest.update("loadpath\0#{load_path}\0") }
        digest_extra_load_dirs(digest)
        digest.update("preloadedowners\0") if @preloaded_owners
        digest.update("framework\0#{@framework}\0")
        digest.update("revision\0#{CAPTURE_REVISION}\0")
        digest_test_seed(digest)
        digest.hexdigest
      end
    end
  end
end
