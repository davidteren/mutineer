# frozen_string_literal: true

module Mutineer
  class CoverageMap
    # Refuses a saved map when a file changed that no other cache check sees
    # (#595): a view, a fixture, a lock file, a Ruby file that no test had
    # loaded. The saved map records the commit of its run and a fingerprint of
    # each path that differed from that commit ({WorkTree.record}).
    #
    # These are private methods of {Mutineer::CoverageMap}. They read its
    # instance variables.
    #
    # @api private
    module WorkTreeCheck
      private

      # Paths named in one stderr line.
      WORK_TREE_NAMES = 3

      # The line for a run that reuses a map with no git answer at all. #602
      # tracks the limits of this check. The remedy is to delete the cache
      # file, or for `--coverage-from` to capture again.
      NO_GIT_NOTE = "git gives no answer for this project (no repository, git is not installed, or git ignores or " \
                    "refuses the folder), so an edit to a view, a fixture or a lock file is not seen; after such " \
                    "an edit, %<remedy>s (https://github.com/davidteren/mutineer/issues/602)"

      # The reason when git cannot give the list of changed files.
      GIT_FAILED = "git could not list the changed files (run git status in the project to see why; the check needs git 2.24 or later)"

      # True when `record` has the shape {#save} writes. The commit must be a
      # full commit id ({WorkTree::COMMIT_ID}) or nil: the cache file can be
      # edited, and the commit goes to git as an argument. Each `"dirty"` key
      # must be a path inside the root, as git lists it: the check reads that
      # file.
      #
      # @api private
      # @param record [Object] the `"work_tree"` entry of a parsed coverage.json.
      # @return [Boolean]
      def well_formed_work_tree?(record)
        commit = record.is_a?(Hash) ? record["commit"] : nil
        record.is_a?(Hash) && (commit.nil? || (commit.is_a?(String) && commit.match?(WorkTree::COMMIT_ID))) &&
          record["dirty"].is_a?(Hash) &&
          record["dirty"].all? { |rel, print| inside_rel?(rel) && (print.nil? || print.is_a?(String)) } &&
          %w[own during_run].all? { |key| record[key].nil? || (record[key].is_a?(Array) && record[key].all?(String)) }
      end

      # True when `rel` is a relative path with no `..` part and no NUL byte.
      #
      # @api private
      # @param rel [Object]
      # @return [Boolean]
      def inside_rel?(rel)
        rel.is_a?(String) && !rel.empty? && !rel.start_with?("/") && !rel.include?("\0") && !rel.split("/").include?("..")
      end

      # Why the work tree does not allow a reuse of `cached`, and a note for a
      # reuse that goes on. Compares the saved record with the work tree now,
      # and with `@work_tree`, the record of this run, so a file edited after
      # that record (during the app boot) counts as changed. Prints nothing.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json with a well-formed `"work_tree"`.
      # @param saved_name [String] what the user calls `cached`: "the saved map" or "the capture".
      # @return [Array] the reason or nil, the note or nil, and for changed
      #   files the full sorted path list (absent otherwise), for `--verbose`.
      def work_tree_refusal(cached, saved_name = "the saved map")
        during = Array(cached["work_tree"]["during_run"]).sort
        return [changed_files_reason(during.to_h { |rel| [rel, :during_run] }, saved_name), nil, during] if during.any?

        commit = cached["work_tree"]["commit"]
        mine = @work_tree["commit"]
        if commit.nil?
          return ["#{saved_name} records no git commit, and the project has one now", nil] if mine
          unless WorkTree.inside?(@project_root)
            remedy = @coverage_from ? "capture it again" : "delete #{relativize(absolute(cache_path))}"
            return [nil, format(NO_GIT_NOTE, remedy: remedy)]
          end

          # A record with no commit while git has one: the listing failed.
          return [GIT_FAILED, nil] if WorkTree.head(@project_root)

          return ["git gives no commit for this project (it has no commit yet, or git failed), so the changed files cannot be listed", nil]
        end
        return [GIT_FAILED, nil] unless mine

        now = WorkTree.changed_since(commit, @project_root)
        if now
          changes = unscoped_changes(cached, now)
          return [changed_files_reason(changes, saved_name), nil, changes.keys]
        end
        # A git that cannot give HEAD now fails for another reason than a missing commit.
        return [GIT_FAILED, nil] if WorkTree.commit?(commit, @project_root) || !WorkTree.head(@project_root)

        ["the commit of #{saved_name} is not in this clone (a shallow clone, or a commit that no branch holds now; " \
         "fetch the full history, in GitHub Actions with fetch-depth: 0)", nil]
      end

      # The reason text for changed files: one path, or a count and up to
      # {WORK_TREE_NAMES} paths. Nil when nothing changed.
      #
      # @api private
      # @param changes [Hash{String => Symbol}] path => `:changed`, `:no_print` or `:during_run`, sorted by path.
      # @param saved_name [String] "the saved map" or "the capture".
      # @return [String, nil]
      def changed_files_reason(changes, saved_name)
        return nil if changes.empty?

        shown = changes.keys.first(WORK_TREE_NAMES).map { |rel| printable_path(rel) }
        more = changes.size - shown.size
        one = changes.size == 1
        what = one ? shown.first : "#{changes.size} files (#{shown.join(', ')}#{" and #{more} more" if more.positive?})"
        causes = changes.values.uniq
        if causes == [:no_print]
          "#{what} cannot be fingerprinted (a folder, a nested repository, a changed submodule, an unreadable file " \
            "or a name that is not UTF-8): add #{one ? 'it' : 'them'} to .gitignore or remove #{one ? 'it' : 'them'}"
        elsif causes == [:during_run]
          "#{what} changed while the last run was in progress"
        else
          "#{what} changed since #{saved_name}, and Mutineer cannot tell which tests #{one ? 'it affects' : 'they affect'}"
        end
      end

      # The changed paths that no other cache check handles, each with its
      # cause. A path is unchanged when its saved fingerprint equals the file
      # now and the path did not change since this run's record. A source or
      # a test of this run, and a Ruby file the saved map loaded, are left to
      # their own checks, unless that check cannot see the change: the file
      # changed while the last run was in progress, and the cache saved its
      # new fingerprint (`:during_run`, #604).
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @param now [Array<String>] paths that differ from the saved commit now.
      # @return [Hash{String => Symbol}] path relative to the project root => cause, sorted by path.
      def unscoped_changes(cached, now)
        saved = cached["work_tree"]["dirty"]
        saved_own = Array(cached["work_tree"]["own"]) - foreign_map_rels
        scoped = source_rels.to_set + test_fingerprints.keys
        scoped.merge(cached["dependencies"].keys) if cached["dependencies"].is_a?(Hash)
        candidates = (now | saved.keys | @work_tree["dirty"].keys).sort
        # The record was taken before the app booted: these changed during the boot.
        moved = changed_since_record(candidates.reject { |rel| scoped.include?(rel) }).to_set
        candidates.each_with_object({}) do |raw, changes|
          rel = WorkTree.json_name(raw)
          # Either record can hold a name with invalid bytes replaced by
          # `?` and a nil fingerprint. Once git stops listing the raw path,
          # the converted name alone cannot identify a reach sentinel.
          if rel.include?("?") && rel.match?(REACH_SENTINEL) &&
             [saved, @work_tree["dirty"]].any? { |dirty| dirty.key?(rel) && dirty[rel].nil? }
            changes[rel] = :no_print
            next
          end
          # A name that is not UTF-8 never matches (KTD9).
          current = rel.equal?(raw) ? WorkTree.fingerprint(@project_root, rel) : nil
          next if (saved[rel] && saved[rel] == current && !moved.include?(rel)) ||
                  (rel.equal?(raw) && (own_rels.include?(rel) || saved_own.include?(rel))) || own_path?(raw)

          if scoped.include?(rel)
            changes[rel] = :during_run unless cache_sees_change?(cached, rel)
          else
            changes[rel] = current.nil? || (saved.key?(rel) && saved[rel].nil?) ? :no_print : :changed
          end
        end
      end

      # The sources and tests whose fingerprint at save time differs from the
      # one at the start of {#cached_or}, or whose git state differs from this
      # run's record: they changed while this run was in progress, so the map may hold their old text (#604). {#save} keeps
      # the list, and the next run captures every test. Catches a file that
      # is edited again before the next run, which {#cache_sees_change?}
      # cannot.
      #
      # @api private
      # @param now [Hash{String => String}] fingerprints of the sources and tests at save time.
      # @return [Array<String>] sorted project-relative paths.
      def during_run_rels(now)
        rels = @start_prints ? (now.keys | @start_prints.keys).reject { |rel| now[rel] == @start_prints[rel] } : []
        (rels | changed_since_record(now.keys)).sort
      end

      # The given paths whose git state differs now from this run's record,
      # which a caller that boots an app took before the boot. So an edit
      # during the boot counts too, which the start prints of {#cached_or}
      # miss. {#unscoped_changes} uses it for the other files. It lists against the recorded commit, so a commit or checkout
      # during the run does not hide an edit. When git fails now, every path
      # counts as changed. Empty when the record has no commit.
      #
      # @api private
      # @param rels [Array<String>] project-relative paths of the sources and tests.
      # @return [Array<String>]
      def changed_since_record(rels)
        return [] unless @work_tree && @work_tree["commit"]

        listed = WorkTree.changed_since(@work_tree["commit"], @project_root)
        return rels unless listed

        listed = listed.to_set
        before = @work_tree["dirty"]
        rels.select do |rel|
          now = listed.include?(rel) ? WorkTree.fingerprint(@project_root, rel) : nil
          before.key?(rel) != listed.include?(rel) || before[rel] != now
        end
      end

      # True when no fingerprint the cache saved for `rel` equals the file
      # now, so the digest, {Cache#partial_plan} or {Cache#dependencies_match?}
      # handles the change. False when one of them equals it: the record of
      # the last run says the file changed, so the cache took that print
      # during the run (#604). One differing print is not enough: a source's
      # loaded-file print is taken at its capture, its source print at save,
      # and {Cache#partial_plan} reads only the second.
      #
      # @api private
      # @param cached [Hash] parsed coverage.json.
      # @param rel [String] path relative to the project root.
      # @return [Boolean]
      def cache_sees_change?(cached, rel)
        prints = %w[sources tests dependencies].filter_map { |key| cached[key][rel] if cached[key].is_a?(Hash) }
        abs = absolute(rel)
        return true if prints.empty? || !File.file?(abs)

        current = file_fingerprint(abs)
        prints.none?(current)
      rescue SystemCallError
        true
      end

      # `rel` with each control character as `?`: a file name can hold a
      # newline or an escape character, and it goes into one stderr line.
      #
      # @api private
      # @param rel [String] path relative to the project root.
      # @return [String]
      def printable_path(rel) = rel.gsub(/[[:cntrl:]]/, "?")

      # A mutant temp file beside a source (OrphanGuard::TEMP_BASENAME). A
      # concurrent run can leave one there while this run takes its record.
      MUTANT_TEMP = %r{(?:\A|/)\.?mutineer_(?:mutant|daemon)\d{8}-[^/]*\.rb\z}

      # The callback-growth log of a reload or daemon run
      # (JobPlan.create_callback_growth_log). It is in TMPDIR, which can be
      # inside the project, and each run makes a new one.
      CALLBACK_LOG = %r{(?:\A|/)mutineer-callback-growth\d{8}-[^/]*\.log\z}

      # The placement record of a reload mutant (JobPlan.placement_record). It
      # is in the cache folder, and a run at the same time can have one.
      PLACEMENT_RECORD = %r{(?:\A|/)mutineer-placement\d{8}-[^/]*\.log\z}

      # A reach sentinel of a concurrent run in a custom cache folder (#781).
      REACH_SENTINEL = %r{(?:\A|/)mutineer-reach-\d{8}-\d+-[^/]+\.touch\z}

      # True for a path in a place where Mutineer keeps its own state, which
      # the tests of a project do not read: the `.mutineer` folder of the
      # project root, `.mutineer.yml` in the project root (Config's file
      # name), a file-swap lock or backup beside a source
      # (FileSwap::LOCK_DIR_NAME, FileSwap::BACKUP_SUFFIX), a mutant temp
      # file ({MUTANT_TEMP}), the callback-growth log ({CALLBACK_LOG}), a
      # placement record ({PLACEMENT_RECORD}) or a reach sentinel ({REACH_SENTINEL}).
      # A full run and a narrowed run keep their sentinels in two folders
      # ({#other_cache_dir}), and each run accepts both.
      # Compare the parent directory, so a symlink to the cache works even
      # after the other run has removed its sentinel. A direct map uses a
      # relative cache directory from the working directory, as {#cache_path} does.
      #
      # @api private
      # @param rel [String] path relative to `root`.
      # @param root [String] the project root or the load directory being scanned.
      # @return [Boolean]
      def own_path?(rel, root = @project_root)
        rel == ".mutineer.yml" || rel.start_with?(".mutineer/") || "/#{rel}".include?("/.mutineer/file-swap-locks/") ||
          rel.end_with?(".mutineer-backup") || rel.match?(MUTANT_TEMP) || rel.match?(CALLBACK_LOG) ||
          rel.match?(PLACEMENT_RECORD) ||
          (rel.match?(REACH_SENTINEL) && [@cache_dir, other_cache_dir].any? { |dir| File.identical?(File.join(root.b, File.dirname(rel.b)), dir) })
      end

      # The files this run writes or reads for itself, relative to the project
      # root: its cache file and the temporary file of {#save}, the map of
      # the other run kind ({#other_map_paths}), the `--coverage-from` file, and the report and baseline. {#save} keeps the
      # list in the record, so a later run does not take the report of this
      # run for a project change.
      #
      # A file that does not exist yet, such as the report before the run
      # writes it, is placed by the real path of its folder, so a folder
      # reached through a symlink still gives the path git lists. A name that
      # is not UTF-8 is left out: JSON cannot hold it, and a converted copy
      # could match another file (`x\xFF` and `x?`). git then lists it as a
      # path that cannot be fingerprinted.
      #
      # @api private
      # @return [Array<String>]
      def own_rels
        @own_rels ||= ([cache_path, "#{cache_path}.tmp", *other_map_paths, @coverage_from] + @own_paths).compact.filter_map { |path| own_rel(path) }
      end

      # The project-relative name of one own file, for {#own_rels}. Nil for a
      # name that is not UTF-8.
      #
      # @api private
      # @param path [String]
      # @return [String, nil]
      def own_rel(path)
        abs = absolute(path)
        rel = FsPath.read(relativize(File.join(ProjectPath.root_real(File.dirname(abs)), File.basename(abs))))
        rel if WorkTree.json_name(rel).equal?(rel)
      end

      # The cache folder of the other run kind: `<cache_dir>/since/` for a full
      # run, and the parent folder for a map whose folder is named `since`.
      #
      # @api private
      # @return [String]
      def other_cache_dir
        File.basename(@cache_dir) == SINCE_DIR ? File.dirname(@cache_dir) : File.join(@cache_dir, SINCE_DIR)
      end

      # The other run kind's map path and its temporary file, whether or not
      # they count as own files ({#other_map_paths}).
      #
      # @api private
      # @return [Array<String>]
      def other_map_candidates
        other = File.join(other_cache_dir, File.basename(cache_path))
        [other, "#{other}.tmp"]
      end

      # Names of {#other_map_candidates} while a file there is not a Mutineer
      # map. A saved record that lists them as own does not hide that file.
      #
      # @api private
      # @return [Array<String>]
      def foreign_map_rels
        other_map_paths.empty? ? other_map_candidates.filter_map { |path| own_rel(path) } : []
      end

      # The map file and its temporary file of the other run kind (#553): the
      # narrowed map in `<cache_dir>/since/` for a full-run map, and the
      # full-run map in the parent folder for a map whose folder is named
      # `since`. Each map counts the other as Mutineer's own file, so a
      # narrowed run does not make the full run capture every test.
      #
      # A map whose folder is named `since` counts the parent's map as its
      # own; that only means a change of that file does not force a capture.
      # A full-run map whose own folder is named `since` does not count
      # `<cache_dir>/since/coverage.json`, so for that user a narrowed run can
      # still make the full run capture every test (#647).
      #
      # The paths do not count while a file there is not a Mutineer map
      # ({CoverageMap.map_file?}): a project data file at that path, with a
      # `--cache-dir` inside the project, stays a change the check sees.
      #
      # @api private
      # @return [Array<String>]
      def other_map_paths
        other = absolute(other_map_candidates.first)
        File.exist?(other) && !CoverageMap.map_file?(other) ? [] : other_map_candidates
      end
    end
  end
end
