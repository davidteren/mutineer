# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "set"
require "tmpdir"

# The old-to-new id map and the text rewrite. No process, no tests run.
class MigrateTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  # Each old id from the calculator fixture maps to that mutant's new id.
  def test_fixture_source_maps_each_old_id_to_its_new_id
    path = File.join(ROOT, "test/fixtures/calculator.rb")
    config = Mutineer::Config.new(sources: [path], project_root: ROOT, operators: ["arithmetic"])
    current, old_to_new = Mutineer::Migrate.id_maps(config)
    source = File.read(path)
    found = 0
    Mutineer::Project.discover([path]).each do |subject|
      mutations = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source)
      next if mutations.empty?

      news = Mutineer::MutantId.for_subject(subject, source, mutations, path: "test/fixtures/calculator.rb")
      olds = Mutineer::MutantId.legacy_for_subject(subject, source, mutations, path: "test/fixtures/calculator.rb")
      news.zip(olds) do |new_id, old_id|
        found += 1
        assert_equal [new_id], old_to_new[old_id]
        assert_includes current, new_id
      end
    end
    assert_operator found, :>, 0
    assert_equal found, old_to_new.size
  end

  # #275: literal_mutation and string_literal both turn "hi" into "", so the
  # string_literal copy is dropped. Its id stays current, so migrate keeps an
  # ignore entry for it and maps its old-format id to it.
  def test_a_dropped_copy_id_is_still_current
    Dir.mktmpdir("mutineer-migrate") do |root|
      path = File.join(root, "str.rb")
      File.write(path, "class Str\n  def a\n    \"hi\"\n  end\nend\n")
      only = Mutineer::Config.new(sources: [path], project_root: root)
      extras = Mutineer::JobPlan.collect_jobs(only, Mutineer::MutatorRegistry.resolve(%w[string_literal])).last
      new_id, old_id = extras[:id_map].first
      config = Mutineer::Config.new(sources: [path], project_root: root,
                                    operators: %w[literal_mutation string_literal])
      jobs, _ignored, _source_map, combined = Mutineer::JobPlan.collect_jobs(
        config, Mutineer::MutatorRegistry.resolve(%w[literal_mutation string_literal])
      )
      assert_equal 1, jobs.size
      assert_equal 1, combined[:id_map].size
      assert_equal [new_id], combined[:dropped_id_map].keys
      current, old_to_new = Mutineer::Migrate.id_maps(config)
      assert_includes current, new_id
      assert_equal [new_id], old_to_new[old_id]
      assert_empty Mutineer::Migrate.rewrite("ignore:\n  - #{new_id}\n", current, old_to_new).unmapped
    end
  end

  # #688: the 1.x id of a `" "` mutant hashed an empty token. Migrate still finds
  # it, also after an empty string in the same method.
  def test_the_1_x_id_of_a_whitespace_only_string_maps_to_its_new_id
    Dir.mktmpdir("mutineer-migrate") do |root|
      path = File.join(root, "sep.rb")
      File.write(path, "class Sep\n  def a\n    [\"\", \" \"]\n  end\nend\n")
      config = Mutineer::Config.new(sources: [path], project_root: root, operators: %w[string_literal])
      old_id = Digest::SHA256.hexdigest(["sep.rb", "Sep#a", "string_literal", "", 1].join("\x00"))[0, 12]
      new_id = Digest::SHA256.hexdigest([3, "sep.rb", "Sep#a", "string_literal", " ", 0].join("\x00"))[0, 12]
      current, old_to_new = Mutineer::Migrate.id_maps(config)
      rewritten = Mutineer::Migrate.rewrite("ignore:\n  - #{old_id}\n", current, old_to_new)
      assert_equal "ignore:\n  - #{new_id}\n", rewritten.text
      assert_empty rewritten.unmapped
    end
  end

  # #159, #275: literal_mutation turns `0` into `1` twice, and one copy is
  # dropped. An ignore list that names both copies' ids maps with no leftovers.
  def test_both_copies_of_a_repeated_edit_stay_current
    Dir.mktmpdir("mutineer-migrate") do |root|
      path = File.join(root, "zero.rb")
      File.write(path, "class Zero\n  def a\n    0\n  end\nend\n")
      config = Mutineer::Config.new(sources: [path], project_root: root, operators: %w[literal_mutation])
      extras = Mutineer::JobPlan.collect_jobs(config, Mutineer::MutatorRegistry.resolve(%w[literal_mutation])).last
      ids = extras[:id_map].keys + extras[:dropped_id_map].keys
      assert_equal 2, ids.uniq.size
      current, old_to_new = Mutineer::Migrate.id_maps(config)
      text = "ignore:\n#{ids.map { |id| "  - #{id}\n" }.join}"
      assert_empty Mutineer::Migrate.rewrite(text, current, old_to_new).unmapped
    end
  end

  # #303: with LANG unset Ruby reads files as US-ASCII. migrate must still
  # rewrite a .mutineer.yml that holds a non-ASCII reason.
  def test_migrate_rewrites_a_non_ascii_config_under_an_ascii_locale
    path = File.join(ROOT, "test/fixtures/calculator.rb")
    config = Mutineer::Config.new(sources: [path], project_root: ROOT, operators: ["arithmetic"])
    old, new_ids = Mutineer::Migrate.id_maps(config).last.first
    Dir.mktmpdir("mutineer-migrate") do |dir|
      yml = File.join(dir, ".mutineer.yml")
      File.write(yml, "ignore:\n  - id: #{old}\n    reason: caf\u00e9\n")
      exit_status = with_ascii_default_external do
        capture_io { Mutineer::CLI.migrate(config, yml) }
      rescue SystemExit => e
        e.status
      end
      assert_equal 0, exit_status
      assert_equal "ignore:\n  - id: #{new_ids.first}\n    reason: caf\u00e9\n", File.read(yml, encoding: "UTF-8")
    end
  end

  # A bare id is still replaced by every new id its map names. A 1.x id maps
  # to one mutant, so this map is built by hand.
  def test_a_bare_old_id_that_maps_to_several_new_ids_writes_each
    text = "ignore:\n  - 9674cba5e1d5 # both\n"
    current = Set["578810d327ab", "b62046f8dc02"]
    old_to_new = { "9674cba5e1d5" => %w[578810d327ab b62046f8dc02] }
    outcome = Mutineer::Migrate.rewrite(text, current, old_to_new)
    assert_equal "ignore:\n  - 578810d327ab # both\n  - b62046f8dc02\n", outcome.text
    assert_equal [["9674cba5e1d5", %w[578810d327ab b62046f8dc02]]], outcome.replacements.map { |r| [r.old_id, r.new_ids] }
  end

  # A mapping holds one id. The rewrite still reports a hand split when a
  # map names several new ids for one old id (#679). A 1.x id maps to one
  # mutant, so two files no longer share one.
  def test_a_mapping_whose_old_id_maps_to_several_new_ids_is_left_for_a_hand_split
    text = "ignore:\n  - id: 9674cba5e1d5\n    reason: same either way\n"
    current = Set["578810d327ab", "b62046f8dc02"]
    old_to_new = { "9674cba5e1d5" => %w[578810d327ab b62046f8dc02] }
    outcome = Mutineer::Migrate.rewrite(text, current, old_to_new)
    assert_equal text, outcome.text
    assert_equal [["9674cba5e1d5", %w[578810d327ab b62046f8dc02]]], outcome.split.map { |r| [r.old_id, r.new_ids] }
    assert_empty outcome.replacements
  end

  # A method renamed since the id was stored matches nothing. The id stays.
  def test_an_id_from_a_renamed_method_is_unmapped
    text = "ignore:\n  - 0123456789ab # renamed\n"
    outcome = Mutineer::Migrate.rewrite(text, Set.new, {})
    assert_equal ["0123456789ab"], outcome.unmapped
    assert_equal text, outcome.text
    assert_empty outcome.replacements
  end

  def test_rewrite_keeps_comments_other_keys_and_is_idempotent
    current = Set["bbbbbbbbbbbb"]
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    text = "# aaaaaaaaaaaa stays\nbaseline: aaaaaaaaaaaa\nignore:\n  - \"aaaaaaaaaaaa\" # add\n  - bbbbbbbbbbbb\nops: 1\n"
    once = Mutineer::Migrate.rewrite(text, current, old_to_new)
    assert_equal "# aaaaaaaaaaaa stays\nbaseline: aaaaaaaaaaaa\nignore:\n  - \"bbbbbbbbbbbb\" # add\n  - bbbbbbbbbbbb\nops: 1\n", once.text
    twice = Mutineer::Migrate.rewrite(once.text, current, old_to_new)
    assert_equal once.text, twice.text
    assert_empty twice.replacements
    assert_empty twice.unmapped
  end

  def test_flow_list_and_column_zero_item_are_rewritten
    current = Set.new
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    flow = Mutineer::Migrate.rewrite("ignore: [aaaaaaaaaaaa, cccccccccccc] # note\n", current, old_to_new)
    assert_equal "ignore: [bbbbbbbbbbbb, cccccccccccc] # note\n", flow.text
    assert_equal ["cccccccccccc"], flow.unmapped

    block = Mutineer::Migrate.rewrite("ignore:\n- aaaaaaaaaaaa\nthreshold: 0\n", current, old_to_new)
    assert_equal "ignore:\n- bbbbbbbbbbbb\nthreshold: 0\n", block.text
  end

  # A `{ id:, reason: }` entry (plan 007) keeps its reason; only the id
  # changes, in block form, flow form, or with the id after the reason.
  def test_mapping_entry_id_is_rewritten_and_its_reason_kept
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    {
      "ignore:\n  - id: aaaaaaaaaaaa\n    reason: later\n" => "ignore:\n  - id: bbbbbbbbbbbb\n    reason: later\n",
      "ignore:\n  - { id: \"aaaaaaaaaaaa\", reason: x }\n" => "ignore:\n  - { id: \"bbbbbbbbbbbb\", reason: x }\n",
      "ignore:\n  - reason: later\n    id: aaaaaaaaaaaa\n" => "ignore:\n  - reason: later\n    id: bbbbbbbbbbbb\n"
    }.each do |text, want|
      outcome = Mutineer::Migrate.rewrite(text, Set.new, old_to_new)
      assert_equal want, outcome.text, text
      assert_equal ["aaaaaaaaaaaa"], outcome.replacements.map(&:old_id)
      assert_empty outcome.unmapped
    end
  end

  # cubic on #241: comments and reason text are never ids, and a mapping
  # inside an inline ignore: [...] list is rewritten too.
  def test_mapping_rewrite_skips_comments_and_reason_text_and_covers_inline_lists
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"], "cccccccccccc" => ["dddddddddddd"] }
    {
      "ignore:\n  # - id: cccccccccccc\n  - id: aaaaaaaaaaaa\n" =>
        "ignore:\n  # - id: cccccccccccc\n  - id: bbbbbbbbbbbb\n",
      "ignore:\n  - id: aaaaaaaaaaaa\n    reason: \"dup of id: cccccccccccc\"\n" =>
        "ignore:\n  - id: bbbbbbbbbbbb\n    reason: \"dup of id: cccccccccccc\"\n",
      "ignore:\n  - { reason: \"see id: cccccccccccc\", id: aaaaaaaaaaaa }\n" =>
        "ignore:\n  - { reason: \"see id: cccccccccccc\", id: bbbbbbbbbbbb }\n",
      "ignore: [{ id: aaaaaaaaaaaa, reason: x }, cccccccccccc]\n" =>
        "ignore: [{ id: bbbbbbbbbbbb, reason: x }, dddddddddddd]\n"
    }.each do |text, want|
      outcome = Mutineer::Migrate.rewrite(text, Set.new, old_to_new)
      assert_equal want, outcome.text, text
      assert_empty outcome.unmapped, text
    end
  end

  # cubic on #241: shapes the line edit cannot handle are refused (exit 2),
  # never left silently. An all-digit id is read as Config reads it.
  def test_unsupported_mapping_shapes_are_refused_not_skipped
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"], "123456789012" => ["cccccccccccc"] }
    [
      "ignore:\n  - { id: aaaaaaaaaaaa,\n      reason: x }\n",
      "ignore:\n  - \"id\": aaaaaaaaaaaa\n    reason: x\n",
      "ignore:\n  - id: bbbbbbbbbbbb\n    reason: |\n      id: aaaaaaaaaaaa\n"
    ].each do |text|
      assert_raises(ArgumentError, text) { Mutineer::Migrate.rewrite(text, Set.new, old_to_new) }
    end

    digits = "ignore:\n  - { id: 123456789012, reason: x }\n"
    assert_equal "ignore:\n  - { id: cccccccccccc, reason: x }\n",
                 Mutineer::Migrate.rewrite(digits, Set.new, old_to_new).text
  end

  # The read-back refuses a result that is not valid YAML.
  def test_a_rewrite_that_is_not_valid_yaml_is_refused
    Mutineer::Migrate.stub(:rewrite_block, ->(*) { ["  - [unclosed\n"] }) do
      assert_raises(ArgumentError) do
        Mutineer::Migrate.rewrite("ignore:\n  - aaaaaaaaaaaa\n", Set.new, { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] })
      end
    end
  end

  # A reason that repeats the id after a comma is still text: only the key
  # position changes. A mapping with the id key twice is refused, not guessed.
  def test_flow_mapping_id_key_is_found_exactly_or_refused
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    text = "ignore:\n  - { id: aaaaaaaaaaaa, reason: \"x, id: aaaaaaaaaaaa\" }\n"
    assert_equal "ignore:\n  - { id: bbbbbbbbbbbb, reason: \"x, id: aaaaaaaaaaaa\" }\n",
                 Mutineer::Migrate.rewrite(text, Set.new, old_to_new).text

    twice = "ignore:\n  - { id: aaaaaaaaaaaa, reason: x, id: aaaaaaaaaaaa }\n"
    error = assert_raises(ArgumentError) { Mutineer::Migrate.rewrite(twice, Set.new, old_to_new) }
    assert_includes error.message, "not supported"
  end

  # A flow list may put each id on its own line. The whole id changes, and a
  # second run does not change the file again.
  def test_a_multiline_flow_list_rewrites_whole_ids
    current = Set.new
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"], "dddddddddddd" => ["eeeeeeeeeeee"] }
    text = "ignore: [\n  aaaaaaaaaaaa,\n  \"dddddddddddd\", # keep\n  cccccccccccc\n]\n"
    outcome = Mutineer::Migrate.rewrite(text, current, old_to_new)
    assert_equal "ignore: [\n  bbbbbbbbbbbb,\n  \"eeeeeeeeeeee\", # keep\n  cccccccccccc\n]\n", outcome.text
    assert_equal ["cccccccccccc"], outcome.unmapped
    assert_equal %w[aaaaaaaaaaaa dddddddddddd], outcome.replacements.map(&:old_id)

    again = Mutineer::Migrate.rewrite(outcome.text, Set["bbbbbbbbbbbb", "eeeeeeeeeeee"], {})
    assert_equal outcome.text, again.text
    assert_empty again.replacements

    one = Mutineer::Migrate.rewrite("ignore: [\n  aaaaaaaaaaaa\n]\n", current, old_to_new)
    assert_equal "ignore: [\n  bbbbbbbbbbbb\n]\n", one.text

    many = Mutineer::Migrate.rewrite(
      "ignore: ['aaaaaaaaaaaa']\n", Set.new, { "aaaaaaaaaaaa" => %w[bbbbbbbbbbbb cccccccccccc] }
    )
    assert_equal "ignore: ['bbbbbbbbbbbb', 'cccccccccccc']\n", many.text

    noted = Mutineer::Migrate.rewrite("ignore: [\n  aaaaaaaaaaaa # keep\n]\n", current, old_to_new)
    assert_equal "ignore: [\n  bbbbbbbbbbbb # keep\n]\n", noted.text

    spaced = Mutineer::Migrate.rewrite("ignore: [ aaaaaaaaaaaa ]\n", current, old_to_new)
    assert_equal "ignore: [ bbbbbbbbbbbb ]\n", spaced.text
  end

  # An old id inside a longer scalar is not that scalar. A braced entry is
  # not a bare id either, even when its text contains a bracket.
  def test_a_flow_scalar_keeps_an_id_that_is_only_part_of_the_text
    current = Set.new
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    text = "ignore: [aaaaaaaaaaaa, \"note aaaaaaaaaaaa\", 'also aaaaaaaaaaaa', xxaaaaaaaaaaaayy]\n"
    outcome = Mutineer::Migrate.rewrite(text, current, old_to_new)
    assert_equal "ignore: [bbbbbbbbbbbb, \"note aaaaaaaaaaaa\", 'also aaaaaaaaaaaa', xxaaaaaaaaaaaayy]\n",
                 outcome.text
    assert_equal ["aaaaaaaaaaaa"], outcome.replacements.map(&:old_id)
    assert_empty outcome.unmapped

    braced = "ignore: [aaaaaaaaaaaa, {note: \"] aaaaaaaaaaaa\"}]\n"
    outcome = Mutineer::Migrate.rewrite(braced, current, old_to_new)
    assert_equal "ignore: [bbbbbbbbbbbb, {note: \"] aaaaaaaaaaaa\"}]\n", outcome.text
  end

  # A shape this rewrite cannot read must fail, not exit as if the ids moved.
  def test_an_unsafe_flow_list_is_rejected
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    {
      "ignore: [\n  aaaaaaaaaaaa,\n" => "closing",
      "ignore: [[aaaaaaaaaaaa]]\n" => "not supported",
      "ignore: [id: aaaaaaaaaaaa]\n" => "not supported",
      "ignore: [\"aa\\naaaaaaaaaa\"]\n" => "not supported"
    }.each do |text, fragment|
      error = assert_raises(ArgumentError, text) do
        Mutineer::Migrate.rewrite(text, Set.new, old_to_new)
      end
      assert_includes error.message, fragment, text
    end
  end

  # A block scalar can hold an id. Leaving it and exiting 0 would hide that.
  def test_a_block_scalar_ignore_is_rejected
    old_to_new = { "aaaaaaaaaaaa" => ["bbbbbbbbbbbb"] }
    [
      "ignore: |\n  aaaaaaaaaaaa\n",
      "ignore: >\n  aaaaaaaaaaaa\n",
      "ignore: |-\n  aaaaaaaaaaaa\n",
      "ignore: | # keep\n  aaaaaaaaaaaa\n",
      "ignore:\n  |\n    aaaaaaaaaaaa\n",
      "ignore:\n\n  |\n    aaaaaaaaaaaa\n",
      "ignore:\n  # note\n  >\n    aaaaaaaaaaaa\n",
      "ignore:\n  - |\n    aaaaaaaaaaaa\n",
      "ignore:\n  - >-\n    aaaaaaaaaaaa\n"
    ].each do |text|
      error = assert_raises(ArgumentError, text) do
        Mutineer::Migrate.rewrite(text, Set.new, old_to_new)
      end
      assert_includes error.message, "block scalar", text
    end

    # A block-scalar reason is not an id: the mapping's id is still rewritten.
    mapping = "ignore:\n  - id: aaaaaaaaaaaa\n    reason: |\n      later\n"
    assert_equal "ignore:\n  - id: bbbbbbbbbbbb\n    reason: |\n      later\n",
                 Mutineer::Migrate.rewrite(mapping, Set.new, old_to_new).text
  end

  # The new text is written beside the original. A failed write removes that
  # temporary file and leaves the original bytes and mode in place.
  def test_a_failed_config_write_keeps_the_original_file
    Dir.mktmpdir("mutineer-migrate") do |dir|
      path = File.join(dir, ".mutineer.yml")
      File.write(path, "keep: true\n")
      File.chmod(0o640, path)
      paths = []
      File.stub(:write, lambda { |target, _body, **|
        paths << target
        File.open(target, "wb") { |io| io.write("partial") }
        raise Errno::ENOSPC, "no space"
      }) do
        assert_raises(Errno::ENOSPC) { Mutineer::CLI.replace_file(path, "new: true\n") }
      end

      refute_empty paths
      paths.each do |target|
        refute_equal path, target
        assert_equal File.dirname(path), File.dirname(target)
        refute File.exist?(target)
      end
      assert_equal "keep: true\n", File.read(path)
      assert_equal 0o640, File.stat(path).mode & 0o777
      assert_equal [".mutineer.yml"], Dir.children(dir)
    end
  end

  # A link is not the file. The write must change the file the link names.
  def test_replace_file_follows_a_symlink
    Dir.mktmpdir("mutineer-migrate") do |dir|
      target = File.join(dir, "real.yml")
      link = File.join(dir, ".mutineer.yml")
      File.write(target, "old: true\n")
      File.chmod(0o640, target)
      File.symlink(target, link)
      Mutineer::CLI.replace_file(link, "new: true\n")
      assert_equal "new: true\n", File.read(target)
      assert_equal "new: true\n", File.read(link)
      assert File.symlink?(link)
      assert_equal 0o640, File.stat(target).mode & 0o777
      assert_equal [".mutineer.yml", "real.yml"], Dir.children(dir).sort
    end
  end

  def test_replace_file_keeps_the_mode_and_replaces_the_text
    Dir.mktmpdir("mutineer-migrate") do |dir|
      path = File.join(dir, ".mutineer.yml")
      File.write(path, "old: true\n")
      File.chmod(0o640, path)
      Mutineer::CLI.replace_file(path, "new: true\n")
      assert_equal "new: true\n", File.read(path)
      assert_equal 0o640, File.stat(path).mode & 0o777
      assert_equal [".mutineer.yml"], Dir.children(dir)
    end
  end

  def pair(root, file)
    path = File.join(root, file)
    source = File.read(path)
    subject = Mutineer::Project.discover([path]).first
    mutation = Mutineer::Mutators::Arithmetic.new.mutations_for(subject, source).first
    [Mutineer::MutantId.legacy_for(subject, mutation, source, path: file),
     Mutineer::MutantId.for(subject, mutation, source, path: file)]
  end
end
