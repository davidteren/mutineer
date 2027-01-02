# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "fileutils"

# Pure path-logic contract for #11 source->test pairing: no Rails, no process,
# no fork. A plain fixture tree under a tmp dir exercises expansion + inference.
class PairingTest < Minitest::Test
  # Build a project tree from a list of relative paths (each touched as an empty
  # file), yield its root.
  def with_tree(*paths)
    Dir.mktmpdir("mutineer-pair") do |root|
      paths.each do |rel|
        abs = File.join(root, rel)
        FileUtils.mkdir_p(File.dirname(abs))
        FileUtils.touch(abs)
      end
      yield root
    end
  end

  def infer(source, root, prefer: "minitest")
    Mutineer::Pairing.infer_test(source, project_root: root, prefer: prefer)
  end

  def infer_tests(source, root, prefer: "minitest")
    Mutineer::Pairing.infer_tests(source, project_root: root, prefer: prefer)
  end

  def test_app_source_maps_to_test_under_test_dir
    with_tree("app/models/user.rb", "test/models/user_test.rb") do |root|
      assert_equal "test/models/user_test.rb", infer("app/models/user.rb", root)
    end
  end

  def test_lib_source_maps_to_test_dir
    with_tree("lib/billing/invoice.rb", "test/billing/invoice_test.rb") do |root|
      assert_equal "test/billing/invoice_test.rb", infer("lib/billing/invoice.rb", root)
    end
  end

  # lib/ sources also resolve under test/lib/... (the other Rails layout).
  def test_lib_source_resolves_under_test_lib
    with_tree("lib/billing/invoice.rb", "test/lib/billing/invoice_test.rb") do |root|
      assert_equal "test/lib/billing/invoice_test.rb", infer("lib/billing/invoice.rb", root)
    end
  end

  def test_source_maps_to_test_prefix_file
    with_tree("lib/foo/bar.rb", "test/foo/test_bar.rb") do |root|
      assert_equal "test/foo/test_bar.rb", infer("lib/foo/bar.rb", root)
    end
  end

  def test_lib_source_maps_to_test_prefix_file_under_test_lib
    with_tree("lib/foo/bar.rb", "test/lib/foo/test_bar.rb") do |root|
      assert_equal "test/lib/foo/test_bar.rb", infer("lib/foo/bar.rb", root)
    end
  end

  def test_helper_source_does_not_pair_with_test_helper
    with_tree("lib/helper.rb", "test/test_helper.rb") do |root|
      assert_nil infer("lib/helper.rb", root)
    end
  end

  def test_suffix_file_wins_over_prefix_file
    with_tree("lib/calc.rb", "test/calc_test.rb", "test/test_calc.rb") do |root|
      assert_equal "test/calc_test.rb", infer("lib/calc.rb", root)
    end
  end

  def test_rspec_preference
    with_tree("app/foo/bar.rb", "spec/foo/bar_spec.rb") do |root|
      assert_equal "spec/foo/bar_spec.rb", infer("app/foo/bar.rb", root, prefer: "rspec")
    end
  end

  # A minitest default still finds a spec when that's all that exists (fallback).
  def test_minitest_default_falls_back_to_spec
    with_tree("app/foo/bar.rb", "spec/foo/bar_spec.rb") do |root|
      assert_equal "spec/foo/bar_spec.rb", infer("app/foo/bar.rb", root)
    end
  end

  def test_namespaced_subdirs_preserved
    with_tree("app/services/billing/charge.rb", "test/services/billing/charge_test.rb") do |root|
      assert_equal "test/services/billing/charge_test.rb",
                   infer("app/services/billing/charge.rb", root)
    end
  end

  def test_no_test_on_disk_returns_nil
    with_tree("app/models/user.rb") do |root|
      assert_nil infer("app/models/user.rb", root)
    end
  end

  def test_expand_sources_globs_a_directory
    with_tree("app/a.rb", "app/sub/b.rb", "app/notruby.txt") do |root|
      got = Mutineer::Pairing.expand_sources(["app"], project_root: root)
      assert_equal ["app/a.rb", "app/sub/b.rb"], got
    end
  end

  def test_expand_sources_passes_files_through
    with_tree("app/a.rb") do |root|
      assert_equal ["app/a.rb"], Mutineer::Pairing.expand_sources(["app/a.rb"], project_root: root)
    end
  end

  # #104: equivalent spellings of one file name the same root-relative path,
  # so they pair with the same test and run once.
  def test_expand_sources_normalizes_equivalent_file_paths
    with_tree("lib/calc.rb", "test/calc_test.rb") do |root|
      spellings = ["lib/calc.rb", "./lib/calc.rb", File.join(root, "lib/calc.rb"), "lib/../lib/calc.rb"]
      spellings.each do |arg|
        assert_equal ["lib/calc.rb"], Mutineer::Pairing.expand_sources([arg], project_root: root), arg
      end
      assert_equal ["lib/calc.rb"], Mutineer::Pairing.expand_sources(spellings, project_root: root)
      assert_equal ["test/calc_test.rb"], infer_tests("lib/calc.rb", root)
    end
  end

  # Review of #104: a symlinked source keeps its own name, so it pairs with its
  # own test, and a directory run and a file argument agree on that name.
  def test_expand_sources_keeps_a_symlinked_source_name
    with_tree("lib/shared/calc.rb", "test/calc_test.rb") do |root|
      File.symlink(File.join(root, "lib/shared/calc.rb"), File.join(root, "lib/calc.rb"))
      got = Mutineer::Pairing.expand_sources(["lib", "./lib/calc.rb", File.join(File.realpath(root), "lib/calc.rb")],
                                             project_root: root)
      assert_equal ["lib/calc.rb", "lib/shared/calc.rb"], got
      assert_equal ["test/calc_test.rb"], infer_tests(got.first, root)
    end
  end

  # A directory typed through a symlinked parent agrees with the file argument.
  def test_expand_sources_resolves_a_symlinked_parent_for_dirs_and_files
    with_tree("real/proj/lib/calc.rb") do |dir|
      File.symlink(File.join(dir, "real"), File.join(dir, "link"))
      root = File.join(File.realpath(dir), "real/proj")
      typed = File.join(dir, "link/proj/lib")
      assert_equal ["lib/calc.rb"], Mutineer::Pairing.expand_sources([typed], project_root: root)
      assert_equal ["lib/calc.rb"], Mutineer::Pairing.expand_sources(["#{typed}/calc.rb"], project_root: root)
    end
  end

  # A missing file keeps the spelling the user typed, so the CLI's "no such
  # file" message names it as typed.
  def test_expand_sources_keeps_a_missing_file_as_typed
    with_tree("lib/calc.rb") do |root|
      assert_equal ["./lib/nope.rb"], Mutineer::Pairing.expand_sources(["./lib/nope.rb"], project_root: root)
    end
  end

  # A source outside the project is never remapped into it.
  def test_expand_sources_keeps_a_path_outside_the_root_as_typed
    with_tree("proj/lib/calc.rb", "other/x.rb") do |dir|
      root = File.join(dir, "proj")
      assert_equal ["../other/x.rb"], Mutineer::Pairing.expand_sources(["../other/x.rb"], project_root: root)
    end
  end

  def test_expand_sources_dedupes_and_mixes_dir_and_file
    with_tree("app/a.rb", "lib/x.rb") do |root|
      got = Mutineer::Pairing.expand_sources(["app", "app/a.rb", "lib/x.rb"], project_root: root)
      assert_equal ["app/a.rb", "lib/x.rb"], got
    end
  end

  # #380: one --test value becomes test paths. A file stays as typed.
  def test_expand_test_selects_a_directory_a_glob_or_a_file
    with_tree(
      "test/a_test.rb", "test/models/b_test.rb", "test/models/deep/c_test.rb",
      "test/test_d.rb", "test/test_helper.rb", "test/support/helper.rb",
      "test/.hidden/e_test.rb", "spec/x_spec.rb", "spec/spec_helper.rb"
    ) do |root|
      pair = Mutineer::Pairing
      dir = ["test/a_test.rb", "test/models/b_test.rb", "test/models/deep/c_test.rb", "test/test_d.rb"]
      assert_equal dir, pair.expand_test("test", project_root: root)
      assert_equal dir, pair.expand_test(File.join(root, "test"), project_root: root)
      assert_equal ["spec/x_spec.rb"], pair.expand_test("spec", project_root: root)
      assert_equal ["test/a_test.rb", "test/models/b_test.rb", "test/models/deep/c_test.rb"],
                   pair.expand_test("test/**/*_test.rb", project_root: root)
      assert_equal ["spec/x_spec.rb", "test/a_test.rb", "test/models/b_test.rb", "test/models/deep/c_test.rb"],
                   pair.expand_test("{test,spec}/**/*_{test,spec}.rb", project_root: root)
      assert_equal ["test/a_test.rb", "test/test_d.rb", "test/test_helper.rb"],
                   pair.expand_test("test/*.rb", project_root: root)
      assert_empty pair.expand_test("test/mod*", project_root: root)
      assert_equal ["./test/a_test.rb"], pair.expand_test("./test/a_test.rb", project_root: root)
      assert_equal ["test/a_test.rb"], pair.expand_test("./test/*_test.rb", project_root: root)
      assert_equal ["test/nope_test.rb"], pair.expand_test("test/nope_test.rb", project_root: root)
      assert_empty pair.expand_test("test/**/*_nomatch.rb", project_root: root)
      assert_empty pair.expand_test("test/support", project_root: root)
      FileUtils.touch(File.join(root, "test", "[x]_test.rb"))
      assert_equal ["test/[x]_test.rb"], pair.expand_test("test/[x]_test.rb", project_root: root)
    end
  end

  # A directory includes system tests and test_ support files.
  # A glob of one folder does not.
  def test_expand_test_keeps_system_tests_and_test_support_files
    with_tree("test/models/a_test.rb", "test/system/s_test.rb", "test/support/test_helpers.rb", "test/routes_test.rb") do |root|
      pair = Mutineer::Pairing
      assert_equal ["test/models/a_test.rb", "test/routes_test.rb", "test/support/test_helpers.rb", "test/system/s_test.rb"],
                   pair.expand_test("test", project_root: root)
      assert_equal ["test/models/a_test.rb"], pair.expand_test("test/models/**/*_test.rb", project_root: root)
    end
  end

  # A directory name is literal. Pattern characters do not select a sibling.
  def test_expand_test_reads_a_directory_name_as_literal
    with_tree(
      "test[a]/a_test.rb", "testa/nested/wrong_test.rb",
      "br{ace}/a_test.rb", "a?b/a_test.rb", "axb/wrong_test.rb",
      "star*/a_test.rb", "starX/wrong_test.rb"
    ) do |root|
      pair = Mutineer::Pairing
      assert_equal ["test[a]/a_test.rb"], pair.expand_test("test[a]", project_root: root)
      assert_equal ["br{ace}/a_test.rb"], pair.expand_test("br{ace}", project_root: root)
      assert_equal ["a?b/a_test.rb"], pair.expand_test("a?b", project_root: root)
      assert_equal ["star*/a_test.rb"], pair.expand_test("star*", project_root: root)
    end
  end

  # A directory outside the project stays absolute.
  def test_expand_test_keeps_an_outside_directory_absolute
    with_tree("proj/test/a_test.rb", "other/b_test.rb") do |dir|
      root = File.join(dir, "proj")
      other = File.join(dir, "other")
      assert_equal [File.join(other, "b_test.rb")],
                   Mutineer::Pairing.expand_test(other, project_root: root)
    end
  end

  # An outside directory whose name is a pattern still lists only its own files.
  def test_expand_test_reads_an_outside_directory_name_as_literal
    with_tree("proj/lib/a.rb", "out[a]/a_test.rb", "outa/nested/wrong_test.rb") do |dir|
      root = File.join(dir, "proj")
      other = File.join(dir, "out[a]")
      assert_equal [File.join(other, "a_test.rb")],
                   Mutineer::Pairing.expand_test(other, project_root: root)
    end
  end

  # #87: a suite split as <basename>_*_test.rb still pairs when the exact file
  # is absent. Order is sorted so the choice is stable.
  def test_split_test_files_pair_when_no_exact_file_exists
    with_tree("app/foo/bar.rb", "test/foo/bar_upsert_test.rb", "test/foo/bar_guards_test.rb") do |root|
      assert_equal ["test/foo/bar_guards_test.rb", "test/foo/bar_upsert_test.rb"],
                   infer_tests("app/foo/bar.rb", root)
      assert_equal "test/foo/bar_guards_test.rb", infer("app/foo/bar.rb", root)
    end
  end

  def test_exact_test_file_unions_with_split_files_and_stays_first
    with_tree("app/foo/bar.rb", "test/foo/bar_test.rb", "test/foo/bar_guards_test.rb") do |root|
      assert_equal ["test/foo/bar_test.rb", "test/foo/bar_guards_test.rb"],
                   infer_tests("app/foo/bar.rb", root)
    end
  end

  def test_prefix_file_unions_with_split_files
    with_tree("lib/foo/bar.rb", "test/foo/test_bar.rb", "test/foo/bar_guards_test.rb") do |root|
      assert_equal ["test/foo/test_bar.rb", "test/foo/bar_guards_test.rb"],
                   infer_tests("lib/foo/bar.rb", root)
    end
  end

  # bar_*_test.rb must not swallow barbecue_test.rb, the exact bar_test.rb, or
  # a file nested in a subdirectory.
  def test_split_names_do_not_match_a_longer_basename_or_a_nested_file
    with_tree("app/foo/bar.rb", "test/foo/barbecue_test.rb", "test/foo/bar_test.rb",
              "test/foo/nested/bar_extra_test.rb") do |root|
      assert_equal ["test/foo/bar_test.rb"], infer_tests("app/foo/bar.rb", root)
    end
  end

  def test_lib_source_finds_split_files_under_test_and_test_lib
    with_tree("lib/billing/invoice.rb",
              "test/billing/invoice_zeta_test.rb",
              "test/lib/billing/invoice_alpha_test.rb") do |root|
      assert_equal ["test/billing/invoice_zeta_test.rb", "test/lib/billing/invoice_alpha_test.rb"],
                   infer_tests("lib/billing/invoice.rb", root)
    end
  end

  # A spec the old rules already find stays the only file. Split Minitest names
  # must not replace it or join it.
  def test_spec_fallback_is_not_joined_or_replaced_by_split_files
    with_tree("app/foo/bar.rb", "spec/foo/bar_spec.rb", "test/foo/bar_guards_test.rb") do |root|
      assert_equal ["spec/foo/bar_spec.rb"], infer_tests("app/foo/bar.rb", root)
      assert_equal ["spec/foo/bar_spec.rb"], infer_tests("app/foo/bar.rb", root, prefer: "rspec")
    end
  end

  def test_app_source_does_not_claim_a_test_lib_file
    with_tree("lib/models/user.rb", "app/models/user_session.rb",
              "test/lib/models/user_session_guards_test.rb") do |root|
      assert_equal ["test/lib/models/user_session_guards_test.rb"],
                   infer_tests("lib/models/user.rb", root)
      assert_empty infer_tests("app/models/user_session.rb", root)
    end
  end

  def test_lib_longer_source_still_claims_a_test_lib_file
    with_tree("lib/models/user.rb", "lib/models/user_session.rb",
              "test/lib/models/user_session_guards_test.rb") do |root|
      assert_empty infer_tests("lib/models/user.rb", root)
      assert_equal ["test/lib/models/user_session_guards_test.rb"],
                   infer_tests("lib/models/user_session.rb", root)
    end
  end

  # ../../widget.rb searches the parent of the project. The file there is a
  # real split match, and the guard must reject that directory. ../widget.rb
  # collapses onto the project root, so it never sees this file.
  def test_split_search_stays_inside_the_project
    parent = Dir.mktmpdir
    root = File.join(parent, "proj")
    FileUtils.mkdir_p(root)
    File.write(File.join(parent, "widget_extra_test.rb"), "class T; end\n")
    assert_empty infer_tests("../../widget.rb", root)
  ensure
    FileUtils.remove_entry(parent) if parent && File.directory?(parent)
  end

  # A root of "/" must not build the prefix "//", or every child is rejected.
  def test_inside_project_accepts_a_child_of_the_filesystem_root
    assert Mutineer::Pairing.inside_project?("/widget", "/")
    assert Mutineer::Pairing.inside_project?("/", "/")
    refute Mutineer::Pairing.inside_project?("/tmp/proj-evil", "/tmp/proj")
    assert Mutineer::Pairing.inside_project?("/tmp/proj/test", "/tmp/proj")
  end

  # user_session__test.rb is not an exact test or a split test for
  # user_session.rb. user.rb keeps it.
  def test_double_underscore_split_stays_with_the_shorter_source
    with_tree("app/models/user.rb", "app/models/user_session.rb",
              "test/models/user_session__test.rb") do |root|
      assert_equal ["test/models/user_session__test.rb"], infer_tests("app/models/user.rb", root)
      assert_empty infer_tests("app/models/user_session.rb", root)
    end
  end

  def test_split_file_is_left_for_the_longer_source_when_that_file_exists
    with_tree("app/models/user.rb", "app/models/user_session.rb",
              "test/models/user_session_test.rb") do |root|
      assert_empty infer_tests("app/models/user.rb", root)
      assert_equal ["test/models/user_session_test.rb"],
                   infer_tests("app/models/user_session.rb", root)
    end
  end

  def test_longer_source_outside_app_and_lib_keeps_its_split_file
    with_tree("src/user.rb", "src/user_session.rb", "test/src/user_session_test.rb") do |root|
      assert_empty infer_tests("src/user.rb", root)
      assert_equal ["test/src/user_session_test.rb"], infer_tests("src/user_session.rb", root)
    end
  end

  def test_longer_source_in_a_non_ascii_directory_keeps_its_split_file
    with_tree("app/caf\u00e9/user.rb", "app/caf\u00e9/user_session.rb",
              "test/caf\u00e9/user_session_test.rb") do |root|
      assert_empty infer_tests("app/caf\u00e9/user.rb", root)
      assert_equal ["test/caf\u00e9/user_session_test.rb"],
                   infer_tests("app/caf\u00e9/user_session.rb", root)
    end
  end

  def test_split_names_sort_when_one_is_not_utf8
    Dir.mktmpdir("mutineer-pair") do |root|
      FileUtils.mkdir_p(File.join(root, "test"))
      File.write(File.join(root, "user.rb"), "")
      File.write(File.join(root, "test", "user_caf\u00e9_test.rb"), "")
      begin
        File.binwrite(File.join(root, "test").b + "/user_\xFF_test.rb".b, "")
      rescue Errno::EILSEQ
        skip "this filesystem refuses a file name that is not UTF-8"
      end
      names = infer_tests("user.rb", root)
      assert_equal ["test/user_caf\u00e9_test.rb", "test/user_\xFF_test.rb"].map(&:b), names.map(&:b)
    end
  end

  def test_glob_directories_compares_mixed_encoding_names_bytewise
    Dir.mktmpdir("mutineer-pair") do |root|
      FileUtils.mkdir_p(File.join(root, "test", "caf\u00e9"))
      FileUtils.mkdir_p(File.join(root, "test", "empty"))
      File.write(File.join(root, "test", "caf\u00e9", "a_test.rb"), "")
      begin
        File.binwrite(File.join(root, "test").b + "/x_\xFF_test.rb".b, "")
      rescue Errno::EILSEQ
        skip "this filesystem refuses a file name that is not UTF-8"
      end
      # test/caf\u00e9 holds a matched file; test/empty holds none, so only it is named.
      dirs = Mutineer::Pairing.glob_directories("test/**/*", project_root: root)
      assert_equal ["test/empty"], dirs.map(&:b)
      dirs = Mutineer::Pairing.glob_directories("test/*", project_root: root)
      assert_equal ["test/caf\u00e9", "test/empty"].map(&:b), dirs.map(&:b)
    end
  end

  def test_root_source_does_not_take_a_longer_sibling_test
    with_tree("user.rb", "user_session.rb", "test/user_session_test.rb") do |root|
      assert_empty infer_tests("user.rb", root)
      assert_equal ["test/user_session_test.rb"], infer_tests("user_session.rb", root)
    end
  end

  def test_intermediate_source_owns_a_longer_split_name
    with_tree("app/foo/bar.rb", "app/foo/bar_upsert.rb",
              "test/foo/bar_upsert_guards_test.rb") do |root|
      assert_empty infer_tests("app/foo/bar.rb", root)
      assert_equal ["test/foo/bar_upsert_guards_test.rb"],
                   infer_tests("app/foo/bar_upsert.rb", root)
    end
  end

  def test_split_files_still_pair_when_rspec_is_preferred_and_no_spec_exists
    with_tree("app/foo/bar.rb", "test/foo/bar_guards_test.rb") do |root|
      assert_equal ["test/foo/bar_guards_test.rb"],
                   infer_tests("app/foo/bar.rb", root, prefer: "rspec")
    end
  end

  def test_helper_source_ignores_test_helper_but_pairs_a_real_split_file
    with_tree("lib/helper.rb", "test/test_helper.rb") do |root|
      assert_nil infer("lib/helper.rb", root)
    end
    with_tree("lib/helper.rb", "test/helper_extra_test.rb") do |root|
      assert_equal ["test/helper_extra_test.rb"], infer_tests("lib/helper.rb", root)
    end
  end

  def flagged?(path, tests, root: "/proj")
    Mutineer::Pairing.test_given_as_source?(path, project_root: root, tests: tests)
  end

  def test_given_as_source_flags_suffix_and_prefix_names_under_test_dirs
    %w[test/a_test.rb test/test_a.rb spec/a_spec.rb test/models/test_user.rb].each do |path|
      assert flagged?(path, []), path
    end
  end

  def test_given_as_source_skips_test_helper_and_non_test_names
    %w[test/test_helper.rb test/a_tests.rb lib/calc.rb].each do |path|
      refute flagged?(path, []), path
    end
  end

  def test_given_as_source_flags_a_root_level_test_beside_a_given_test
    assert flagged?("b_test.rb", ["a_test.rb"])
    assert flagged?("./b_test.rb", ["a_test.rb"])
  end

  def test_given_as_source_keeps_a_test_prefixed_source_beside_a_test
    refute flagged?("lib/test_runners.rb", ["lib/runner_test.rb"])
    refute flagged?("test_b.rb", ["test_a.rb"])
  end

  def test_given_as_source_keeps_a_test_prefixed_source_in_a_nested_test_dir
    refute flagged?("lib/foo/test/test_app.rb", ["test/a_test.rb"])
    refute flagged?("/proj/lib/foo/spec/test_app.rb", ["test/a_test.rb"])
    assert flagged?("/proj/test/test_b.rb", ["test/test_a.rb"])
  end

  def test_given_as_source_matches_paths_typed_through_the_real_root
    Dir.mktmpdir("mutineer-pair") do |tmp|
      real = File.join(tmp, "real")
      FileUtils.mkdir_p(real)
      link = File.join(tmp, "link")
      File.symlink(real, link)
      root_real = File.realpath(real)
      assert flagged?(File.join(root_real, "test/test_b.rb"), [], root: link)
      assert flagged?(File.join(root_real, "b_test.rb"), ["a_test.rb"], root: link)
    end
  end

  def test_given_as_source_ignores_test_dirs_above_the_root
    refute flagged?("/home/test/proj/lib/test_runners.rb", [], root: "/home/test/proj")
    refute flagged?("/home/test/proj/lib/ab_test.rb", ["test/ab_test_test.rb"], root: "/home/test/proj")
    assert flagged?("/home/test/proj/test/b_test.rb", [], root: "/home/test/proj")
  end

  def test_given_as_source_keeps_a_test_named_source_in_another_dir
    refute flagged?("lib/ab_test.rb", ["test/other_test.rb"])
    refute flagged?("b_test.rb", ["sub/a_test.rb"])
  end

  def test_given_as_source_keeps_a_source_whose_own_test_is_given
    %w[ab_test_test.rb test_ab_test.rb ab_test_spec.rb ab_test_strong_test.rb].each do |test|
      refute flagged?("ab_test.rb", [test]), test
    end
  end

  def test_given_as_source_flags_a_test_named_source_beside_another_test
    # Known limit (#293 plan AE6): no name link to the given test, same dir.
    assert flagged?("ab_test.rb", ["other_test.rb"])
  end

  def test_given_as_source_keeps_a_test_named_source_outside_test_dirs
    refute flagged?("app/models/ab_test.rb", ["test/models/ab_test_test.rb"])
  end

  def test_given_as_source_ignores_test_dirs_above_the_root_for_outside_paths
    refute flagged?("/home/test/other/b_test.rb", ["a_test.rb"], root: "/home/test/proj")
    assert flagged?("../test/b_test.rb", [], root: "/home/test/proj")
  end

  def test_given_as_source_flags_a_split_test_owned_by_a_longer_source
    Dir.mktmpdir("mutineer-pair") do |root|
      File.write(File.join(root, "user_test_session.rb"), "")
      assert flagged?("user_test.rb", ["user_test_session_test.rb"], root: root)
    end
    Dir.mktmpdir("mutineer-pair") do |root|
      refute flagged?("user_test.rb", ["user_test_session_test.rb"], root: root)
    end
  end

  # A concern source is app/<dir>/concerns/<rest>.rb. The namespace base drops concerns/.
  def test_namespace_base
    pair = Mutineer::Pairing
    assert_equal "models/storage/totaled", pair.namespace_base("app/models/concerns/storage/totaled.rb")
    assert_equal "controllers/authentication", pair.namespace_base("app/controllers/concerns/authentication.rb")
    [ "lib/concerns/foo.rb", "app/concerns/baz.rb", "app/models/billing/concerns/bar.rb",
      "concerns/qux.rb", "app/models/concerns.rb", "models/concerns/x.rb", "app/models/user.rb"
    ].each do |path|
      assert_nil pair.namespace_base(path), path
    end
  end

  # The namespace test pairs when the concerns/ path has no test.
  def test_concern_pairs_with_the_test_at_its_namespace_path
    source = "app/models/concerns/storage/totaled.rb"
    with_tree(source, "test/models/storage/totaled_test.rb") do |root|
      assert_equal ["test/models/storage/totaled_test.rb"], infer_tests(source, root)
    end
  end

  # A test at the concerns/ path wins. The namespace file is not added.
  def test_concerns_path_wins_over_the_namespace_path
    source = "app/models/concerns/storage/totaled.rb"
    with_tree(source, "test/models/concerns/storage/totaled_test.rb",
              "test/models/storage/totaled_test.rb") do |root|
      assert_equal ["test/models/concerns/storage/totaled_test.rb"], infer_tests(source, root)
    end
  end

  # A split file at the concerns/ path blocks the namespace fallback.
  def test_split_file_at_the_concerns_path_blocks_the_namespace_fallback
    source = "app/models/concerns/storage/totaled.rb"
    with_tree(source, "test/models/concerns/storage/totaled_bytes_test.rb",
              "test/models/storage/totaled_test.rb") do |root|
      assert_equal ["test/models/concerns/storage/totaled_bytes_test.rb"], infer_tests(source, root)
    end
  end

  # A controller concern uses the namespace path under test/controllers.
  def test_controller_concern_pairs_at_the_top_level_namespace_path
    source = "app/controllers/concerns/authentication.rb"
    with_tree(source, "test/controllers/authentication_test.rb") do |root|
      assert_equal ["test/controllers/authentication_test.rb"], infer_tests(source, root)
    end
  end

  # A spec and a test_ prefix name are exact namespace names.
  def test_concern_namespace_fallback_accepts_spec_and_test_prefix_names
    source = "app/models/concerns/storage/totaled.rb"
    with_tree(source, "spec/models/storage/totaled_spec.rb") do |root|
      assert_equal ["spec/models/storage/totaled_spec.rb"], infer_tests(source, root)
      assert_equal ["spec/models/storage/totaled_spec.rb"], infer_tests(source, root, prefer: "rspec")
    end
    with_tree(source, "test/models/storage/test_totaled.rb") do |root|
      assert_equal ["test/models/storage/test_totaled.rb"], infer_tests(source, root)
    end
  end

  # Split names at the namespace path follow the same longer-source rule as
  # a mirror split. The concerns/ path still wins. A model keeps its file.
  def test_namespace_split_names_follow_the_longer_source_rule
    concern = "app/models/concerns/storage/totaled.rb"
    user = "app/models/concerns/user.rb"
    session = "app/models/concerns/user_session.rb"
    cases = [
      {
        label: "a split name pairs when no longer source owns it",
        files: [concern, "test/models/storage/totaled_bytes_test.rb"],
        expect: { concern => ["test/models/storage/totaled_bytes_test.rb"] }
      },
      {
        label: "the exact namespace name stays ahead of the split names",
        files: [concern, "test/models/storage/totaled_test.rb",
                "test/models/storage/totaled_zeta_test.rb",
                "test/models/storage/totaled_alpha_test.rb"],
        expect: { concern => ["test/models/storage/totaled_test.rb",
                              "test/models/storage/totaled_alpha_test.rb",
                              "test/models/storage/totaled_zeta_test.rb"] }
      },
      {
        label: "a spec at the namespace path stays the only file",
        files: [concern, "spec/models/storage/totaled_spec.rb",
                "test/models/storage/totaled_bytes_test.rb"],
        expect: { concern => ["spec/models/storage/totaled_spec.rb"] },
        prefers: %w[minitest rspec]
      },
      {
        label: "an exact test at the concerns path blocks the namespace split",
        files: [concern, "test/models/concerns/storage/totaled_test.rb",
                "test/models/storage/totaled_bytes_test.rb"],
        expect: { concern => ["test/models/concerns/storage/totaled_test.rb"] }
      },
      {
        label: "a split test at the concerns path blocks the namespace split",
        files: [concern, "test/models/concerns/storage/totaled_sum_test.rb",
                "test/models/storage/totaled_bytes_test.rb"],
        expect: { concern => ["test/models/concerns/storage/totaled_sum_test.rb"] }
      },
      {
        label: "a controller concern pairs a top-level namespace split",
        files: ["app/controllers/concerns/authentication.rb",
                "test/controllers/authentication_token_test.rb"],
        expect: {
          "app/controllers/concerns/authentication.rb" =>
            ["test/controllers/authentication_token_test.rb"]
        }
      },
      {
        label: "a split outside the namespace mirror does not pair",
        files: [concern, "test/other/totaled_bytes_test.rb"],
        expect: { concern => [] }
      },
      {
        label: "a longer model keeps the namespace split",
        files: [user, "app/models/user_session.rb", "test/models/user_session_test.rb"],
        expect: {
          user => [],
          "app/models/user_session.rb" => ["test/models/user_session_test.rb"]
        }
      },
      {
        label: "a longer lib source keeps the namespace split",
        files: [user, "lib/models/user_session.rb", "test/models/user_session_test.rb"],
        expect: {
          user => [],
          "lib/models/user_session.rb" => ["test/models/user_session_test.rb"]
        }
      },
      {
        label: "a longer concern keeps the namespace split",
        files: [user, session, "test/models/user_session_guards_test.rb"],
        expect: {
          user => [],
          session => ["test/models/user_session_guards_test.rb"]
        }
      },
      {
        label: "an intermediate concern owns the longer split name",
        files: [user, session, "app/models/concerns/user_session_guards.rb",
                "test/models/user_session_guards_test.rb"],
        expect: {
          user => [],
          session => [],
          "app/models/concerns/user_session_guards.rb" =>
            ["test/models/user_session_guards_test.rb"]
        }
      }
    ]
    cases.each do |row|
      with_tree(*row[:files]) do |root|
        row[:expect].each do |source, tests|
          (row[:prefers] || ["minitest"]).each do |prefer|
            assert_equal tests, infer_tests(source, root, prefer: prefer), "#{row[:label]} (#{source}, #{prefer})"
          end
        end
      end
    end
  end

  # The longer concern keeps its concerns-path test and does not add the
  # namespace split. The shorter concern keeps that split, because the longer
  # concern does not run it.
  def test_shorter_concern_keeps_a_namespace_split_the_longer_concern_does_not_run
    shorter = "app/models/concerns/user.rb"
    longer = "app/models/concerns/user_session.rb"
    with_tree(shorter, longer,
              "test/models/concerns/user_session_test.rb",
              "test/models/user_session_extra_test.rb") do |root|
      assert_equal ["test/models/concerns/user_session_test.rb"], infer_tests(longer, root)
      assert_equal ["test/models/user_session_extra_test.rb"], infer_tests(shorter, root)
    end
  end

  # A source path with `..` must not make the longer-concern lookup stat a file
  # outside the project. The namespace base here climbs out of the root.
  def test_longer_concern_lookup_stays_inside_the_project
    Dir.mktmpdir do |parent|
      root = File.join(parent, "project")
      FileUtils.mkdir_p(File.join(root, "app/models/concerns"))
      outside = File.join(parent, "outside")
      FileUtils.mkdir_p(outside)
      File.write(File.join(outside, "user_session.rb"), "")

      climbing = "models/../../../../outside/user"
      refute Mutineer::Pairing.send(:claimed_by_longer_concern?, root, climbing, "user_session_extra_test.rb")
    end
  end

  # The model's only test is a split name a concern also uses. The concern
  # must not take it away.
  def test_model_keeps_its_only_split_file_when_a_concern_shares_the_name
    with_tree("app/models/user.rb", "app/models/concerns/user_session.rb",
              "test/models/user_session_extra_test.rb") do |root|
      assert_equal ["test/models/user_session_extra_test.rb"],
                   infer_tests("app/models/user.rb", root)
      assert_equal ["test/models/user_session_extra_test.rb"],
                   infer_tests("app/models/concerns/user_session.rb", root)
    end
  end

  # Only app/<dir>/concerns/ falls back. Nested and other roots do not.
  def test_only_a_concerns_dir_directly_below_an_app_dir_falls_back
    with_tree("lib/concerns/foo.rb", "test/foo_test.rb",
              "app/concerns/baz.rb", "test/baz_test.rb",
              "app/models/billing/concerns/bar.rb", "test/models/billing/bar_test.rb",
              "concerns/qux.rb", "test/qux_test.rb") do |root|
      assert_empty infer_tests("lib/concerns/foo.rb", root)
      assert_empty infer_tests("app/concerns/baz.rb", root)
      assert_empty infer_tests("app/models/billing/concerns/bar.rb", root)
      assert_empty infer_tests("concerns/qux.rb", root)
    end
  end

  # The model keeps its split file. The concern may use that same test.
  def test_model_keeps_its_split_file_when_a_concern_shares_it
    with_tree("app/models/user.rb", "app/models/concerns/user_authentication.rb",
              "test/models/user_test.rb", "test/models/user_authentication_test.rb") do |root|
      assert_equal ["test/models/user_test.rb", "test/models/user_authentication_test.rb"],
                   infer_tests("app/models/user.rb", root)
      assert_equal ["test/models/user_authentication_test.rb"],
                   infer_tests("app/models/concerns/user_authentication.rb", root)
    end
  end

  # test_helper.rb is a support file. A concern named helper does not pair with it.
  def test_helper_concern_does_not_pair_with_test_helper
    source = "app/models/concerns/helper.rb"
    with_tree(source, "test/models/test_helper.rb") do |root|
      assert_empty infer_tests(source, root)
    end
  end

  # #382 U3: resolve_test_map expands patterns; mapped_tests_for looks up by source.
  def resolve_map(entries, root)
    Mutineer::Pairing.resolve_test_map(entries, project_root: root)
  end

  def test_resolve_test_map_expands_a_sources_glob_with_recursion
    with_tree("app/c/a.rb", "app/c/sub/b.rb", "app/other/x.rb", "test/c_test.rb") do |root|
      got = resolve_map([{ sources: ["app/c/**/*.rb"], tests: ["test/c_test.rb"] }], root)
      assert_equal ["app/c/a.rb", "app/c/sub/b.rb"], got[:entries].first[:sources]
    end
  end

  def test_resolve_test_map_expands_a_brace_tests_glob_across_directories
    with_tree(
      "lib/a.rb",
      "test/c/one_test.rb", "test/i/two_test.rb", "test/other/skip_test.rb"
    ) do |root|
      got = resolve_map(
        [{ sources: ["lib/a.rb"], tests: ["test/{c,i}/**/*_test.rb"] }],
        root
      )
      assert_equal ["test/c/one_test.rb", "test/i/two_test.rb"], got[:entries].first[:tests]
    end
  end

  def test_resolve_test_map_sources_directory_matches_expand_sources
    with_tree("app/a.rb", "app/sub/b.rb", "app/notruby.txt", "test/a_test.rb") do |root|
      got = resolve_map([{ sources: ["app"], tests: ["test/a_test.rb"] }], root)
      assert_equal Mutineer::Pairing.expand_sources(["app"], project_root: root),
                   got[:entries].first[:sources]
    end
  end

  def test_resolve_test_map_tests_directory_uses_test_name_filter
    with_tree(
      "lib/a.rb",
      "test/x_test.rb", "test/y_spec.rb", "test/test_z.rb",
      "test/test_helper.rb", "test/support/setup.rb"
    ) do |root|
      got = resolve_map([{ sources: ["lib/a.rb"], tests: ["test"] }], root)
      assert_equal ["test/test_z.rb", "test/x_test.rb", "test/y_spec.rb"],
                   got[:entries].first[:tests]
    end
  end

  def test_resolve_test_map_tests_glob_keeps_test_helper
    with_tree(
      "lib/a.rb",
      "test/a_test.rb", "test/test_helper.rb", "test/support/setup.rb"
    ) do |root|
      got = resolve_map([{ sources: ["lib/a.rb"], tests: ["test/**/*.rb"] }], root)
      assert_equal ["test/a_test.rb", "test/support/setup.rb", "test/test_helper.rb"],
                   got[:entries].first[:tests]
    end
  end

  def test_resolve_test_map_normalizes_equivalent_source_paths
    with_tree("lib/a.rb", "test/a_test.rb") do |root|
      %w[./lib/a.rb lib//a.rb lib/a.rb].each do |pattern|
        got = resolve_map([{ sources: [pattern], tests: ["test/a_test.rb"] }], root)
        assert_equal ["lib/a.rb"], got[:entries].first[:sources], pattern
      end
    end
  end

  def test_resolve_test_map_sources_glob_expands_a_matched_directory
    with_tree("app/c/a.rb", "app/c/sub/b.rb", "app/file.rb", "test/a_test.rb") do |root|
      got = resolve_map([{ sources: ["app/*"], tests: ["test/a_test.rb"] }], root)
      assert_equal ["app/c/a.rb", "app/c/sub/b.rb", "app/file.rb"],
                   got[:entries].first[:sources]
    end
  end

  # An existing source path with glob metacharacters is literal (#380 rule).
  def test_resolve_test_map_keeps_a_bracketed_source_path_literal
    with_tree("app/models/a[1].rb", "test/a_test.rb") do |root|
      got = resolve_map([{ sources: ["app/models/a[1].rb"], tests: ["test/a_test.rb"] }], root)
      assert_equal ["app/models/a[1].rb"], got[:entries].first[:sources]
      assert_empty got[:unmatched]
    end
  end

  # A directory whose name holds glob metacharacters still expands recursively.
  def test_resolve_test_map_expands_a_bracketed_source_directory
    with_tree("app/component[1]/x.rb", "app/component[1]/sub/y.rb", "test/a_test.rb") do |root|
      got = resolve_map([{ sources: ["app/component[1]"], tests: ["test/a_test.rb"] }], root)
      assert_equal ["app/component[1]/sub/y.rb", "app/component[1]/x.rb"],
                   got[:entries].first[:sources]
      assert_empty got[:unmatched]
    end
  end

  # A sources glob that matches a bracketed directory keeps the files under it.
  def test_resolve_test_map_sources_glob_keeps_files_under_a_bracketed_directory
    with_tree(
      "app/component[1]/x.rb", "app/other/y.rb", "test/a_test.rb"
    ) do |root|
      got = resolve_map([{ sources: ["app/*"], tests: ["test/a_test.rb"] }], root)
      assert_equal ["app/component[1]/x.rb", "app/other/y.rb"],
                   got[:entries].first[:sources]
    end
  end

  # A tests: glob that matches directories expands them with the test-name filter.
  def test_resolve_test_map_tests_glob_expands_matched_directories
    with_tree(
      "lib/a.rb",
      "test/controllers/a_test.rb", "test/integration/b_test.rb",
      "test/controllers/helper.rb", "test/loose.rb"
    ) do |root|
      got = resolve_map(
        [{ sources: ["lib/a.rb"], tests: ["test/{controllers,integration}"] }],
        root
      )
      assert_equal ["test/controllers/a_test.rb", "test/integration/b_test.rb"],
                   got[:entries].first[:tests]
      assert_empty got[:unmatched]

      mixed = resolve_map([{ sources: ["lib/a.rb"], tests: ["test/*"] }], root)
      assert_equal [
        "test/controllers/a_test.rb",
        "test/integration/b_test.rb",
        "test/loose.rb"
      ], mixed[:entries].first[:tests]
    end
  end

  # Brace patterns that escape the root via `..` must not keep outside paths.
  def test_resolve_test_map_drops_brace_patterns_that_leave_the_root
    Dir.mktmpdir do |parent|
      outside = File.join(parent, "outside.rb")
      File.write(outside, "def x; 1; end\n")
      root = File.join(parent, "proj")
      FileUtils.mkdir_p(File.join(root, "app"))
      FileUtils.mkdir_p(File.join(root, "test"))
      File.write(File.join(root, "app/x.rb"), "def x; 1; end\n")
      File.write(File.join(root, "test/a_test.rb"), "# test\n")
      got = resolve_map([{ sources: ["{..,app}/outside.rb"], tests: ["test/a_test.rb"] }], root)
      assert_empty got[:entries].first[:sources]
      assert_equal [{ entry: 1, key: "sources", pattern: "{..,app}/outside.rb" }],
                   got[:unmatched]
    end
  end

  def test_resolve_test_map_missing_plain_test_path_is_no_match
    with_tree("lib/a.rb") do |root|
      got = resolve_map(
        [{ sources: ["lib/a.rb"], tests: ["test/missing_test.rb"] }],
        root
      )
      assert_empty got[:entries].first[:tests]
      assert_equal [{ entry: 1, key: "tests", pattern: "test/missing_test.rb" }],
                   got[:unmatched]
    end
  end

  def test_resolve_test_map_names_entry_and_key_for_an_unmatched_pattern
    with_tree("lib/a.rb", "lib/b.rb", "test/a_test.rb") do |root|
      got = resolve_map(
        [
          { sources: ["lib/a.rb"], tests: ["test/a_test.rb"] },
          { sources: ["lib/b.rb"], tests: ["test/nope_test.rb"] }
        ],
        root
      )
      assert_equal [{ entry: 2, key: "tests", pattern: "test/nope_test.rb" }],
                   got[:unmatched]
    end
  end

  def test_resolve_test_map_dedupes_overlapping_patterns_and_sorts
    with_tree(
      "app/a.rb", "app/b.rb",
      "test/a_test.rb", "test/b_test.rb"
    ) do |root|
      got = resolve_map(
        [{
          sources: ["app/a.rb", "app/*.rb", "app/b.rb"],
          tests: ["test/b_test.rb", "test/*_test.rb", "test/a_test.rb"]
        }],
        root
      )
      assert_equal ["app/a.rb", "app/b.rb"], got[:entries].first[:sources]
      assert_equal ["test/a_test.rb", "test/b_test.rb"], got[:entries].first[:tests]
    end
  end

  def test_mapped_tests_for_concatenates_matching_entries_in_order
    with_tree(
      "lib/shared.rb", "lib/other.rb",
      "test/one_test.rb", "test/two_test.rb", "test/three_test.rb"
    ) do |root|
      resolved = resolve_map(
        [
          { sources: ["lib/shared.rb"], tests: ["test/one_test.rb"] },
          { sources: ["lib/*.rb"], tests: ["test/two_test.rb", "test/three_test.rb"] }
        ],
        root
      )
      # Each entry's tests are sorted; entries concatenate in map order.
      assert_equal ["test/one_test.rb", "test/three_test.rb", "test/two_test.rb"],
                   Mutineer::Pairing.mapped_tests_for("lib/shared.rb", resolved)
      assert_equal ["test/three_test.rb", "test/two_test.rb"],
                   Mutineer::Pairing.mapped_tests_for("lib/other.rb", resolved)
      assert_equal [], Mutineer::Pairing.mapped_tests_for("lib/missing.rb", resolved)
    end
  end

  # --- #494 pack pairing ------------------------------------------------------

  # AE7 to AE10: the pack rule, row by row. Each row is a tree, a source and
  # the expected list. Rows with no pack (AE10) and a source that pairs at the
  # project root (AE8) keep the 1.9.0 answer.
  PACK_ROWS = [
    ["AE7 exact", %w[packs/catalog/test/models/item_test.rb],
     "packs/catalog/app/models/item.rb", %w[packs/catalog/test/models/item_test.rb]],
    ["AE8 root rule wins", %w[test/packs/catalog/app/models/item_test.rb packs/catalog/test/models/item_test.rb],
     "packs/catalog/app/models/item.rb", %w[test/packs/catalog/app/models/item_test.rb]],
    ["nested pack", %w[packs/a/packs/b/test/x_test.rb], "packs/a/packs/b/app/x.rb", %w[packs/a/packs/b/test/x_test.rb]],
    ["grouped pack", %w[packs/group/a/test/models/x_test.rb], "packs/group/a/app/models/x.rb",
     %w[packs/group/a/test/models/x_test.rb]],
    ["lib source, test/lib", %w[packs/a/test/lib/tools/x_test.rb], "packs/a/lib/tools/x.rb",
     %w[packs/a/test/lib/tools/x_test.rb]],
    ["lib source, test", %w[packs/a/test/tools/x_test.rb], "packs/a/lib/tools/x.rb", %w[packs/a/test/tools/x_test.rb]],
    ["spec", %w[packs/a/spec/models/x_spec.rb], "packs/a/app/models/x.rb", %w[packs/a/spec/models/x_spec.rb]],
    ["split test", %w[packs/a/test/models/item_test.rb packs/a/test/models/item_price_test.rb],
     "packs/a/app/models/item.rb", %w[packs/a/test/models/item_test.rb packs/a/test/models/item_price_test.rb]],
    ["longer source keeps its split", %w[packs/a/app/models/item_price.rb packs/a/test/models/item_test.rb
                                         packs/a/test/models/item_price_test.rb],
     "packs/a/app/models/item.rb", %w[packs/a/test/models/item_test.rb]],
    ["concern namespace", %w[packs/a/test/models/storage/totaled_test.rb],
     "packs/a/app/models/concerns/storage/totaled.rb", %w[packs/a/test/models/storage/totaled_test.rb]],
    ["app/public", %w[packs/a/test/public/x_test.rb], "packs/a/app/public/x.rb", %w[packs/a/test/public/x_test.rb]],
    ["pack named app", %w[packs/app/test/x_test.rb], "packs/app/app/x.rb", %w[packs/app/test/x_test.rb]],
    ["no test in the pack", %w[packs/a/test/models/other_test.rb], "packs/a/app/models/x.rb", []],
    ["AE10 packsx", %w[packsx/a/test/x_test.rb], "packsx/a/app/x.rb", []],
    ["AE10 app/packs", %w[app/packs/a/test/x_test.rb], "app/packs/a/app/x.rb", []],
    ["AE10 no app or lib", %w[packs/a/test/x_test.rb], "packs/a/x.rb", []],
    ["AE10 lib", %w[test/x_test.rb], "lib/x.rb", %w[test/x_test.rb]],
    ["AE10 app", %w[test/models/x_test.rb], "app/models/x.rb", %w[test/models/x_test.rb]]
  ].freeze

  def test_pack_rule_across_layouts
    PACK_ROWS.each do |label, tree, source, expected|
      with_tree(*tree) do |root|
        assert_equal expected, Mutineer::Pairing.infer_tests(source, project_root: root), label
      end
    end
  end

  def test_pack_split
    {
      "packs/catalog/app/models/item.rb" => ["packs/catalog", "app/models/item.rb"],
      "packs/catalog/lib/tools/x.rb" => ["packs/catalog", "lib/tools/x.rb"],
      "packs/a/packs/b/app/x.rb" => ["packs/a/packs/b", "app/x.rb"],
      "packs/group/a/app/x.rb" => ["packs/group/a", "app/x.rb"],
      "packs/app/app/x.rb" => ["packs/app", "app/x.rb"],
      "packs/a/app/models/packs/b/app/x.rb" => ["packs/a", "app/models/packs/b/app/x.rb"],
      "packs/a/x.rb" => nil,
      "packs/app/x.rb" => nil,
      "packsx/a/app/x.rb" => nil,
      "app/packs/a/app/x.rb" => nil,
      "lib/x.rb" => nil,
      "packs/a/app/x.txt" => nil,
      "packs/../../outside/app/x.rb" => nil,
      "packs/a/../b/app/x.rb" => nil,
      "packs/./a/app/x.rb" => nil
    }.each do |path, expected|
      if expected
        assert_equal expected, Mutineer::Pairing.pack_split(path), path
      else
        assert_nil Mutineer::Pairing.pack_split(path), path
      end
    end
  end

  # --- #554 a folder source leaves out test folders ---------------------------

  # The tree of the rule table in the 11-E plan (AE10).
  RULE_TREE = %w[lib/x.rb test/a_test.rb packs/catalog/app/models/item.rb packs/catalog/test/models/item_test.rb
                 packs/catalog/test/lib/x_test.rb packs/catalog/spec/support/x.rb packs/a/test/app/models/x.rb
                 packs/b/app/y.rb packs/b/test/app/models/x.rb gems/calc/lib/calc.rb gems/calc/test/calc_test.rb
                 lib/foo/test/test_app.rb lib/foo/lib/z.rb lib/cmd/app/a.rb lib/cmd/test/test_command.rb
                 app/a.rb app/lib/b.rb app/test/runner.rb app/models/test/result.rb test.rb].freeze

  # AE10: one row per case of the rule, with the folder the search starts under.
  def test_test_folder_path_follows_the_rule_table
    rows = {
      ["test/a_test.rb", ""] => true,
      ["test/a_test.rb", "test"] => false,
      ["packs/catalog/test/models/item_test.rb", "packs"] => true,
      ["packs/catalog/spec/support/x.rb", "packs/catalog"] => true,
      ["packs/catalog/test/lib/x_test.rb", "packs"] => true,
      ["packs/catalog/test/models/item_test.rb", "packs/catalog/test"] => false,
      ["packs/catalog/app/models/item.rb", "packs"] => false,
      ["packs/a/test/app/models/x.rb", "packs"] => false,
      ["packs/b/test/app/models/x.rb", "packs"] => true,
      ["gems/calc/test/calc_test.rb", "gems"] => true,
      ["lib/foo/test/test_app.rb", "lib"] => false,
      ["lib/cmd/test/test_command.rb", "lib"] => false,
      ["app/test/runner.rb", "app"] => false,
      ["app/models/test/result.rb", "app"] => false,
      ["test.rb", ""] => false
    }
    with_tree(*RULE_TREE) do |root|
      rows.each do |(rel, below), want|
        assert_equal want, Mutineer::Pairing.test_folder_path?(rel, root, below: below), "#{rel} below #{below.inspect}"
      end
    end
  end

  def packs_fixture = File.expand_path("fixtures/packs_layout", __dir__)

  # --- #644: a source pattern ---------------------------------------------

  PATTERN_TREE = %w[lib/calc.rb lib/calm.rb lib/data.yml lib/deep/er/more.rb app/user.rb
                    test/calc_test.rb test/deep/more_test.rb].freeze

  # The sources of the patterns, the files left out, and the count by pattern.
  def expand_patterns(root, *args, **options)
    out = []
    globs = {}
    got = Mutineer::Pairing.expand_sources(args, project_root: root, left_out: out, globs: globs, **options)
    [got, out, globs]
  end

  def test_a_source_pattern_matches_every_depth_sorted_and_relative
    with_tree(*PATTERN_TREE) do |root|
      {
        "lib/**/*.rb" => %w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb],
        "./lib/**/*.rb" => %w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb],
        "lib/cal?.rb" => %w[lib/calc.rb lib/calm.rb],
        "lib/cal[c].rb" => %w[lib/calc.rb],
        "{lib,app}/**/{more,user}.rb" => %w[app/user.rb lib/deep/er/more.rb],
        # A matched folder gives its .rb files; lib/data.yml is not one.
        "lib/*" => %w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb],
        # A folder and the files in it match, and each file counts once.
        "lib/**/*" => %w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb],
        # `Dir.glob("**/", base: dir)` also returns "/", which is outside the head.
        "lib/**/" => %w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb]
      }.each do |pattern, files|
        assert_equal [files, [], { pattern => files.size }], expand_patterns(root, pattern), pattern
      end
      absolute = File.join(root, "lib/**/*.rb")
      assert_equal [%w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb], [], { absolute => 3 }],
                   expand_patterns(root, absolute)
      assert_equal %w[lib/calc.rb lib/calm.rb lib/deep/er/more.rb], expand_patterns(root, "lib", "lib/**/*.rb").first
      assert_equal 6, expand_patterns(root, "**/").last["**/"]
    end
  end

  def test_a_source_pattern_outside_the_root_gives_the_paths_its_folder_gives
    with_tree("proj/lib/a.rb", "gem/lib/b.rb", "gem/test/b_test.rb") do |dir|
      root = File.join(dir, "proj")
      folder = []
      files = Mutineer::Pairing.expand_sources(["../gem"], project_root: root, left_out: folder)
      assert_equal 1, files.size
      assert_equal [files, folder, { "../gem/**/*.rb" => 2 }], expand_patterns(root, "../gem/**/*.rb")
    end
  end

  def test_a_brace_part_outside_the_head_of_a_source_pattern_is_read_on_its_own
    with_tree("proj/lib/a.rb", "proj/app/c.rb", "proj/test/a_test.rb", "gem/lib/b.rb", "gem/test/b_test.rb") do |dir|
      root = File.join(dir, "proj")
      gem_files, gem_tests = expand_patterns(root, "../gem/**/*.rb")
      assert_equal [1, 1], [gem_files.size, gem_tests.size]
      assert_equal [["lib/a.rb", *gem_files], gem_tests, { "{lib,../gem}/**/*.rb" => 3 }],
                   expand_patterns(root, "{lib,../gem}/**/*.rb")

      absolute = "{#{root}/lib,app}/*.rb"
      assert_equal [%w[app/c.rb lib/a.rb], [], { absolute => 2 }], expand_patterns(root, absolute)
      # A part below the head keeps the head as its boundary.
      assert_equal [%w[lib/a.rb], %w[test/a_test.rb], { "{lib,test}/**/*.rb" => 2 }],
                   expand_patterns(root, "{lib,test}/**/*.rb")
    end
  end

  def test_a_source_pattern_reads_an_escape_in_its_literal_head_as_a_glob_does
    with_tree("my lib/a.rb", "my lib/c[d]/x.rb", "lib/x,y/q.rb") do |root|
      { "my\\ lib/*.rb" => ["my lib/a.rb"],
        "lib/{x\\,y,z}/*.rb" => ["lib/x,y/q.rb"],
        "my\\ lib/c\\[d\\]/*.rb" => ["my lib/c[d]/x.rb"] }.each do |pattern, files|
        assert_equal [files, [], { pattern => 1 }], expand_patterns(root, pattern), pattern
      end
    end
  end

  def test_an_existing_path_with_a_mark_in_its_name_is_not_a_pattern
    with_tree("lib/a[b].rb", "lib/ab.rb", "lib/c[d]/x.rb", "lib/cd/y.rb") do |root|
      assert_equal [["lib/a[b].rb"], [], {}], expand_patterns(root, "lib/a[b].rb")
      assert_equal [["lib/c[d]/x.rb"], [], {}], expand_patterns(root, "lib/c[d]")
    end
  end

  def test_a_source_pattern_follows_the_test_folder_rule_of_its_literal_head
    with_tree(*PATTERN_TREE) do |root|
      tests = %w[test/calc_test.rb test/deep/more_test.rb]
      sources = %w[app/user.rb lib/calc.rb lib/calm.rb lib/deep/er/more.rb]
      # `*` matches the folder test, but its head is the root.
      ["**/*.rb", "*"].each do |pattern|
        assert_equal [sources, tests, { pattern => 6 }], expand_patterns(root, pattern), pattern
      end
      assert_equal [tests, [], { "test/**/*.rb" => 2 }], expand_patterns(root, "test/**/*.rb")
      assert_equal (sources + tests).sort, Mutineer::Pairing.expand_sources(["**/*.rb"], project_root: root)
      # A typed file stays when a pattern leaves it out.
      got, out, = expand_patterns(root, "**/*.rb", "test/calc_test.rb")
      assert_includes got, "test/calc_test.rb"
      assert_equal ["test/deep/more_test.rb"], out
    end
    # A folder of the --test list is a test folder for a pattern too (#599).
    with_tree("lib/a.rb", "tests/helper.rb") do |root|
      assert_equal [["lib/a.rb"], ["tests/helper.rb"], { "**/*.rb" => 2 }],
                   expand_patterns(root, "**/*.rb", tests: ["tests"])
    end
  end

  def test_a_source_pattern_with_no_rb_file_counts_zero
    with_tree("lib/data.yml", "bin/tool") do |root|
      ["lib/*", "bin/*", "nope/**/*.rb"].each do |pattern|
        assert_equal [[], [], { pattern => 0 }], expand_patterns(root, pattern), pattern
      end
      assert_equal [["lib/nope.rb"], [], {}], expand_patterns(root, "lib/nope.rb")
    end
  end

  # AE6, AE8, AE14, AE16 on the repository fixture.
  def test_expand_sources_leaves_out_a_pack_test_folder_only_with_left_out
    root = packs_fixture
    out = []
    got = Mutineer::Pairing.expand_sources(["packs"], project_root: root, left_out: out)
    assert_equal %w[packs/billing/app/models/invoice.rb packs/catalog/app/models/item.rb], got
    assert_equal ["packs/catalog/test/models/item_test.rb"], out

    out = []
    assert_equal ["packs/catalog/test/models/item_test.rb"],
                 Mutineer::Pairing.expand_sources(["packs/catalog/test"], project_root: root, left_out: out)
    assert_empty out, "a typed test folder keeps its files (AE8)"

    out = []
    got = Mutineer::Pairing.expand_sources(["packs", "packs/catalog/test"], project_root: root, left_out: out)
    assert_includes got, "packs/catalog/test/models/item_test.rb"
    assert_empty out, "a file a later argument kept is not left out (AE14)"

    out = []
    Mutineer::Pairing.expand_sources(["packs", "packs/catalog"], project_root: root, left_out: out)
    assert_equal ["packs/catalog/test/models/item_test.rb"], out, "each left-out file is named once (AE14)"

    assert_includes Mutineer::Pairing.expand_sources(["packs"], project_root: root),
                    "packs/catalog/test/models/item_test.rb", "without left_out: the list of 1.10.0 (AE16)"
  end

  # The project root in each spelling, and through a symlink, leaves out its
  # top-level test folder. A typed file inside a test folder stays.
  def test_expand_sources_leaves_out_the_root_test_folder_in_every_spelling
    with_tree("lib/calc.rb", "test/calc_test.rb") do |root|
      File.symlink(root, "#{root}-link")
      begin
        [".", root, File.realpath(root), "lib/..", "#{root}-link"].each do |arg|
          out = []
          assert_equal ["lib/calc.rb"], Mutineer::Pairing.expand_sources([arg], project_root: root, left_out: out), arg
          assert_equal ["test/calc_test.rb"], out, arg
        end
        out = []
        assert_equal ["test/calc_test.rb"],
                     Mutineer::Pairing.expand_sources(["test/calc_test.rb"], project_root: root, left_out: out)
        assert_empty out
      ensure
        File.unlink("#{root}-link")
      end
    end
  end

  # The folder rules also apply through a symlinked parent and outside the project.
  def test_expand_sources_filters_a_symlinked_parent_and_an_external_folder
    with_tree("real/proj/gems/c/lib/c.rb", "real/proj/gems/c/test/c_test.rb",
              "other/lib/o.rb", "other/test/o_test.rb") do |dir|
      File.symlink(File.join(dir, "real"), File.join(dir, "link"))
      root = File.join(File.realpath(dir), "real/proj")
      out = []
      got = Mutineer::Pairing.expand_sources([File.join(dir, "link/proj/gems")], project_root: root, left_out: out)
      assert_equal ["gems/c/lib/c.rb"], got
      assert_equal ["gems/c/test/c_test.rb"], out

      out = []
      got = Mutineer::Pairing.expand_sources([File.join(dir, "other")], project_root: root, left_out: out)
      assert_equal [File.join(dir, "other/lib/o.rb")], got
      assert_equal [File.join(dir, "other/test/o_test.rb")], out
    end
  end

  # Resolve the test list from the project, but match folders within each source.
  def test_external_test_list_folders_are_scoped_to_the_typed_folder
    with_tree("project/app.rb", "one/tests/a.rb", "one/tests/helper.rb", "two/tests/b.rb") do |dir|
      root = File.join(dir, "project")
      File.symlink("one", File.join(dir, "link"))
      ["../one/tests", "../one/tests/a.rb", "../one/[t]ests/*.rb", "../o*/tests/a.rb",
       File.join(dir, "o*/tests/a.rb")].each do |test|
        out = []
        got = Mutineer::Pairing.expand_sources(["../one", "../link", "../two", "../link/tests/a.rb"],
                                               project_root: root, left_out: out, tests: [test])
        assert_equal [File.join(dir, "two/tests/b.rb"), "../link/tests/a.rb"], got, test
        assert_equal [File.join(dir, "one/tests/helper.rb")], out, test
      end
    end
  end

  # Below an outside `lib`, `test` is a namespace, as inside the project. A test
  # folder that the list names is still left out.
  def test_external_folder_inside_lib_keeps_its_test_namespace
    with_tree("project/app.rb", "gem/lib/cmd/app/a.rb", "gem/lib/cmd/test/b.rb") do |dir|
      root = File.join(dir, "project")
      both = %w[app/a.rb test/b.rb].map { |f| File.join(dir, "gem/lib/cmd", f) }
      ["../gem/lib", "../gem/lib/cmd"].each do |source|
        out = []
        assert_equal both, Mutineer::Pairing.expand_sources([source], project_root: root, left_out: out), source
        assert_empty out
        got = Mutineer::Pairing.expand_sources([source], project_root: root, left_out: out, tests: ["../gem/lib/cmd/test"])
        assert_equal both.take(1), got, source
        assert_equal both.drop(1), out, source
      end
    end
  end

  # A typed file keeps its spelling even when the folder lists it by absolute path.
  def test_external_file_under_home_is_not_counted_as_left_out
    with_tree("project/app.rb", "other/lib/o.rb", "other/test/o_test.rb") do |dir|
      home = ENV["HOME"]
      begin
        ENV["HOME"] = dir
        out = []
        got = Mutineer::Pairing.expand_sources(["../other", "~/other/test/o_test.rb"],
                                               project_root: File.join(dir, "project"), left_out: out)
        assert_equal [File.join(dir, "other/lib/o.rb"), "~/other/test/o_test.rb"], got
        assert_empty out
      ensure
        ENV["HOME"] = home
      end
    end
  end

  # "Test the rule, not the example": over every fixture project with an app
  # or lib folder at its top, the rule leaves out only files under a test or
  # spec segment, and keeps no file of the top-level test or spec folder.
  def test_expand_sources_rule_over_every_fixture_project
    projects = Dir[File.expand_path("fixtures/*/", __dir__)].select do |dir|
      %w[app lib].any? { |d| File.directory?(File.join(dir, d)) }
    end
    refute_empty projects
    projects.each do |root|
      out = []
      got = Mutineer::Pairing.expand_sources(["."], project_root: root, left_out: out)
      assert out.all? { |rel| rel.split("/")[0...-1].intersect?(%w[test spec]) }, "#{root}: #{out.inspect}"
      refute got.any? { |rel| rel.match?(%r{\A(test|spec)/}) }, "#{root}: #{got.inspect}"
    end
  end

  # U4: the guard flags a test_*.rb file inside a test folder, inside the root only.
  def test_given_as_source_flags_a_test_prefixed_file_in_a_test_folder
    with_tree(*RULE_TREE, "packs/catalog/test/models/test_item.rb", "packs/b/test/app/models/test_runner.rb") do |root|
      assert flagged?("packs/catalog/test/models/test_item.rb", [], root: root)
      assert flagged?("packs/b/test/app/models/test_runner.rb", [], root: root)
      refute flagged?("lib/foo/test/test_app.rb", [], root: root)
    end
    with_tree("proj/lib/a.rb", "other/lib/b.rb", "other/test/test_a.rb") do |dir|
      root = File.join(dir, "proj")
      refute flagged?("../other/test/test_a.rb", [], root: root)
      refute flagged?(File.join(dir, "other/test/test_a.rb"), [], root: root)
    end
  end

  # --- #599 a --test path names its test folders -----------------------------

  # A folder that the test list marks counts wherever it is, matched by its
  # full path, and a typed folder still keeps its files.
  def test_test_folder_path_takes_a_test_list_folder
    rows = {
      ["tests/helper.rb", "", ["tests"]] => true,
      ["tests/helper.rb", "", []] => false,
      ["tests/helper.rb", "tests", ["tests"]] => false,
      ["lib/foo/test/test_app.rb", "lib", ["lib/foo/test"]] => true,
      ["lib/foo/test/test_app.rb", "lib", []] => false,
      ["lib/rails/commands/test/test_command.rb", "", ["test"]] => false,
      ["lib/x.rb", "", ["tests"]] => false
    }
    with_tree("tests/helper.rb", "lib/foo/test/test_app.rb", "lib/rails/commands/test/test_command.rb",
              "lib/x.rb") do |root|
      rows.each do |(rel, below, folders), want|
        got = Mutineer::Pairing.test_folder_path?(rel, root, below: below, test_folders: folders)
        assert_equal want, got, "#{rel} below #{below.inspect} with #{folders.inspect}"
      end
    end
  end

  def test_test_list_folders_names_only_test_spec_and_tests_folders
    Dir.mktmpdir("mutineer-pair") do |dir|
      %w[proj/tests/unit/a_test.rb proj/test/fixtures/spec/x_spec.rb proj/lib/a_test.rb proj/lib/foo/test/test_app.rb
         proj/packs/a/tests/x_test.rb proj/c[1]/tests/a_test.rb proj/c1/tests/a_test.rb proj/c{x}/tests/a_test.rb
         proj/c*/tests/a_test.rb proj/c?/tests/a_test.rb proj/test/b_test.rb proj/packs/b/tests/test_helper.rb
         proj/packs/c/tests/support/h.rb proj/café/tests/a_test.rb proj/~/tests/a_test.rb
         other/test/a_test.rb].each do |rel|
        FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
        FileUtils.touch(File.join(dir, rel))
      end
      root = File.realpath(File.join(dir, "proj"))
      File.symlink("tests", File.join(root, "t"))
      rows = {
        ["t"] => ["tests"],
        ["t/unit/a_test.rb"] => ["tests"],
        ["tests/unit/a_test.rb"] => ["tests"],
        ["tests"] => ["tests"],
        ["test/fixtures/spec/x_spec.rb"] => ["test", "test/fixtures/spec"],
        ["tests/**/*_test.rb"] => ["tests"],
        # packs/b/tests holds only a helper, so the glob does not name it.
        ["packs/*/tests/**/*_test.rb"] => ["packs/a/tests"],
        ["**/*_test.rb"] => [],
        # A real folder whose name holds a glob character is that folder, not a glob.
        ["c[1]/tests/a_test.rb"] => ["c[1]/tests"],
        ["c{x}/tests"] => ["c{x}/tests"],
        ["c*/tests"] => ["c*/tests"],
        ["c?/tests/a_test.rb"] => ["c?/tests"],
        ["c[12]/tests/**/*_test.rb"] => ["c1/tests"],
        # A glob value is a glob through every folder, as expand_test reads it, even when c[1] exists.
        ["c[1]/tests/**/*_test.rb"] => ["c1/tests"],
        # A glob names only a folder that holds a file the whole glob matches, so not lib/foo/test.
        ["**/test/**/*_test.rb"] => ["test"],
        ["*/tests/*_test.rb"] => ["c[1]/tests", "c1/tests", "c{x}/tests", "c*/tests", "c?/tests", "café/tests",
                                  "~/tests"],
        # A matched subfolder is not a file of the glob, so packs/c/tests (only support/h.rb) is not named.
        ["packs/*/tests/*"] => ["packs/a/tests", "packs/b/tests"],
        # A brace spells the folder name too.
        ["packs/*/{test,tests}/**/*_test.rb"] => ["packs/a/tests"],
        # A bracket class spells it too; a `?` segment does not (#710).
        ["[t]ests/**/*_test.rb"] => ["tests"],
        ["?ests/**/*_test.rb"] => [],
        ["?ests/{unit,x}/*_test.rb"] => [],
        # A brace can hold a slash, and another brace (#750).
        ["{tests,spec/unit}/**/*_test.rb"] => ["tests"],
        ["{lib,tests/unit}/*_test.rb"] => ["tests"],
        ["{lib,{spec,tests/unit}}/*_test.rb"] => ["tests"],
        # packs/b/tests holds only a helper, so this part names nothing.
        ["{packs/b/tests,tests/unit}/*_test.rb"] => ["tests"],
        # Each part names only a folder of its own files: the first part matches no file.
        ["{packs/*/tests/none,packs/**}/*_test.rb"] => [],
        # A glob through a symlink names the folder the symlink points at.
        ["t/**/*_test.rb"] => ["tests"],
        ["caf*/tests/*_test.rb"] => ["café/tests"],
        ["café/tests"] => ["café/tests"],
        ["./~/tests"] => ["~/tests"],
        ["**/tests/unit/*_test.rb"] => ["tests"],
        ["**/spec/*_spec.rb"] => ["test/fixtures/spec"],
        ["lib/a_test.rb"] => [],
        ["lib"] => [],
        ["../other/test/a_test.rb"] => [],
        ["../nope/test/a_test.rb"] => []
      }
      rows.each do |list, want|
        assert_equal want.to_set, Mutineer::Pairing.test_list_folders(list, root, [root]), list.inspect
      end
    end
  end

  def test_expand_sources_leaves_out_a_test_list_folder_only_with_left_out
    with_tree("lib/calc.rb", "tests/calc_test.rb", "tests/test_helper.rb") do |root|
      all = %w[lib/calc.rb tests/calc_test.rb tests/test_helper.rb]
      out = []
      assert_equal ["lib/calc.rb"],
                   Mutineer::Pairing.expand_sources(["."], project_root: root, left_out: out, tests: ["tests"])
      assert_equal %w[tests/calc_test.rb tests/test_helper.rb], out.sort

      out = []
      assert_equal all, Mutineer::Pairing.expand_sources(["."], project_root: root, left_out: out, tests: [])
      assert_empty out

      assert_equal all, Mutineer::Pairing.expand_sources(["."], project_root: root, tests: ["tests"]),
                   "without left_out (migrate) the rule is off"

      out = []
      got = Mutineer::Pairing.expand_sources([".", "tests"], project_root: root, left_out: out, tests: ["tests"])
      assert_equal all, got.sort, "a typed folder keeps its files"
      assert_empty out
    end
  end
end
