# frozen_string_literal: true

require "set"
require "open3"
require_relative "fs_path"

module Mutineer
  # Maps each source file to the set of NEW-side line numbers changed since a
  # git ref.
  #
  # By parsing `git diff --unified=0`, this restricts mutations to only the
  # diff (issue #2): on a PR you care whether the changed code is tested, so
  # mutating just those lines is fast and actionable.
  #
  # git is an external tool, not a gem dependency — shelling out is fine. The
  # `parse` carries the logic; `git_diff` is injectable so it stays testable
  # without invoking git.
  module ChangedLines
    # Matches unified-diff hunks and captures the new-file start/count.
    HUNK = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/

    # `git diff` options that keep the user's settings out of the text {parse}
    # reads. Colour, an external diff tool, a textconv filter or a file marked
    # `-diff` each leave no `@@` line to read, so `--since` would see no change.
    # Joined hunks would count unchanged lines as changed. Another diff algorithm
    # matches other lines. `-O` stops a missing `diff.orderFile` from failing the diff.
    DIFF_OPTIONS = [*%w[--unified=0 --inter-hunk-context=0 --diff-algorithm=default --no-color --no-ext-diff
                        --no-textconv --text], "-O#{File::NULL}"].freeze

    module_function

    # Parses unified diff text into the set of NEW-side line numbers.
    #
    # With `--unified=0` each hunk's `+c,d` block is exactly the changed lines:
    # `c..c+d-1`. `d` absent means 1 line; `d == 0` is a pure deletion and
    # contributes nothing.
    #
    # @param diff_text [String] raw `git diff --unified=0` output.
    # @return [Set<Integer>] changed line numbers on the new side.
    def parse(diff_text)
      lines = Set.new
      diff_text.each_line do |row|
        m = HUNK.match(row) or next
        start = m[1].to_i
        count = m[2].nil? ? 1 : m[2].to_i
        next if count.zero?

        lines.merge(start...(start + count))
      end
      lines
    end

    # Builds a per-file map of changed new-side lines.
    #
    # @param ref [String] git ref to diff against.
    # @param files [Array<String>] source files to inspect.
    # @param project_root [String] repository root for `git -C`.
    # @param runner [#call] injectable diff producer.
    # @return [Hash<String, Set<Integer>>] absolute file path to changed lines.
    def for(ref:, files:, project_root:, runner: method(:git_diff))
      files.each_with_object({}) do |file, acc|
        abs = FsPath.expand(file, project_root)
        acc[abs] = parse(runner.call(ref, abs, project_root))
      end
    end

    # Returns the diff text that {parse} reads for one source file. That is
    # {path_diff} of the file, except when the index holds the file and a
    # symlink is on the way to it: git records a link as its target path, and
    # reads no path beyond one. Then the diff of the real file gives the lines.
    # When `ref` does not hold one of those links as it is now, every line is
    # new ({changed_link?}).
    #
    # @param ref [String] git ref to diff against.
    # @param abs_file [String] absolute path of the source file.
    # @param project_root [String] repository root for `git -C`.
    # @return [String] diff text, or `""` as {path_diff} returns it.
    def git_diff(ref, abs_file, project_root)
      links = File.exist?(abs_file) ? links_to(abs_file) : []
      return path_diff(ref, abs_file, project_root) if links.empty? || !indexed?(abs_file, project_root)

      top, = Open3.capture3("git", "-C", project_root, "rev-parse", "--show-toplevel", binmode: true)
      top = top.delete_suffix("\n")
      return new_file_diff(abs_file) if links.any? { |link| changed_link?(ref, link, top) }

      name = File.symlink?(abs_file) ? "#{abs_file} (a link)" : abs_file
      path_diff(ref, File.realpath(abs_file), project_root, name: name)
    end

    # The symlinks the system follows to open a file, each as a path with no
    # link in its folder part, because git reads no path beyond a symlink. Each
    # step works on a resolved folder, so `..` after a folder link and a name
    # that starts with `~` mean what they mean to the system.
    #
    # @param abs_file [String] absolute path of a file that exists, so its links do not loop.
    # @return [Array<String>] absolute link paths, in the order they are followed.
    def links_to(abs_file)
      links = []
      current = "/"
      parts = abs_file.b.split("/") # bytes: a non-ASCII name must not raise when `LANG` is unset
      until parts.empty?
        part = parts.shift
        next if part.empty? || part == "."

        path = part == ".." ? File.dirname(current) : File.join(current, part)
        unless File.symlink?(path)
          current = path
          next
        end

        links << path
        target = File.readlink(path).b
        current = "/" if target.start_with?("/")
        parts.unshift(*target.split("/"))
      end
      links
    end

    # Whether `ref` does not hold this link with the target it has now. That
    # is so for a link that is new, names another target, or took the place of
    # a file or a folder, and when git gives no answer: too many changed lines
    # are safe, too few can pass a gate. The index is not asked. A link outside
    # the repository (`/var` on macOS) has no history, so it does not count.
    #
    # @param ref [String] git ref to compare with.
    # @param link [String] absolute path of the link, as {links_to} gives it.
    # @param top [String] the repository's top folder, which can be above the project. Empty when git did not name it.
    # @return [Boolean]
    def changed_link?(ref, link, top)
      return true if top.empty?

      folder = File.realpath(File.dirname(link)) # the letter case on disk, as git records it
      parts = [File.basename(link)]
      # Compare folders, not names: macOS can spell one accented name in two ways.
      until File.identical?(folder, top)
        return false if folder == File.dirname(folder)

        parts.unshift(File.basename(folder))
        folder = File.dirname(folder)
      end
      path = parts.map(&:b).join("/")
      blob, = Open3.capture3("git", "-C", top, "hash-object", "--stdin", stdin_data: File.readlink(link), binmode: true)
      entry, = Open3.capture3("git", "--literal-pathspecs", "-C", top, "ls-tree", "-z", ref, "--", path, binmode: true)
      !entry.start_with?("120000 blob #{blob.chomp}\t") # 120000 is git's mode for a symlink
    end

    # Returns the stdout of `git -C <root> diff --unified=0 <ref> -- <file>`,
    # with {DIFF_OPTIONS}, git's defaults for `diff.relative` and
    # `diff.indentHeuristic`, and `GIT_DIFF_OPTS` unset, so
    # the user's git settings do not change the hunks.
    # A file that is not in the index has no usable diff, so `new_file_diff`
    # supplies one that marks every line new. That includes a file the ref still
    # has, deleted and then written again: git prints only a deletion hunk for it.
    # A Git-ignored file outside the index contributes no changed lines, with a
    # warning, so the skip does not look like a file with no changes.
    # Paths are literal, so a name such as `file[1].rb` is not read as a glob.
    #
    # A failure is warned, never silent: an empty result means "no changed
    # lines", which under `--since` removes every mutant for the file — a green
    # gate must not be manufactured by a broken diff without a trace.
    #
    # @param ref [String] git ref to diff against.
    # @param abs_file [String] absolute path of the file being diffed.
    # @param project_root [String] repository root for `git -C`.
    # @param name [String] how a warning names the file.
    # @return [String] diff text, or `""` on failure (after a stderr warning).
    def path_diff(ref, abs_file, project_root, name: abs_file)
      out, _err, status = Open3.capture3(
        { "GIT_DIFF_OPTS" => nil }, # it overrides --unified
        "git", "--literal-pathspecs", "-C", project_root, "-c", "diff.relative=false",
        "-c", "diff.indentHeuristic=true", "diff", *DIFF_OPTIONS, ref, "--", abs_file,
        binmode: true # the hunk regex must not trip on a changed line's non-ASCII bytes
      )
      if status.success?
        return out if indexed?(abs_file, project_root)
        return new_file_diff(abs_file) unless ignored?(abs_file, project_root)

        warn "[mutineer] #{name} is ignored by Git; its lines will not be mutated (--since)"
        return ""
      end

      warn "[mutineer] git diff failed for #{name}; its lines will not be mutated (--since)"
      ""
    rescue StandardError => e
      warn "[mutineer] git diff failed for #{name} (#{e.class}); its lines will not be mutated (--since)"
      ""
    end

    # Tells whether the index holds the file. Only then is git's own diff the
    # truth; the diff text cannot tell, because a mode-only diff must stay empty.
    #
    # @param abs_file [String] absolute path of the file being diffed.
    # @param project_root [String] repository root for `git -C`.
    # @return [Boolean] true when the index holds the file.
    def indexed?(abs_file, project_root)
      _out, _err, known = Open3.capture3(
        "git", "--literal-pathspecs", "-C", project_root, "ls-files", "--error-unmatch", "--", abs_file
      )
      known.success?
    end

    # Tells whether Git ignores the file (`.gitignore`, `.git/info/exclude` or
    # the global excludes file).
    #
    # @param abs_file [String] absolute path of the file.
    # @param project_root [String] repository root for `git -C`.
    # @return [Boolean] true when Git ignores the file. False when Git cannot
    #   tell, such as for a path beyond a symlink or inside a submodule (exit
    #   128): that file is scored in full, as a file Git does not ignore is.
    def ignored?(abs_file, project_root)
      _out, _err, status = Open3.capture3(
        "git", "-C", project_root, "check-ignore", "--quiet", "--", abs_file
      )
      status.success?
    end

    # Returns a diff that marks a file as entirely new. It returns `""` when
    # the file is empty or cannot be read (after a warning). A file outside the
    # index has every line new; read as "unchanged", `--since` would score
    # nothing and a positive threshold would still exit 0.
    #
    # @param abs_file [String] absolute path of the file being diffed.
    # @return [String] a one-hunk diff header, or `""`.
    def new_file_diff(abs_file)
      count = File.foreach(abs_file).count
      count.zero? ? "" : "@@ -0,0 +1,#{count} @@\n"
    rescue SystemCallError => e
      warn "[mutineer] cannot read #{abs_file} (#{e.class}); its lines will not be mutated (--since)"
      ""
    end
  end
end
