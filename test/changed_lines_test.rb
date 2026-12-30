# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

class ChangedLinesTest < Minitest::Test
  CL = Mutineer::ChangedLines

  def test_parse_single_hunk_with_count
    diff = "@@ -1,0 +5,3 @@\n+a\n+b\n+c\n"
    assert_equal Set[5, 6, 7], CL.parse(diff)
  end

  # A failed per-file diff must warn, never silently mean "no changed lines" —
  # under --since that silence would drop every mutant for the file untraced.
  def test_git_diff_failure_warns_and_returns_empty
    Dir.mktmpdir do |not_a_repo|
      out = nil
      _stdout, err = capture_io do
        out = CL.git_diff("HEAD", File.join(not_a_repo, "f.rb"), not_a_repo)
      end
      assert_equal "", out
      assert_match(/git diff failed for .*f\.rb; its lines will not be mutated/, err)
    end
  end

  # A git that cannot start (not installed) warns too, and names the error.
  def test_git_diff_without_git_warns_and_returns_empty
    path = ENV["PATH"]
    ENV["PATH"] = ""
    out = nil
    _stdout, err = capture_io { out = CL.git_diff("HEAD", File.join(__dir__, "f.rb"), __dir__) }
    assert_equal "", out
    assert_match(/git diff failed for .*f\.rb \(Errno::ENOENT\); its lines will not be mutated/, err)
  ensure
    ENV["PATH"] = path
  end

  def test_parse_hunk_without_new_count_means_one_line
    diff = "@@ -10 +12 @@\n-old\n+new\n"
    assert_equal Set[12], CL.parse(diff)
  end

  def test_parse_pure_deletion_contributes_no_lines
    diff = "@@ -5,3 +4,0 @@\n-a\n-b\n-c\n"
    assert_equal Set.new, CL.parse(diff)
  end

  def test_parse_deletion_only_hunk_old_side_ignored
    diff = "@@ -7,2 +6 @@\n-gone\n+kept\n"
    assert_equal Set[6], CL.parse(diff)
  end

  def test_parse_multiple_hunks
    diff = <<~DIFF
      diff --git a/f.rb b/f.rb
      index 111..222 100644
      --- a/f.rb
      +++ b/f.rb
      @@ -1 +1 @@
      -x
      +x2
      @@ -10,0 +20,2 @@ def foo
      +new1
      +new2
      @@ -30,2 +40,0 @@
      -dead1
      -dead2
    DIFF
    assert_equal Set[1, 20, 21], CL.parse(diff)
  end

  def test_parse_empty_diff
    assert_equal Set.new, CL.parse("")
  end

  def test_parse_ignores_non_hunk_lines_that_look_similar
    diff = "+@@ not a hunk header\n@@ -1 +3,2 @@\n+a\n+b\n"
    assert_equal Set[3, 4], CL.parse(diff)
  end

  def test_for_maps_abs_path_to_changed_set_via_injected_runner
    root = "/proj"
    diffs = {
      "/proj/lib/a.rb" => "@@ -1 +1 @@\n+a\n",
      "/proj/lib/b.rb" => "@@ -1,0 +3,2 @@\n+b\n+c\n"
    }
    runner = ->(_ref, abs, _root) { diffs.fetch(abs, "") }

    result = CL.for(ref: "main", files: ["lib/a.rb", "lib/b.rb"], project_root: root, runner: runner)

    assert_equal Set[1], result["/proj/lib/a.rb"]
    assert_equal Set[3, 4], result["/proj/lib/b.rb"]
  end

  def test_for_file_absent_from_diff_is_empty_set
    runner = ->(_ref, _abs, _root) { "" }
    result = CL.for(ref: "main", files: ["lib/x.rb"], project_root: "/proj", runner: runner)
    assert_equal Set.new, result["/proj/lib/x.rb"]
  end

  # An untracked file has no git diff but every line is new. Read as "no changed
  # lines" it would leave --since with no mutants and a passing gate.
  def test_git_diff_untracked_file_marks_every_line_changed
    in_repo do |root|
      File.write(File.join(root, "new.rb"), "a\nb\nc\n")
      assert_equal Set[1, 2, 3], CL.parse(CL.git_diff("HEAD", File.join(root, "new.rb"), root))
    end
  end

  def test_git_diff_tracked_unchanged_file_has_no_changed_lines
    in_repo do |root|
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root))
    end
  end

  # A file that Git ignores, such as generated code in a directory run, is left
  # out on purpose. Another untracked file is new, so every line counts. The
  # skip warns, so it does not look like a file with no changes.
  def test_git_diff_skips_ignored_files_but_keeps_untracked_files
    in_repo do |root|
      File.write(File.join(root, ".gitignore"), "*.rb\n!new.rb\n")
      File.write(File.join(root, "generated.rb"), "a\nb\n")
      File.write(File.join(root, "new.rb"), "a\nb\n")
      map = nil
      _stdout, err = capture_io do
        map = CL.for(ref: "HEAD", files: %w[generated.rb new.rb], project_root: root)
      end
      assert_empty map.fetch(File.join(root, "generated.rb"))
      assert_equal Set[1, 2], map.fetch(File.join(root, "new.rb"))
      assert_match(/generated\.rb is ignored by Git; its lines will not be mutated/, err)
      refute_match(/new\.rb/, err)

      File.write(File.join(root, "old.rb"), "1\nchanged\n3\n")
      assert_equal Set[2], CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root))
    end
  end

  # `.git/info/exclude` is the local ignore file that is not committed.
  def test_git_diff_respects_repository_exclude_rules
    in_repo do |root|
      File.write(File.join(root, ".git/info/exclude"), "local.rb\n")
      File.write(File.join(root, "local.rb"), "a\n")
      diff = nil
      _stdout, err = capture_io { diff = CL.git_diff("HEAD", File.join(root, "local.rb"), root) }
      assert_empty CL.parse(diff)
      assert_match(/local\.rb is ignored by Git/, err)
    end
  end

  # `git check-ignore` exits 128 for a path beyond a symlink, so it cannot say
  # whether Git ignores the file. The file is scored in full, as before.
  def test_git_diff_scores_an_untracked_file_beyond_a_symlink_in_full
    in_repo do |root|
      Dir.mkdir(File.join(root, "real"))
      File.symlink("real", File.join(root, "link"))
      File.write(File.join(root, "real/new.rb"), "a\nb\n")
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", File.join(root, "link/new.rb"), root))
    end
  end

  def test_git_diff_tracked_modified_file_reports_only_changed_lines
    in_repo do |root|
      File.write(File.join(root, "old.rb"), "1\n2 changed\n3\n")
      assert_equal Set[2], CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root))
    end
  end

  # #303: with LANG unset the diff text is US-ASCII. A changed non-ASCII line
  # must not break the hunk parse.
  def test_git_diff_of_a_non_ascii_line_parses_under_an_ascii_locale
    in_repo do |root|
      File.write(File.join(root, "old.rb"), "1\n2 caf\u00e9\n3\n")
      lines = with_ascii_default_external { CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root)) }
      assert_equal Set[2], lines
    end
  end

  # The ref still has the path, so git prints only a deletion hunk for the new file.
  def test_git_diff_rewritten_after_deletion_marks_every_line_changed
    in_repo do |root|
      git(root, "rm", "-q", "old.rb")
      git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "drop")
      File.write(File.join(root, "old.rb"), "x\ny\nz\n")
      assert_equal Set[1, 2, 3], CL.parse(CL.git_diff("HEAD~1", File.join(root, "old.rb"), root))
    end
  end

  def test_git_diff_bracket_in_name_is_not_a_glob
    in_repo do |root|
      File.write(File.join(root, "file1.rb"), "a\n")
      git(root, "add", "file1.rb")
      File.write(File.join(root, "file[1].rb"), "a\nb\n")
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", File.join(root, "file[1].rb"), root))
    end
  end

  def test_git_diff_empty_untracked_file_has_no_changed_lines
    in_repo do |root|
      File.write(File.join(root, "empty.rb"), "")
      assert_equal "", CL.git_diff("HEAD", File.join(root, "empty.rb"), root)
    end
  end

  def test_git_diff_unreadable_untracked_file_warns_about_the_read
    in_repo do |root|
      dir = File.join(root, "dir.rb")
      Dir.mkdir(dir)
      result = nil
      _out, err = capture_io { result = CL.git_diff("HEAD", dir, root) }
      assert_equal "", result
      assert_match(/cannot read .*dir\.rb \(Errno::EISDIR\)/, err)
    end
  end

  # A git setting that changes the text of `git diff` must not change the lines
  # read from it. With no hunk header, --since would drop every mutant and pass
  # the gate.
  def test_git_diff_reads_the_changed_lines_under_git_settings_that_change_the_diff_text
    {
      "color.diff" => ["config", "color.diff", "always"],
      "color.ui" => ["config", "color.ui", "always"],
      "diff.external" => ["config", "diff.external", "true"],
      "diff.orderFile" => ["config", "diff.orderFile", "no-such-file"],
      "textconv" => ["config", "diff.one.textconv", "echo same"],
      "binary attribute" => nil
    }.each do |name, setting|
      in_repo do |root|
        git(root, *setting) if setting
        attributes = { "textconv" => "*.rb diff=one\n", "binary attribute" => "*.rb -diff\n" }[name]
        File.write(File.join(root, ".git/info/attributes"), attributes) if attributes
        File.write(File.join(root, "old.rb"), "1\n2 changed\n3\n")

        assert_equal Set[2], CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root)), name
      end
    end
  end

  def test_git_diff_reads_the_changed_lines_under_git_diff_environment_variables
    { "GIT_EXTERNAL_DIFF" => "true", "GIT_DIFF_OPTS" => "--unified=3" }.each do |name, value|
      in_repo do |root|
        File.write(File.join(root, "old.rb"), "1\n2 changed\n3\n")
        with_env(name => value) do
          assert_equal Set[2], CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root)), name
        end
      end
    end
  end

  # Joined hunks would count the unchanged lines between two edits as changed.
  def test_git_diff_keeps_hunks_apart_under_diff_inter_hunk_context
    in_repo do |root|
      git(root, "config", "diff.interHunkContext", "5")
      File.write(File.join(root, "old.rb"), "1 changed\n2\n3 changed\n")

      assert_equal Set[1, 3], CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), root))
    end
  end

  # Each of these moves the hunks: the same edit gives other changed lines.
  def test_git_diff_gives_the_same_lines_under_settings_that_match_other_lines
    # A method moved below another one, and a copy of a block added above it.
    old = "def a\n  1\nend\n\ndef b\n  2\nend\n\ndef c\n  3\nend\n"
    new = "def b\n  2\nend\n\ndef n\n  1\nend\n\ndef a\n  1\nend\n\ndef c\n  3\nend\n"
    lines = lambda do |*setting|
      in_repo do |root|
        file = File.join(root, "old.rb")
        File.write(file, old)
        commit_all(root)
        git(root, "config", *setting) unless setting.empty?
        File.write(file, new)
        CL.parse(CL.git_diff("HEAD", file, root))
      end
    end
    default = lines.call
    refute_empty default
    [%w[diff.algorithm patience], %w[diff.algorithm histogram], %w[diff.indentHeuristic false]].each do |setting|
      assert_equal default, lines.call(*setting), setting.join("=")
    end
  end

  # `diff.relative` drops every path outside the folder git runs in.
  def test_git_diff_reads_a_file_outside_the_project_root_under_diff_relative
    in_repo do |root|
      git(root, "config", "diff.relative", "true")
      Dir.mkdir(File.join(root, "app"))
      File.write(File.join(root, "old.rb"), "1\n2 changed\n3\n")

      assert_equal Set[2], CL.parse(CL.git_diff("HEAD", File.join(root, "old.rb"), File.join(root, "app")))
    end
  end

  # git records a symlink as its target path, so a diff of the link says nothing
  # about the code. A changed line in the target once left --since with no mutant.
  def test_git_diff_of_a_tracked_symlink_reports_the_changed_lines_of_its_target
    in_repo do |root|
      link = symlinked(root)
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", link, root))

      File.write(File.join(root, "old.rb"), "1\n2 changed\n3\n")
      map = CL.for(ref: "HEAD", files: ["app/x.rb"], project_root: root)
      assert_equal({ link => Set[2] }, map)
    end
  end

  # A link that now names another file runs other code at this path.
  def test_git_diff_of_a_retargeted_symlink_marks_every_line_changed
    in_repo do |root|
      link = symlinked(root)
      File.write(File.join(root, "other.rb"), "a\nb\n")
      commit_all(root)
      File.delete(link)
      File.symlink("../other.rb", link)

      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", link, root))
    end
  end

  # The first link still names the second one, so only the second has a diff.
  def test_git_diff_of_a_link_to_a_retargeted_link_marks_every_line_changed
    in_repo do |root|
      link = symlinked(root)
      File.write(File.join(root, "other.rb"), "a\nb\n")
      first = File.join(root, "first.rb")
      File.symlink("app/x.rb", first)
      commit_all(root)
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", first, root))

      File.delete(link)
      File.symlink("../other.rb", link)
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", first, root))
    end
  end

  # An absolute target starts again at the root, so a retargeted link on that
  # path counts. Read as a relative target, the walk would miss that link.
  def test_git_diff_of_an_absolute_link_through_a_retargeted_link_marks_every_line_changed
    in_repo do |root|
      root = File.realpath(root)
      %w[v1 v2].each do |dir|
        FileUtils.mkdir_p(File.join(root, dir))
        File.write(File.join(root, dir, "x.rb"), "a\nb\n")
      end
      current = File.join(root, "current")
      File.symlink("v1", current)
      link = File.join(root, "link.rb")
      File.symlink(File.join(current, "x.rb"), link)
      commit_all(root)
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", link, root))

      File.delete(current)
      File.symlink("v2", current)
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", link, root))
    end
  end

  # The system resolves `..` after it follows a folder link, and reads `~` as a
  # name. Text rules name another file, whose diff is empty, so the gate passes.
  def test_git_diff_resolves_a_link_target_as_the_system_does
    { "dirlink/../file.rb" => "deep/file.rb", "~/file.rb" => "~/file.rb", "~nouser.rb" => "~nouser.rb" }.each do |target, real|
      in_repo do |root|
        FileUtils.mkdir_p([File.join(root, "deep/inner"), File.join(root, "~")])
        File.symlink("deep/inner", File.join(root, "dirlink"))
        File.write(File.join(root, "file.rb"), "a\nb\n") # what text rules give for the first target
        File.write(File.join(root, real), "1\n2\n3\n")
        link = File.join(root, "link.rb")
        File.symlink(target, link)
        commit_all(root)
        assert_equal Set.new, CL.parse(CL.git_diff("HEAD", link, root)), target

        File.write(File.join(root, real), "1\n2 changed\n3\n")
        assert_equal Set[2], CL.parse(CL.git_diff("HEAD", link, root)), target
      end
    end
  end

  # `x.rb -> current/x.rb`: the file link and both files stay the same.
  def test_git_diff_of_a_link_through_a_retargeted_folder_link_marks_every_line_changed
    in_repo do |root|
      %w[v1 v2].each do |dir|
        Dir.mkdir(File.join(root, dir))
        File.write(File.join(root, dir, "x.rb"), "#{dir}\n2\n")
      end
      current = File.join(root, "current")
      File.symlink("v1", current)
      link = File.join(root, "x.rb")
      File.symlink("current/x.rb", link)
      commit_all(root)
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", link, root))

      File.delete(current)
      File.symlink("v2", current)
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", link, root))
    end
  end

  # `current` was a tracked folder, so the index still lists the files in it.
  # A source below it is named with no link of its own, and git shows it as deleted.
  def test_git_diff_through_a_folder_replaced_by_a_link_marks_every_line_changed
    %w[x.rb current/x.rb].each do |source|
      in_repo do |root|
        linked_through_current(root)
        assert_equal Set.new, CL.parse(CL.git_diff("HEAD", File.join(root, source), root)), source

        FileUtils.rm_r(File.join(root, "current"))
        File.symlink("v2", File.join(root, "current"))
        assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", File.join(root, source), root)), source
      end
    end
  end

  # Without the top folder nothing shows that a link is the old one.
  def test_a_link_counts_as_changed_when_git_does_not_name_the_top_folder
    in_repo { |root| assert CL.changed_link?("HEAD", symlinked(root), "") }
  end

  # macOS keeps the accent of this folder name as its own character, and git
  # reports the folder with the joined form, so the two names differ in bytes.
  def test_git_diff_of_a_retargeted_link_in_a_folder_with_a_decomposed_name_marks_every_line_changed
    in_repo do |outer|
      root = File.join(outer, "cafe\u0301")
      Dir.mkdir(root)
      git(root, "init", "-q")
      linked_through_current(root)
      link = File.join(root, "x.rb")
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", link, root))

      File.delete(link)
      File.symlink("v2/x.rb", link)
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", link, root))
    end
  end

  # The project is a folder of the repository, and the link that changed is
  # outside the project and leads to it.
  def test_git_diff_of_a_link_through_a_retargeted_link_outside_the_project_marks_every_line_changed
    in_repo do |root|
      %w[legacy engine].each do |dir|
        FileUtils.mkdir_p(File.join(root, dir, "lib"))
        File.write(File.join(root, dir, "lib/x.rb"), "#{dir}\n2\n")
      end
      current = File.join(root, "current")
      File.symlink("legacy", current)
      engine = File.join(root, "engine")
      link = File.join(engine, "x.rb")
      File.symlink("../current/lib/x.rb", link)
      commit_all(root)
      assert_equal Set.new, CL.parse(CL.git_diff("HEAD", link, engine))

      File.delete(current)
      File.symlink("engine", current)
      assert_equal Set[1, 2], CL.parse(CL.git_diff("HEAD", link, engine))
    end
  end

  # A link that leads to the repository is not a link in it. git lists every
  # tracked file for it, so a change in any file once marked the source as new.
  def test_git_diff_of_a_symlink_ignores_a_link_that_leads_to_the_repository
    Dir.mktmpdir do |outside|
      in_repo do |root|
        symlinked(root)
        File.write(File.join(root, "other.rb"), "a\n")
        commit_all(root)
        File.write(File.join(root, "other.rb"), "b\n")
        door = File.join(outside, "door")
        File.symlink(root, door)
        [door, root, File.join(door, "app")].each do |project_root|
          assert_equal Set.new, CL.parse(CL.git_diff("HEAD", File.join(door, "app/x.rb"), project_root)), project_root
        end
      end
    end
  end

  # git has no old version of an untracked link, so all of the code is new.
  def test_git_diff_of_a_link_through_an_untracked_link_marks_every_line_changed
    in_repo do |root|
      File.symlink("second.rb", File.join(root, "link.rb"))
      commit_all(root)
      File.symlink("old.rb", File.join(root, "second.rb"))
      assert_equal Set[1, 2, 3], CL.parse(CL.git_diff("HEAD", File.join(root, "link.rb"), root))
    end
  end

  def test_git_diff_follows_a_link_with_a_non_ascii_name_under_an_ascii_locale
    in_repo do |root|
      File.write(File.join(root, "f\u00e9.rb"), "1\n2\n")
      link = File.join(root, "l\u00e9.rb")
      File.symlink("f\u00e9.rb", link)
      commit_all(root)
      File.write(File.join(root, "f\u00e9.rb"), "1\n2 changed\n")
      lines = with_ascii_default_external do
        CL.parse(CL.git_diff("HEAD", link.dup.force_encoding("US-ASCII"), root))
      end
      assert_equal Set[2], lines
    end
  end

  # No file to mutate, and no exception: a link to nothing, and a loop.
  def test_git_diff_of_a_dangling_or_looping_link_has_no_changed_lines
    in_repo do |root|
      File.symlink("gone.rb", File.join(root, "dangling.rb"))
      File.symlink("loop.rb", File.join(root, "loop.rb"))
      commit_all(root)
      %w[dangling.rb loop.rb].each do |name|
        assert_empty CL.parse(CL.git_diff("HEAD", File.join(root, name), root)), name
      end
    end
  end

  def test_git_diff_of_a_symlink_out_of_the_repository_warns
    Dir.mktmpdir do |outside|
      in_repo do |root|
        File.write(File.join(outside, "far.rb"), "a\n")
        link = File.join(root, "far.rb")
        File.symlink(File.join(outside, "far.rb"), link)
        commit_all(root)

        diff = nil
        _out, err = capture_io { diff = CL.git_diff("HEAD", link, root) }
        assert_empty CL.parse(diff)
        assert_match(/git diff failed for #{Regexp.escape(link)} \(a link\); its lines will not be mutated/, err)
      end
    end
  end

  private

  # A committed link `app/x.rb` to `../old.rb`.
  def symlinked(root)
    Dir.mkdir(File.join(root, "app"))
    link = File.join(root, "app/x.rb")
    File.symlink("../old.rb", link)
    commit_all(root)
    link
  end

  # A committed link `x.rb` to `current/x.rb`, with `current` and `v2` as folders.
  def linked_through_current(root)
    %w[current v2].each do |dir|
      Dir.mkdir(File.join(root, dir))
      File.write(File.join(root, dir, "x.rb"), "#{dir}\n2\n")
    end
    File.symlink("current/x.rb", File.join(root, "x.rb"))
    commit_all(root)
  end

  def commit_all(root)
    git(root, "add", "-A")
    git(root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "all")
  end

  def git(root, *args)
    assert system("git", "-C", root, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
  end

  def in_repo
    Dir.mktmpdir do |root|
      File.write(File.join(root, "old.rb"), "1\n2\n3\n")
      [%w[init -q], %w[add old.rb], %w[-c user.name=t -c user.email=t@t commit -qm base]].each do |args|
        assert system("git", "-C", root, *args, out: File::NULL, err: File::NULL), "git #{args.first}"
      end
      yield root
    end
  end
end
