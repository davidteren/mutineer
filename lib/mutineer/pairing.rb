# frozen_string_literal: true

require "pathname"
require "set"
require_relative "project_path"

module Mutineer
  # Source -> test pairing by path convention (#11). Pure stdlib path logic:
  # no Rails, no class loading, no process. Six jobs:
  #   * expand_sources — a directory argument becomes its sorted **/*.rb files;
  #                     a quoted glob becomes the .rb files it matches (#644);
  #                     a file inside the root becomes its root-relative path.
  #                     For `mutineer run`, a test folder below a directory
  #                     argument is left out (#554).
  #   * expand_test: one --test value (#380). A directory becomes the test
  #                     files under it. A glob becomes the files it matches.
  #                     An existing file stays as typed.
  #   * resolve_test_map — expand each `tests:` map entry's source and test
  #                     patterns (#382), clean and dedupe the file lists, and
  #                     record every pattern that matched no file.
  #   * mapped_tests_for — the mapped tests for one source from a resolved
  #                     map, concatenated in entry order (#382).
  #   * infer_tests    — a source's test files by convention (app/ and lib/
  #                     sources map to test/.../_test.rb, test/.../<name>_*_test.rb,
  #                     test/.../test_*.rb or spec/.../_spec.rb), preserving
  #                     namespaced subdirectories. The first EXISTING exact
  #                     candidate stays first. Split Minitest files join a
  #                     Minitest match. A matched spec is left as that one file.
  #                     A concern at app/<dir>/concerns/<rest>.rb with no test
  #                     there also tries exact and split names at <dir>/<rest>.
  #                     A longer source keeps its file. A model keeps a split
  #                     file it already pairs with (#408). When none of these
  #                     finds a test, a source at packs/<pack>/app/ or
  #                     packs/<pack>/lib/ gets the same rules with the pack
  #                     folder as the root (#494).
  #   * test_given_as_source? — whether a positional argument is a test file
  #                     by these same names, given as a source by mistake
  #                     after `--test` (#293).
  #
  # Independently unit-testable: every method is pure in/out over the
  # filesystem, so the pairing contract is exercised with plain fixtures, no
  # Rails, no fork.
  module Pairing
    module_function

    # Expand each positional source: a directory -> its sorted **/*.rb files
    # (relative to project_root); a file -> its path relative to
    # project_root, so `./lib/x.rb` and an absolute path pair like `lib/x.rb`
    # (#104). A missing file, or one outside the root, stays as typed. A
    # missing path that holds a {TEST_GLOB_MARK} is a pattern (#644): the
    # folder source of its literal head, narrowed to the `.rb` files it
    # matches, sorted. No match gives no source. Flattened, deduped,
    # order-stable.
    # With `left_out:`, a directory or a pattern does not yield a file inside a test folder
    # below it ({test_folder_path?}, #554); `mutineer run` passes it, while
    # `migrate` and the `tests:` map do not, so they read folders as before.
    #
    # @param args [Array<String>] source paths, directories or patterns.
    # @param project_root [String] repository root for relative expansion.
    # @param left_out [Array<String>, nil] when given, receives each file a
    #   directory or a pattern left out, once, and no file that another argument kept.
    # @param tests [Array<String>] the explicit test list as the user gave it, where a folder is still a folder. With
    #   left_out, a test, spec or tests folder that one of its paths goes through is a test folder (#599).
    # @param globs [Hash{String => Integer}, nil] when given, receives for each pattern the number of distinct
    #   `.rb` files it matched, before any is left out.
    # @return [Array<String>] flattened, deduped source file list.
    def expand_sources(args, project_root:, left_out: nil, tests: [], globs: nil)
      root = FsPath.read(File.expand_path(project_root))
      # The root as typed and as its real path (macOS `/var` vs `/private/var`),
      # resolved once for every file below.
      roots = [root, ProjectPath.root_real(root)].uniq
      dropped = []
      typed_files = {}
      folders = test_list_folders(tests, root, roots)
      sources = Array(args).flat_map do |arg|
        arg = FsPath.read(arg)
        abs = File.expand_path(arg, root)
        if File.directory?(abs)
          # Escape metacharacters in the directory name so `component[1]` stays
          # literal (same rule as {directory_test_files}).
          listed = if (rel = root_relative(abs, roots))
                     fs_glob(File.join(glob_literal(rel), "**", "*.rb"), base: root)
                   else
                     fs_glob(File.join(glob_literal(abs), "**", "*.rb"))
                   end
          folder_sources(abs, listed, root, roots, tests, folders, left_out && dropped)
        elsif !File.exist?(abs) && arg.match?(TEST_GLOB_MARK)
          found = source_pattern_files(arg, root).reject { |_, listed| listed.empty? }
          globs[arg] = found.values.flatten.uniq.size if globs
          found.flat_map do |head, listed|
            folder_sources(head, listed, root, roots, tests, folders, left_out && dropped)
          end
        else
          # `..` resolves as text, as FileSwap and the daemon already read it.
          path = (existing_relative(abs, roots) if File.exist?(abs)) || arg
          typed_files[path] = abs
          [path]
        end
      end.map { |path| FsPath.read(path) }.uniq
      # A second argument can keep a file that the first one left out.
      if dropped.any? { |path| File.absolute_path?(path) }
        # The same outside file can be listed by an absolute folder and
        # kept by a relative argument or through a symlink.
        identity = ->(path) { ProjectPath.absolute(typed_files.fetch(path) { File.absolute_path(path, root) }, root) }
        kept = sources.to_set(&identity)
        left_out.concat(dropped.uniq(&identity).reject { |path| kept.include?(identity.call(path)) })
      else
        left_out&.concat(dropped.uniq - sources)
      end
      sources
    end

    # The sources among the files listed for one folder, sorted by bytes. With
    # `dropped`, a file in a test folder below that folder goes there instead
    # ({test_folder_path?}).
    #
    # @api private
    # @param abs [String] absolute path of the typed folder, or of the literal head of a pattern.
    # @param listed [Array<String>] files found under it, absolute or relative to `root`.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the root as typed and as its real path.
    # @param tests [Array<String>] the test list as the user gave it.
    # @param folders [Set<String>] the test folders that list names inside the project.
    # @param dropped [Array<String>, nil] receives each file left out; nil applies no rule.
    # @return [Array<String>] root-relative paths, or absolute paths outside the root.
    def folder_sources(abs, listed, root, roots, tests, folders, dropped)
      # A folder outside the project sets its own boundary for both rules.
      # The test arguments themselves are still relative to the project.
      if dropped
        real = File.realpath(abs)
        below = existing_relative(abs, roots) || root_relative(real, roots)
        below ||= "" if roots.include?(abs) || roots.include?(real)
        unless below
          external_roots = [abs, real].uniq
          external_folders = test_list_folders(tests, root, external_roots)
          # The typed folder can be `../gem/lib` or sit inside one.
          in_code = Pathname(abs).relative_path_from(root).each_filename.to_a.intersect?(%w[app lib])
        end
      end
      listed.sort_by(&:b).filter_map do |f|
        full = File.absolute_path?(f) ? f : File.expand_path(f, root)
        path = existing_relative(full, roots) || full
        next path unless dropped

        skip = if below
                 test_folder_path?(path, root, below: below, test_folders: folders)
               else
                 test_folder_path?(root_relative(full, external_roots), abs,
                                   test_folders: external_folders, in_code: in_code)
               end
        next path unless skip

        dropped << path
        nil
      end
    end

    # The `.rb` files a source pattern matches (#644), by the folder that is
    # their boundary in {folder_sources}. That is the literal head of the
    # pattern, or the head of a brace part that lies outside it, as in
    # `{lib,../gem}/**/*.rb`. A matched directory gives its `**/*.rb` files.
    #
    # @api private
    # @param pattern [String] glob as typed.
    # @param root [String] expanded project root.
    # @return [Hash{String => Array<String>}] absolute head folder to its distinct absolute file paths.
    def source_pattern_files(pattern, root)
      head, = split_source_pattern(pattern, root)
      brace_alternatives(pattern).each_with_object({}) do |alternative, found|
        dir, rest = split_source_pattern(alternative, root)
        # The head is part of the glob, not `base:`. `Dir.glob("**/", base: dir)` also returns "/", the whole disk.
        files = fs_glob(File.join(glob_literal(dir), rest)).flat_map do |match|
          full = File.absolute_path(match, dir)
          next [full] unless File.directory?(full)

          fs_glob("**/*.rb", base: full).map { |file| File.join(full, file) }
        end
        files.select! { |file| file.end_with?(".rb") && File.file?(file) }
        below = dir == head || FsPath.bytes_start_with?(dir, "#{head.chomp('/')}/")
        (found[below ? head : dir] ||= []).concat(files).uniq!
      end
    end

    # A source pattern as its literal head folder and the rest. The last part
    # is never in the head, so `lib/a.rb` from `lib/{a,b}.rb` has the head
    # `lib`. `~`, `..` and a backslash escape in the head resolve.
    #
    # @api private
    # @param pattern [String] glob as typed, or one part of its braces.
    # @param root [String] expanded project root.
    # @return [Array(String, String)] the absolute head folder, and the glob below it.
    def split_source_pattern(pattern, root)
      parts = pattern.split("/", -1)
      head = parts[0...-1].take_while { |part| !part.match?(TEST_GLOB_MARK) }
      # The empty last part keeps `/` for a pattern such as `/*.rb`.
      [File.expand_path(File.join(*head, "").gsub(/\\(.)/, '\1'), root), parts.drop(head.size).join("/")]
    end

    # Folder names that mark a test folder when a `--test` path goes through
    # one. `tests` is here and not in the #554 rule, because here the user's
    # own list is the evidence, not the folder name alone (#599).
    TEST_FOLDER_NAMES = %w[test spec tests].freeze

    # The folders named `test`, `spec` or `tests` that a path of the test
    # list goes through, or that are such a path (#599). The list is the
    # user's own word that such a folder holds tests, so {test_folder_path?}
    # takes it wherever the folder is within the source boundary.
    #
    # @param tests [Array<String>] the test list as the user gave it: files, folders or globs.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] project or external source boundary, as typed and resolved.
    # @return [Set<String>] folder paths relative to that boundary.
    def test_list_folders(tests, root, roots)
      Array(tests).each_with_object(Set.new) do |test, folders|
        test = FsPath.read(test)
        abs = File.expand_path(test, root)
        # A wildcard may match the external folder itself. Expand from the
        # original base, then keep the matches under the source boundary.
        pattern = root == roots.first ? root_relative(abs, roots) : test
        if File.exist?(abs) || !pattern&.match?(TEST_GLOB_MARK)
          add_path_test_folders(abs, roots, folders)
        elsif File.absolute_path?(pattern)
          add_glob_test_folders(pattern.delete_prefix("/"), "/", roots, folders)
        else
          add_glob_test_folders(pattern, root, roots, folders)
        end
      end
    end

    # Adds the `test`, `spec` and `tests` folders that one path goes through,
    # or is (#599). A missing path names its folders as typed: the CLI reports
    # it later as "no such file".
    #
    # @param abs [String] expanded absolute path.
    # @param roots [Array<String>] the root as typed and as its real path.
    # @param folders [Set<String>] folder paths relative to `roots`, added to.
    # @return [void]
    def add_path_test_folders(abs, roots, folders)
      exists = File.exist?(abs)
      rel = (existing_relative(abs, roots) if exists) || root_relative(abs, roots)
      # A symlinked path names the folder it points at too, as the test-list
      # file comparison in the CLI reads real paths.
      real = (root_relative(File.realpath(abs), roots) if exists)
      [rel, real].compact.uniq.each do |path|
        segments = path.split("/")
        # A file's own name is not a folder.
        segments.pop unless File.directory?(abs)
        segments.each_index do |i|
          folders << segments[0..i].join("/") if TEST_FOLDER_NAMES.include?(segments[i])
        end
      end
    end

    # Adds the folders one glob names (#599). The folders of its literal head
    # (`tests/` in `tests/**/*_test.rb`) count as a path does. A later folder
    # counts when the glob spells its name (`tests`, `{test,tests}` or `[t]ests`; not a segment with `*` or `?`)
    # and a file of the glob sits in it, so `**/test/**` names no empty product
    # folder and `**/*_test.rb` names none.
    #
    # @param pattern [String] the project-relative glob.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the root as typed and as its real path.
    # @param folders [Set<String>] folder paths relative to `roots`, added to.
    # @return [void]
    def add_glob_test_folders(pattern, root, roots, folders)
      parts = pattern.split("/")
      head = parts.take_while { |part| !part.match?(TEST_GLOB_MARK) }
      add_path_test_folders(File.absolute_path(File.join(root, *head)), roots, folders) unless head.empty?

      flags = File::FNM_PATHNAME | File::FNM_EXTGLOB
      # A brace can hold a slash, so read each alternative on its own, with its own files (#750).
      brace_alternatives(pattern).each do |alternative|
        segments = alternative.split("/")
        spelled = segments.each_index.select do |j|
          !segments[j].match?(/[*?]/) && TEST_FOLDER_NAMES.any? { |name| File.fnmatch?(segments[j], name, flags) }
        end
        next if spelled.empty?

        prefixes = spelled.map { |j| segments[0..j].join("/") }
        # Files only, as {expand_test} reads them: a matched subfolder adds no test.
        fs_glob(alternative, base: root).each do |file|
          next unless File.file?(File.join(root, file))

          dirs = file.split("/")[0...-1]
          dirs.each_index do |i|
            next unless TEST_FOLDER_NAMES.include?(dirs[i])

            folder = dirs[0..i].join("/")
            next unless prefixes.any? { |prefix| File.fnmatch?(prefix, folder, flags) }

            full = File.join(root, folder)
            relative = root_relative(File.absolute_path(full), roots)
            folders << relative if relative
            real = root_relative(File.realpath(full), roots)
            folders << real if real
          end
        end
      end
    end

    # The patterns one glob stands for, each without a brace, innermost brace
    # first: `{a,b/c}/x` gives `a/x` and `b/c/x`.
    #
    # @param pattern [String] the glob.
    # @return [Array<String>] the glob itself when it has no brace.
    def brace_alternatives(pattern)
      brace = pattern.match(/(?<!\\)\{([^{}]+)\}/)
      return [pattern] unless brace

      brace[1].split(/(?<!\\),/, -1).flat_map { |part| brace_alternatives(brace.pre_match + part + brace.post_match) }
    end

    # Characters that make a --test value or a source a glob when no path has that name.
    # An existing file is never read as a glob, so a name may contain these.
    TEST_GLOB_MARK = /[*?\[{]/

    # How one --test value is read. Blank is not a directory: File.expand_path
    # of "" is the project root, and that would select every test.
    #
    # @param value [String] one --test value, as typed.
    # @param project_root [String] repository root.
    # @return [Symbol] :blank, :directory, :file, :glob, or :plain.
    def classify_test_value(value, project_root:)
      return :blank if value.nil? || value.strip.empty?

      abs = File.expand_path(value, project_root)
      return :directory if File.directory?(abs)
      return :file if File.exist?(abs)
      return :glob if value.match?(TEST_GLOB_MARK)

      :plain
    end

    # One --test value, as paths. [] means a directory or glob matched nothing.
    # A file stays as typed. A missing plain path stays as typed, so the CLI
    # can still say "no such file". Paths from a directory or glob are sorted.
    # Inside the project they are root-relative. Outside it they are absolute.
    #
    # @param value [String] one --test value, as typed.
    # @param project_root [String] repository root.
    # @return [Array<String>] matching paths, or [value] when it is not expanded.
    def expand_test(value, project_root:)
      root = File.expand_path(project_root)
      roots = [root, ProjectPath.root_real(root)].uniq
      case classify_test_value(value, project_root: project_root)
      when :directory
        directory_test_files(File.expand_path(value, root), root, roots)
      when :glob
        glob_test_files(value, root, roots)
      else
        [value]
      end
    end

    # Expand every entry of a checked `test_map` into cleaned file lists.
    # Source patterns use Dir.glob then {expand_sources}, so a directory
    # match becomes its `.rb` files and `./lib/a.rb` / `lib//a.rb` clean to
    # the same path. Test patterns go through {expand_test}; a missing plain
    # path is dropped (no match). Overlapping patterns keep each file once,
    # sorted. Patterns with no file are listed under `:unmatched` with a
    # 1-based entry number and the key (`"sources"` or `"tests"`). Does not
    # print or exit; the CLI reports unmatched patterns (#382).
    #
    # @param test_map [Array<Hash{Symbol => Array<String>}>] checked map entries
    #   with `:sources` and `:tests` pattern lists.
    # @param project_root [String] repository root for relative expansion.
    # @return [Hash{Symbol => Array}] `:entries` is
    #   `[{sources: [...], tests: [...]}, ...]`; `:unmatched` is
    #   `[{entry: Integer, key: String, pattern: String}, ...]`.
    def resolve_test_map(test_map, project_root:)
      root = File.expand_path(project_root)
      roots = [root, ProjectPath.root_real(root)].uniq
      unmatched = []
      entries = Array(test_map).each_with_index.map do |entry, index|
        number = index + 1
        sources = expand_map_patterns(Array(entry[:sources]), number, "sources", unmatched) do |pattern|
          expand_map_source_pattern(pattern, root, roots)
        end
        tests = expand_map_patterns(Array(entry[:tests]), number, "tests", unmatched) do |pattern|
          expand_map_test_pattern(pattern, root, roots)
        end
        { sources: sources, tests: tests }
      end
      { entries: entries, unmatched: unmatched }
    end

    # Mapped test files for one source from a resolved map. Each entry whose
    # expanded sources include `source` contributes its tests, in entry order.
    # An unmatched source returns `[]`. Does not dedupe across entries; the
    # CLI unions the run's test list (#382).
    #
    # @param source [String] root-relative source path, as in the resolved map.
    # @param resolved [Hash{Symbol => Array}] result of {resolve_test_map}.
    # @return [Array<String>] mapped test paths in entry order.
    def mapped_tests_for(source, resolved)
      Array(resolved[:entries]).each_with_object([]) do |entry, out|
        out.concat(entry[:tests]) if entry[:sources].include?(source)
      end
    end

    # Characters Dir.glob reads as a pattern. A real directory name may
    # contain them. They are escaped so the name stays a literal prefix.
    GLOB_META = /([*?\[\]{}\\])/

    # A path used as a literal prefix in Dir.glob.
    #
    # @param path [String] directory path, relative or absolute.
    # @return [String] the same path with pattern characters escaped.
    def glob_literal(path)
      FsPath.read(path).gsub(GLOB_META) { "\\#{Regexp.last_match(1)}" }
    end

    # `Dir.glob` with each path read as UTF-8, or binary when it is not (#346).
    #
    # @param args [Array] arguments forwarded to {Dir.glob}.
    # @return [Array<String>]
    def fs_glob(*args, **kwargs)
      Dir.glob(*args, **kwargs).map { |path| FsPath.read(path) }
    end

    # `Dir.children` with each name read as UTF-8, or binary when it is not (#346).
    #
    # @param dir [String] directory to list.
    # @return [Array<String>]
    def fs_children(dir)
      Dir.children(dir).map { |path| FsPath.read(path) }
    end

    # Test files under a directory. The name rule is {TEST_NAME}. Dot entries
    # stay out, because Dir.glob skips them. The result is sorted.
    # The directory name is literal, even when it contains a pattern character.
    #
    # @param abs [String] absolute directory path.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [Array<String>] root-relative paths, or absolute paths outside the root.
    def directory_test_files(abs, root, roots)
      listed = if (rel = root_relative(abs, roots))
                 fs_glob(File.join(glob_literal(rel), "**", "*.rb"), base: root)
               else
                 fs_glob(File.join(glob_literal(abs), "**", "*.rb"))
               end
      listed.filter_map { |match| named_test_file(match, root, roots) }.sort_by(&:b)
    end

    # Files a glob matches from the project root. Directories are ignored.
    # There is no test-name filter. An absolute pattern ignores base.
    # Dir.glob keeps a leading "./"; the path is then made root-relative.
    #
    # @param pattern [String] glob as typed.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [Array<String>] sorted matching file paths.
    def glob_test_files(pattern, root, roots)
      listed = if File.absolute_path?(pattern)
                 fs_glob(pattern)
               else
                 fs_glob(pattern, base: root)
               end
      listed.filter_map { |match| glob_file(match, root, roots) }.sort_by(&:b)
    end

    # The directories a `--test` glob matches with no matched path beneath
    # them. {expand_test} drops directories, so the CLI warns about these
    # (#648). A recursive glob such as `test/**/*` also matches the files
    # inside, so its directories are not listed.
    #
    # @param pattern [String] glob as typed.
    # @param project_root [String] repository root for relative expansion.
    # @return [Array<String>] those directories, as Dir.glob gives them, sorted.
    def glob_directories(pattern, project_root:)
      root = File.expand_path(project_root)
      listed = File.absolute_path?(pattern) ? fs_glob(pattern) : fs_glob(pattern, base: root)
      dirs = listed.select { |match| File.directory?(File.expand_path(match, root)) }
      # Byte-wise: a UTF-8 and a non-UTF-8 name must not raise Encoding::CompatibilityError.
      dirs.reject { |dir| listed.any? { |match| match != dir && FsPath.bytes_start_with?(match, "#{dir.b.chomp('/')}/") } }
          .sort_by(&:b)
    end

    # A directory match whose basename is a test name, as a stored path.
    #
    # @param match [String] path from Dir.glob.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [String, nil] stored path, or nil when the match is not a test file.
    def named_test_file(match, root, roots)
      full = File.absolute_path?(match) ? match : File.expand_path(match, root)
      return unless File.file?(full)
      return unless File.basename(full).match?(TEST_NAME)

      existing_relative(full, roots) || full
    end

    # A glob match that is a file, as a stored path. Directories are dropped.
    #
    # @param match [String] path from Dir.glob.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [String, nil] stored path, or nil when the match is not a file.
    def glob_file(match, root, roots)
      full = File.absolute_path?(match) ? match : File.expand_path(match, root)
      return unless File.file?(full)

      existing_relative(full, roots) || full
    end

    # Expand each pattern for one map key. An empty expansion records the
    # pattern under `unmatched`. Results are deduped and sorted.
    #
    # @api private
    # @param patterns [Array<String>] source or test patterns from one entry.
    # @param number [Integer] 1-based entry index.
    # @param key [String] `"sources"` or `"tests"`.
    # @param unmatched [Array<Hash>] accumulator for patterns with no file.
    # @yieldparam pattern [String] one pattern to expand.
    # @yieldreturn [Array<String>] matching file paths.
    # @return [Array<String>] cleaned, deduped, sorted paths.
    def expand_map_patterns(patterns, number, key, unmatched)
      patterns.flat_map do |pattern|
        files = yield(pattern)
        unmatched << { entry: number, key: key, pattern: pattern } if files.empty?
        files
      end.uniq.sort_by(&:b)
    end

    # One map source pattern: Dir.glob then {expand_sources}, so a matched
    # directory becomes its `.rb` files and path spellings clean the same way.
    # Matches outside the project root are dropped (brace patterns like
    # `{..,app}/x.rb` can escape a text-only `..` check).
    #
    # @api private
    # @param pattern [String] relative source pattern.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [Array<String>] matching source paths, sorted.
    def expand_map_source_pattern(pattern, root, roots)
      # An existing file or directory is literal, even when its name holds a
      # glob character (same rule as {classify_test_value} for --test).
      abs = File.expand_path(pattern, root)
      listed = if File.exist?(abs)
                 [pattern]
               else
                 fs_glob(pattern, base: root)
               end
      return [] if listed.empty?

      expand_sources(listed, project_root: root).filter_map do |path|
        path_abs = File.expand_path(path, root)
        next unless File.exist?(path_abs)

        existing_relative(path_abs, roots)
      end.uniq.sort_by(&:b)
    end

    # One map test pattern. Directories (typed or matched by a glob) expand
    # with the {TEST_NAME} filter, matching a typed `--test` directory. Files
    # a glob matches stay unfiltered (including `test_helper.rb`), matching
    # `--test` globs. A missing plain path is not a match. Matches outside the
    # project root are dropped (#382 review).
    #
    # @api private
    # @param pattern [String] relative test pattern.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [Array<String>] matching test paths, sorted.
    def expand_map_test_pattern(pattern, root, roots)
      listed = case classify_test_value(pattern, project_root: root)
               when :directory
                 directory_test_files(File.expand_path(pattern, root), root, roots)
               when :glob
                 expand_map_test_glob(pattern, root, roots)
               else
                 # :file / :plain / :blank — same as {expand_test}, then root-filter.
                 expand_test(pattern, project_root: root)
               end
      listed.filter_map do |path|
        abs = File.expand_path(path, root)
        next unless File.file?(abs)

        existing_relative(abs, roots)
      end.uniq.sort_by(&:b)
    end

    # Glob matches for a map `tests:` pattern. A matched directory expands with
    # {directory_test_files}; a matched file is kept as-is (no name filter).
    # `--test` globs still drop directories; only the map expands them (#382).
    #
    # @api private
    # @param pattern [String] relative or absolute glob.
    # @param root [String] expanded project root.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [Array<String>] matching test paths (may include outside-root paths).
    def expand_map_test_glob(pattern, root, roots)
      matches = if File.absolute_path?(pattern)
                  fs_glob(pattern)
                else
                  fs_glob(pattern, base: root)
                end
      matches.flat_map do |match|
        full = File.absolute_path?(match) ? match : File.expand_path(match, root)
        if File.directory?(full)
          directory_test_files(full, root, roots)
        elsif File.file?(full)
          [existing_relative(full, roots) || full]
        else
          []
        end
      end
    end

    # An existing file's root-relative path, or nil outside the root. Tries the
    # path as given, then with its directory resolved, so a path typed through
    # a symlinked parent (or macOS `/var` under a `/private/var` root) matches.
    # The file's own name is kept, so a symlinked file is not renamed.
    #
    # @param abs [String] expanded absolute path of an existing file.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [String, nil] root-relative path, or nil outside the root.
    def existing_relative(abs, roots)
      root_relative(abs, roots) ||
        root_relative(File.join(File.realpath(File.dirname(abs)), File.basename(abs)), roots)
    end

    # `abs` relative to the first of `roots` it is under, or nil. Text only: a
    # symlinked source keeps its own name (realpath would rename it to its
    # target and pair the wrong test). `roots` holds the root's real path too,
    # so the macOS `/var` vs `/private/var` alias still matches.
    #
    # @param abs [String] expanded absolute path.
    # @param roots [Array<String>] the project root, expanded and real.
    # @return [String, nil] root-relative path, or nil outside the root.
    def root_relative(abs, roots)
      abs = FsPath.read(abs)
      roots.each do |r|
        r = FsPath.read(r)
        prefix = r.b
        prefix += "/".b unless prefix.end_with?("/".b)
        next unless FsPath.bytes_start_with?(abs, prefix)

        return FsPath.bytes_delete_prefix(abs, prefix)
      end
      nil
    end

    # The first test path {#infer_tests} would run for a source, or nil.
    # `prefer` is the resolved framework ("minitest" | "rspec"): its candidates
    # are tried first, the other framework's as fallback, so a minitest default
    # still finds a spec and vice-versa.
    #
    # @param source_rel [String] relative source path.
    # @param project_root [String] repository root for existence checks.
    # @param prefer [String] preferred framework name.
    # @return [String, nil] existing test path or nil.
    def infer_test(source_rel, project_root:, prefer: "minitest")
      infer_tests(source_rel, project_root: project_root, prefer: prefer).first
    end

    # Every test file convention pairs with a source. The first existing exact
    # candidate from {#candidates} stays first. Each `<basename>_*_test.rb` in
    # the mirrored test directory is added after it (#87). A spec that the exact
    # rules already found is left alone: split Minitest names do not join it
    # and do not replace it. When that list is empty, a concern tries the same
    # exact and split names at its namespace path (#408). The `concerns/` path
    # still wins when it has any test. A longer source, including a longer
    # concern, keeps a split file. A model keeps a split file it already pairs
    # with: this fallback does not take one away. When both find nothing, a
    # source at `packs/<pack path>/app/` or `packs/<pack path>/lib/` gets the
    # same rules with the pack folder as the root ({#pack_tests}, #494).
    #
    # @param source_rel [String] relative source path.
    # @param project_root [String] repository root for existence checks.
    # @param prefer [String] preferred framework name.
    # @return [Array<String>] existing test paths, exact candidate first.
    def infer_tests(source_rel, project_root:, prefer: "minitest")
      base, lib = logical_path(source_rel)
      root = File.expand_path(project_root)
      found = tests_at(base, lib, root, prefer)
      return found unless found.empty?

      ns = namespace_base(source_rel)
      found = namespace_tests(ns, root, prefer) if ns
      return found unless found.empty?

      pack_tests(source_rel, root, prefer)
    end

    # Whether a path below `root` is inside a test folder: a `test` or
    # `spec` folder that sits beside an `app` or `lib` folder, as in a project
    # root, a pack, an engine or a gem (#554). A `test` folder inside an `app`
    # or `lib` folder is a namespace, not a test folder
    # (`lib/rails/commands/test/` beside `lib/rails/commands/app/`). Folders at
    # or above `below` do not count, so a test folder the user typed keeps its files.
    #
    # @param rel [String] path of a file, relative to `root`.
    # @param root [String] expanded project root, or a typed folder outside it (#707).
    # @param below [String] folder the search starts under, relative to `root`.
    # @param test_folders [Enumerable<String>] folders, relative to `root`, that the test list marks as test folders (#599).
    # @param in_code [Boolean] `root` is an `app` or `lib` folder, or inside one.
    # @return [Boolean]
    def test_folder_path?(rel, root, below: "", test_folders: [], in_code: false)
      segments = rel.split("/")
      first = below.split("/").reject { |s| s.empty? || s == "." }.size
      (first...(segments.size - 1)).any? do |i|
        next true if test_folders.include?(segments[0..i].join("/"))

        !in_code && %w[test spec].include?(segments[i]) && !segments[0...i].intersect?(%w[app lib]) &&
          %w[app lib].any? { |dir| File.directory?(File.join(root, *segments[0...i], dir)) }
      end
    end

    # A source in a Packwerk pack: `packs/<pack path>/app/...` or
    # `packs/<pack path>/lib/...` (#494). The shortest pack path wins.
    PACK_SOURCE = %r{\A(packs/.+?)/((?:app|lib)/.+\.rb)\z}

    # Splits a pack source into its pack folder and its path inside the pack.
    # Path text only: no `packwerk.yml` or `packs.yml` is read. A path with a
    # `..` or `.` segment is not a pack source, so the pack root stays inside
    # the project.
    #
    # @param source_rel [String] relative source path.
    # @return [Array(String, String), nil] e.g. `["packs/catalog", "app/models/item.rb"]`, or nil.
    def pack_split(source_rel)
      # A `..` or `.` segment could move the pack root outside the project.
      return if source_rel.split("/").any? { |segment| segment == ".." || segment == "." }

      match = PACK_SOURCE.match(source_rel)
      match && [match[1], match[2]]
    end

    # The tests the rules of {#infer_tests} find for a pack source when its
    # pack folder is read as the project root, with the pack path put back in
    # front (#494). `[]` for a source outside `packs/`. The inner path starts
    # with `app/` or `lib/`, so the inner call never reaches this rule again.
    #
    # @param source_rel [String] relative source path.
    # @param root [String] expanded project root.
    # @param prefer [String] preferred framework name.
    # @return [Array<String>] project-relative test paths.
    def pack_tests(source_rel, root, prefer)
      pack, inner = pack_split(source_rel)
      return [] unless pack

      infer_tests(inner, project_root: File.join(root, pack), prefer: prefer).map { |test| File.join(pack, test) }
    end

    # Exact and split tests for one logical base. A spec stays the only file.
    #
    # @param base [String] logical source path without extension.
    # @param lib [Boolean] whether the source originated from lib/.
    # @param root [String] expanded project root.
    # @param prefer [String] preferred framework name.
    # @return [Array<String>] existing test paths, exact candidate first.
    def tests_at(base, lib, root, prefer)
      exact = candidates(base, lib, prefer).find { |rel| File.exist?(File.expand_path(rel, root)) }
      return [exact] if exact&.end_with?("_spec.rb")

      ([exact] + split_test_files(base, lib, root)).compact.uniq
    end

    # Namespace exact and split tests for a concern whose `concerns/` path
    # has none. A split is left out only when a longer concern has no test
    # of its own and therefore pairs with that split. A longer model is
    # already left out by {split_test_files}. A spec stays the only file.
    #
    # @param ns [String] namespace base from {namespace_base}.
    # @param root [String] expanded project root.
    # @param prefer [String] preferred framework name.
    # @return [Array<String>] existing test paths, exact candidate first.
    def namespace_tests(ns, root, prefer)
      found = tests_at(ns, false, root, prefer)
      return found if found.any? { |rel| rel.end_with?("_spec.rb") }

      name = File.basename(ns)
      found.reject do |rel|
        entry = File.basename(rel)
        split_entry?(entry, name) && claimed_by_longer_concern?(root, ns, entry)
      end
    end

    # Namespace mirror for a concern, or nil.
    # `app/<dir>/concerns/<rest>.rb` returns `<dir>/<rest>`.
    # `concerns` must sit directly under `app/<dir>`.
    #
    # @param source_rel [String] relative source path.
    # @return [String, nil] logical base without extension, or nil.
    def namespace_base(source_rel)
      match = source_rel.match(%r{\Aapp/([^/]+)/concerns/(.+)\.rb\z})
      return unless match

      "#{match[1]}/#{match[2]}"
    end

    # Strip the source root to a logical path (no ".rb") and flag lib/
    # sources. app/foo/bar.rb and lib/foo/bar.rb both -> "foo/bar"; anything
    # else -> the path minus ".rb" (still attempted). Namespaced subdirs are
    # preserved verbatim — structural, never constant resolution.
    #
    # @param source_rel [String] relative source path.
    # @return [Array(String, Boolean)] logical base path and whether it came from lib/.
    def logical_path(source_rel)
      no_ext = source_rel.sub(/\.rb\z/, "")
      if no_ext.start_with?("app/")
        [no_ext.sub(%r{\Aapp/}, ""), false]
      elsif no_ext.start_with?("lib/")
        [no_ext.sub(%r{\Alib/}, ""), true]
      else
        [no_ext, false]
      end
    end

    # Ordered candidate test paths: _test.rb, then Minitest's test_*.rb, then
    # _spec.rb. lib/ sources also get the test/lib/... and spec/lib/... layouts.
    #
    # @param base [String] logical source path without extension.
    # @param lib [Boolean] whether the source originated from lib/.
    # @param prefer [String] preferred framework name.
    # @return [Array<String>] candidate test paths in preferred order.
    def candidates(base, lib, prefer)
      minitest = ["test/#{base}_test.rb"]
      minitest << "test/lib/#{base}_test.rb" if lib
      unless File.basename(base) == "helper" # test/test_helper.rb is Minitest's support file, not a test
        prefixed = base.sub(%r{[^/]+\z}) { |name| "test_#{name}" }
        minitest << "test/#{prefixed}.rb"
        minitest << "test/lib/#{prefixed}.rb" if lib
      end
      rspec = ["spec/#{base}_spec.rb"]
      rspec << "spec/lib/#{base}_spec.rb" if lib
      prefer == "rspec" ? rspec + minitest : minitest + rspec
    end

    # Basenames that pair as tests in {candidates}: `*_test.rb`, `*_spec.rb`
    # and Minitest's `test_*.rb`, but not its `test_helper.rb` support file.
    TEST_NAME = /\A(?!test_helper\.rb\z)(?:.+_(?:test|spec)|test_.+)\.rb\z/

    # Whether the `run` guard rejects a positional argument as a test file
    # given as a source (#293). Segments are read from the path relative to
    # the root, so a `test/` folder above the project never counts. A
    # `*_test.rb` / `*_spec.rb` path is flagged when it has a `test/` or
    # `spec/` segment (the guard's original rule), or when it sits in the same
    # directory as a given test, which catches root-level tests. A
    # `test_*.rb` path is flagged only under the
    # project's top-level `test/` or `spec/`, or inside a test folder of
    # {test_folder_path?} (#554), because real sources use the prefix
    # (`lib/mutineer/test_runners.rb`, `lib/foo/test/test_app.rb`). That one
    # check reads the disk, and only for a path inside the root. A
    # source whose own test (`<stem>_test.rb`, `test_<stem>.rb`,
    # `<stem>_spec.rb`, or a split `<stem>_*_test.rb` not claimed by a longer
    # source on disk) sits beside it in the test set is not flagged. Paths
    # compare relative to the root, as in
    # {expand_sources} (the root's real path counts too, for macOS `/var` vs
    # `/private/var`), so `./a_test.rb` and `a_test.rb` match. No file content
    # is read; folders are checked to exist.
    #
    # @param path [String] positional argument as typed.
    # @param project_root [String] repository root for relative expansion.
    # @param tests [Array<String>] the explicit test files.
    # @return [Boolean] true when the argument looks like a misplaced test.
    def test_given_as_source?(path, project_root:, tests:)
      name = File.basename(path)
      return false unless name.match?(TEST_NAME)

      root = File.expand_path(project_root)
      roots = [root, ProjectPath.root_real(root)].uniq
      relative = lambda do |p|
        abs = File.expand_path(p, root)
        root_relative(abs, roots) || abs
      end
      rel = relative.call(path)
      # Outside the root, read segments from a relative path as typed
      # (`../test/b_test.rb`) and not from an absolute one, so a `test/`
      # folder above the root never counts.
      inside = root_relative(File.expand_path(path, root), roots)
      segments = inside || (path.start_with?(File::SEPARATOR) ? "" : path)
      unless name.match?(/_(test|spec)\.rb\z/)
        return segments.match?(%r{\A(test|spec)/}) || (!inside.nil? && test_folder_path?(inside, root))
      end
      return true if segments.match?(%r{(\A|/)(test|spec)/})

      dir = File.dirname(rel)
      beside = Array(tests).map(&relative)
                           .select { |t| File.dirname(t) == dir }
                           .map { |t| File.basename(t) }
      stem = File.basename(name, ".rb")
      own = ["test_#{stem}.rb", "#{stem}_spec.rb"]
      base = rel.delete_suffix(".rb")
      return false if beside.any? do |t|
        own.include?(t) || (longer_owns_entry?(t, stem) && !claimed_by_longer_source?(root, base, t))
      end

      beside.any?
    end

    # `<basename>_*_test.rb` files in each mirrored test directory (#87). The
    # exact `<basename>_test.rb` name is not included. `lib/` sources also look
    # under `test/lib/`. Names are matched as text, not as a glob, so a basename
    # that contains `*` stays literal. `test/` comes before `test/lib/`, and
    # each directory is sorted.
    #
    # @param base [String] logical source path without extension.
    # @param lib [Boolean] whether the source originated from lib/.
    # @param root [String] expanded project root.
    # @return [Array<String>] relative split-test paths.
    def split_test_files(base, lib, root)
      name = File.basename(base)
      dirs = [mirror_dir("test", base)]
      dirs << mirror_dir("test/lib", base) if lib
      dirs.flat_map { |dir| split_tests_in(root, dir, name, base) }
    end

    # Relative test directory for a logical source path. A source with no
    # subdirectory (`calc`) maps to `prefix` itself, not `prefix/.`.
    #
    # @param prefix [String] `test` or `test/lib`.
    # @param base [String] logical source path without extension.
    # @return [String] relative directory.
    def mirror_dir(prefix, base)
      dir = File.dirname(base)
      dir == "." ? prefix : File.join(prefix, dir)
    end

    # Split test files directly inside `dir_rel` (not in subdirectories).
    #
    # @param root [String] expanded project root.
    # @param dir_rel [String] relative directory.
    # @param name [String] source basename without extension.
    # @param base [String] logical source path without extension.
    # @return [Array<String>] sorted relative paths.
    def split_tests_in(root, dir_rel, name, base)
      root_abs = File.expand_path(root)
      dir_abs = File.expand_path(dir_rel, root_abs)
      return [] unless inside_project?(dir_abs, root_abs)
      return [] unless File.directory?(dir_abs)

      fs_children(dir_abs).filter_map do |entry|
        next unless split_entry?(entry, name)
        next unless File.file?(dir_abs.b + "/".b + entry.b)
        next if claimed_by_longer_source?(root, base, entry, dir_rel)

        FsPath.read(dir_rel == "." ? entry.b : dir_rel.b + "/".b + entry.b)
        # Byte order: a UTF-8 name and a binary name can both hold bytes
        # above 127, and String#sort raises on that mix (#346).
      end.sort_by(&:b)
    end

    # True when `dir_abs` is the project root or a directory inside it.
    # A source path such as `../../evil.rb` must not list tests outside the project.
    #
    # @param dir_abs [String] expanded directory.
    # @param root_abs [String] expanded project root.
    # @return [Boolean]
    def inside_project?(dir_abs, root_abs)
      dir_b = FsPath.read(dir_abs).b
      root_b = FsPath.read(root_abs).b
      return true if dir_b == root_b

      prefix = root_b == "/".b ? "/".b : root_b + "/".b
      FsPath.bytes_start_with?(dir_b, prefix)
    end

    # True when `entry` is `<name>_<piece>_test.rb` and not the exact
    # `<name>_test.rb` file.
    #
    # @param entry [String] test file basename.
    # @param name [String] source basename without extension.
    # @return [Boolean]
    def split_entry?(entry, name)
      entry = FsPath.read(entry)
      name = FsPath.read(name)
      return false unless entry.b.end_with?("_test.rb".b)

      needle = name.b + "_".b
      return false unless entry.b.start_with?(needle)

      rest = entry.b.byteslice(needle.bytesize..)
      suffix = "_test.rb".b
      !rest.nil? && rest.bytesize > suffix.bytesize && rest.end_with?(suffix)
    end

    # True when a longer source file on disk owns this split test. `user.rb`
    # does not take `user_session_test.rb` when `user_session.rb` exists in the
    # same directory, under `app/`, or under `lib/`. An intermediate file
    # counts: `bar_upsert.rb` owns `bar_upsert_guards_test.rb`, so `bar.rb`
    # does not.
    #
    # @param root [String] expanded project root.
    # @param base [String] logical source path without extension.
    # @param entry [String] test file basename.
    # @param scanned_dir [String, nil] relative test directory being scanned.
    #   When set, a longer source claims the file only if that source searches
    #   this directory. An `app/` source does not take a `test/lib/` file.
    # @return [Boolean]
    def claimed_by_longer_source?(root, base, entry, scanned_dir = nil)
      dir = File.dirname(base)
      longer_owner_stems(File.basename(base), entry).any? do |longer|
        longer_source_exists?(root, dir, longer, scanned_dir)
      end
    end

    # True when a longer concern pairs with this split name.
    # The file sits under `app/<dir>/concerns/`, a directory
    # {longer_source_exists?} does not search for a namespace base.
    # The longer concern claims the name only when its `concerns/` path has
    # no test, because only then does it look at the namespace path.
    # A model keeps a split file it already pairs with (#408).
    #
    # @param root [String] expanded project root.
    # @param ns_base [String] namespace base, such as `models/storage/totaled`.
    # @param entry [String] test file basename.
    # @return [Boolean]
    def claimed_by_longer_concern?(root, ns_base, entry)
      dir = namespace_concerns_dir(ns_base)
      return false unless dir

      longer_owner_stems(File.basename(ns_base), entry).any? do |longer|
        rel = File.join(dir, "#{longer}.rb")
        abs = File.expand_path(rel, root)
        # A source path with `..` must not make this look at a file outside the project.
        next false unless inside_project?(abs, root) && File.file?(abs)

        base, lib = logical_path(rel)
        tests_at(base, lib, root, "minitest").empty?
      end
    end

    # `app/<dir>/concerns/<rest-dir>` for a namespace base `<dir>/<rest>`.
    #
    # @param ns_base [String] namespace base from {namespace_base}.
    # @return [String, nil] relative concerns directory, or nil when the base
    #   has no rest path.
    def namespace_concerns_dir(ns_base)
      app_dir, rest = ns_base.split("/", 2)
      return unless app_dir && rest

      parent = File.dirname(rest)
      if parent == "."
        File.join("app", app_dir, "concerns")
      else
        File.join("app", app_dir, "concerns", parent)
      end
    end

    # Longer basenames that own `entry`, one per prefix of its pieces.
    # `user_session__test.rb` yields nothing for `user_session`.
    #
    # @param name [String] shorter source basename without extension.
    # @param entry [String] test file basename.
    # @return [Array<String>] owner basenames without extension.
    def longer_owner_stems(name, entry)
      # Bytes, so a non-UTF-8 name compares without raising (#346).
      name = name.b
      raw = entry.b
      suffix = "_test.rb".b
      stem = raw.end_with?(suffix) ? raw.byteslice(0, raw.bytesize - suffix.bytesize) : raw
      needle = name + "_".b
      return [] unless stem.start_with?(needle)

      rest = stem.byteslice(needle.bytesize..)
      return [] if rest.nil? || rest.empty?

      parts = rest.split("_".b, -1)
      (1..parts.length).filter_map do |i|
        longer = name + "_".b + parts.first(i).join("_".b)
        FsPath.read(longer) if longer_owns_entry?(entry, longer)
      end
    end

    # True when `entry` is the exact test, or a split test with a non-empty
    # piece, for `stem`. `user_session__test.rb` is neither for
    # `user_session`, so that source does not take it from `user.rb`.
    #
    # @param entry [String] test file basename.
    # @param stem [String] longer source basename without extension.
    # @return [Boolean]
    def longer_owns_entry?(entry, stem)
      entry.b == stem.b + "_test.rb".b || split_entry?(entry, stem)
    end

    # True when a longer source file exists beside this logical path.
    # The logical directory itself is checked, so `src/user_session.rb` owns
    # `test/src/user_session_test.rb`. `app/` and `lib/` are checked too, so an
    # `app/` source still yields the name to a `lib/` sibling and the reverse.
    #
    # @param root [String] expanded project root.
    # @param dir [String] logical directory, or `.` when the source has none.
    # @param stem [String] longer source basename without extension.
    # @param scanned_dir [String, nil] relative test directory being scanned.
    # @return [Boolean]
    def longer_source_exists?(root, dir, stem, scanned_dir = nil)
      file = stem.b + ".rb".b
      folders = [dir == "." ? nil : dir]
      %w[app lib].each { |prefix| folders << (dir == "." ? prefix : File.join(prefix, dir)) }
      folders.uniq.any? do |folder|
        rel = FsPath.read(folder ? folder.b + "/".b + file : file)
        next false unless File.file?(root.b + "/".b + rel.b)
        next false if scanned_dir && !source_searches_dir?(rel, scanned_dir)

        true
      end
    end

    # True when pairing this source looks in `scanned_dir`.
    #
    # @param source_rel [String] project-relative source path.
    # @param scanned_dir [String] relative test directory.
    # @return [Boolean]
    def source_searches_dir?(source_rel, scanned_dir)
      base, lib = logical_path(source_rel)
      dirs = [mirror_dir("test", base)]
      dirs << mirror_dir("test/lib", base) if lib
      dirs.include?(scanned_dir)
    end
  end
end
