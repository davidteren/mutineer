# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require_relative "../rake/docs_contract"
require_relative "../rake/site_docs"

# #82: one contract file, generated copies, CI fails when they drift.
#
# docs/json-schema.html and docs/llms-full.txt are Pages build artifacts
# (`rake site:build`), not committed files — tests read those two from a
# fresh render (`DocsContract.json_schema_html` / `.llms_full_txt`) instead
# of disk.
class DocsContractTest < Minitest::Test
  # Committed Markdown/README surfaces, read straight from disk.
  DISK_SURFACES = %w[
    README.md
    STABILITY.md
    docs/json-schema.md
    docs/agentic-coding.md
  ].freeze

  # Build-artifact surfaces, rendered fresh instead of read from disk.
  RENDERED_SURFACES = {
    "docs/json-schema.html" => -> { DocsContract.json_schema_html },
    "docs/llms-full.txt" => -> { DocsContract.llms_full_txt }
  }.freeze

  def test_every_contract_surface_carries_the_same_exit_codes
    surfaces = DISK_SURFACES.to_h { |path| [path, -> { File.read(path) }] }.merge(RENDERED_SURFACES)
    surfaces.each do |path, render|
      text = render.call
      %w[0 1 2].each do |code|
        assert_includes text, code
        assert_includes plain(text), plain(DocsContract.meaning_plain(code)),
          "#{path} is missing exit-code #{code} meaning"
      end
    end
  end

  def test_llms_full_concatenates_the_readme_agentic_and_schema_sources
    text = DocsContract.llms_full_txt
    assert_includes text, "# README"
    assert_includes text, File.read("docs/agentic-coding.md").lines.first.chomp
    assert_includes text, File.read("docs/json-schema.md").lines.first.chomp
  end

  def test_json_schema_html_keeps_playwright_summary_region_and_markdown_alternate
    html = DocsContract.json_schema_html
    assert_includes html, 'aria-label="Summary fields"'
    assert_includes html, 'rel="alternate" type="text/markdown"'
    assert_includes html, "https://davidteren.github.io/mutineer/json-schema.md"
  end

  def test_action_yml_descriptions_come_from_the_contract_file
    yaml = File.read("action.yml")
    assert_includes yaml, DocsContract.contract.fetch("threshold_action")
    assert_includes yaml, DocsContract.contract.fetch("exit_code_action")
  end

  def test_docs_check_is_clean
    assert_empty MutineerSiteDocs.stale_files
  end

  def test_apply_threshold_row_rewrites_an_edited_meaning_cell
    edited = File.read("README.md").sub(
      "| `--threshold FLOAT` | Exit 1 when",
      "| `--threshold FLOAT` | garbled when"
    )
    refute_includes edited, DocsContract.contract.fetch("threshold_readme")
    restored = DocsContract.send(:apply_threshold_row, edited)
    assert_includes restored, "| `--threshold FLOAT` | #{DocsContract.contract.fetch('threshold_readme')} |"
  end

  def test_apply_action_rewrites_edited_descriptions_by_yaml_key
    edited = File.read("action.yml")
      .sub("Fail (exit 1)", "Fails with exit 1")
      .sub("The exit code returned by mutineer", "Exit status from mutineer")
    refute_includes edited, DocsContract.contract.fetch("threshold_action")
    restored = DocsContract.send(:apply_action, edited)
    assert_includes restored, DocsContract.contract.fetch("threshold_action")
    assert_includes restored, DocsContract.contract.fetch("exit_code_action")
  end

  def test_apply_threshold_row_raises_when_the_flag_row_is_missing
    error = assert_raises(RuntimeError) { DocsContract.send(:apply_threshold_row, "| `--jobs N` | Parallel |\n") }
    assert_match(/target missing/, error.message)
  end

  def test_apply_action_raises_when_the_yaml_keys_are_missing
    error = assert_raises(RuntimeError) { DocsContract.send(:apply_action, "name: Mutineer\n") }
    assert_match(/target missing/, error.message)
  end

  # The README score badge uses the same number as the self-dogfood job.
  def test_readme_badges_match_the_self_dogfood_threshold
    readme = File.read("README.md")
    workflow = File.read(".github/workflows/ci.yml")
    assert_includes readme,
      "https://github.com/davidteren/mutineer/actions/workflows/ci.yml/badge.svg?branch=main"
    threshold = workflow[/self-dogfood:.*?--threshold (\d+(?:\.\d+)?)/m, 1]
    refute_nil threshold, "the self-dogfood job needs a --threshold"
    assert_includes readme, "mutation%20score-at%20least%20#{threshold}%25"
    assert_includes readme, "mutation score at least #{threshold}%"
  end

  # A paragraph line that starts with `#` but is no heading (`#417 tracks ...`)
  # once matched no branch, so the renderer never advanced and ran out of memory.
  # Counted, not timed: a stuck loop renders an empty paragraph per turn, so
  # the stub stops it after a few calls before it can allocate much.
  def test_schema_article_renders_a_paragraph_line_that_starts_with_a_hash
    calls = 0
    inline = lambda do |text|
      calls += 1
      raise "render_schema_article is not advancing" if calls > 20

      text
    end
    body, = DocsContract.stub(:inline, inline) do
      DocsContract.send(:render_schema_article, "Intro text.\n#417 tracks the rest.\n")
    end

    assert_includes body, "<p>#417 tracks the rest.</p>"
  end

  def test_json_schema_page_and_source_name_the_reporter_schema_version
    version = Mutineer::Reporter::SCHEMA_VERSION
    assert_equal version, DocsContract.schema_version(File.read("docs/json-schema.md"))
    assert_includes DocsContract.json_schema_html, "schema_version #{version}</span>"
  end

  # Readiness follows Quick start and Documentation (issue #353). The support
  # matrix is one marked block. A missing block or a missing
  # database row fails this test.
  def test_readme_support_matrix_names_each_database
    readme = File.read("README.md")
    assert_equal ["## Quick start", "## Documentation", "## Is it production-ready?"], readme.scan(/^## .+$/).first(3)
    block = readme[/<!-- contract:support-matrix -->\n(.*?)<!-- \/contract:support-matrix -->/m]
    flunk("README is missing the support-matrix contract block") unless block
    ["SQLite file", "PostgreSQL", "MySQL", "SQLite in memory", "more than one database"].each do |name|
      assert_includes block, name, "support matrix is missing #{name}"
    end
    assert_operator block.scan("not supported").length, :>=, 2,
      "several databases must say not supported"
  end

  # #245 thread T23: the README's Rails guidance must not call a parallel
  # --rails run unsafe, in any case, now that the daemon is the default.
  def test_readme_rails_section_does_not_say_unsafe
    readme = File.read("README.md")
    section = readme[/^## Is it production-ready\?.*?(?=^## )/m]
    refute_nil section, "README is missing the production-ready section"
    refute_match(/unsafe/i, section)
  end

  def test_stability_lists_every_readme_exit_code
    block = File.read("README.md")[/<!-- contract:exit-codes -->.*?<!-- \/contract:exit-codes -->/m]
    codes = block.scan(/^\| `(\d+)` /).flatten
    refute_empty codes
    stability = File.read("STABILITY.md")
    codes.each { |code| assert_includes stability, "`#{code}`", "STABILITY.md is missing exit code #{code}" }
  end

  # STABILITY.md lists the config keys, Action inputs, and schema version a
  # release keeps. These checks fail when the code moves and the file does not.
  def test_stability_lists_every_config_key
    keys = stability_section("Config keys").scan(/`([a-z_]+)`/).flatten
    Mutineer::KNOWN_KEYS.each do |key|
      assert_includes keys, key, "STABILITY.md does not list the config key #{key}"
    end
  end

  def test_stability_lists_every_action_input
    listed = stability_section("Action inputs").scan(/`([a-z-]+)`/).flatten
    inputs = YAML.load_file("action.yml").fetch("inputs").keys
    inputs.each do |input|
      assert_includes listed, input, "STABILITY.md does not list the Action input #{input}"
    end
    assert_empty listed - inputs, "STABILITY.md lists Action inputs that action.yml does not define"
  end

  def test_stability_names_every_command
    row = File.read("STABILITY.md")[/^\| Commands \|.*$/]
    commands = Mutineer::CLI::BANNER[/^Commands:\n(.*?)\n\n/m, 1].scan(/^  ([a-z]+(?: merge)?)\b/).flatten.uniq
    assert_includes commands, "config"
    commands.each do |command|
      assert_includes row, "`#{command}`", "STABILITY.md does not list the command #{command}"
    end
  end

  def test_stability_names_the_reporter_schema_version
    version = Mutineer::Reporter::SCHEMA_VERSION
    assert File.read("STABILITY.md").include?("`schema_version` `#{version}`"),
      "STABILITY.md does not name schema_version #{version}"
  end

  # A new operator must reach every page that lists the operators, and the
  # counts on those pages must move with it.
  def test_operator_pages_name_every_registered_operator
    defaults = Mutineer::MutatorRegistry::DEFAULT_NAMES
    tier2 = Mutineer::MutatorRegistry::TIER2_NAMES
    macros = Mutineer::MutatorRegistry::MACRO_NAMES
    %w[README.md docs/index.md docs/index.html].each do |path|
      text = File.read(path)
      Mutineer::MutatorRegistry::ALL.each_key do |name|
        assert text.include?("`#{name}`") || text.include?(%(<td class="op">#{name}</td>)),
          "#{path} does not list the #{name} operator"
      end
    end
    total = Mutineer::MutatorRegistry::ALL.size
    %w[README.md docs/comparison.md].each do |path|
      assert_includes File.read(path), "| Operators | #{total} (#{defaults.size} by default, #{total - defaults.size} opt-in) |"
    end
    assert_includes File.read("docs/index.html"), %(<b class="odo" data-from="0">#{total}</b> types of code change)
    assert_includes File.read("docs/llms.txt"), "#{total} mutation operators"
    index = File.read("docs/index.html")
    assert_includes index, "<h2>#{count_word(total)} ways to break your code.</h2>"
    assert_includes index, "#{count_word(defaults.size)} run by default. #{count_word(tier2.size)} Tier-2 operators"
    assert_includes index, "#{count_word(macros.size)} Tier-3 operators"
  end

  # Spells a count below 100 as the landing page does: 22 -> "Twenty-two".
  def count_word(n)
    ones = %w[zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen
              fifteen sixteen seventeen eighteen nineteen]
    tens = %w[_ _ twenty thirty forty fifty sixty seventy eighty ninety]
    word = n < 20 ? ones[n] : [tens[n / 10], (ones[n % 10] unless (n % 10).zero?)].compact.join("-")
    word.capitalize
  end

  # The --rails notice sends a run with a written `timeout` to this section.
  def test_stability_2_0_changes_name_the_timeout_setting
    assert_includes File.read("STABILITY.md")[/^## 2\.0 changes\n(.*?)(?=^## )/m, 1], "`timeout`"
  end

  def test_json_schema_links_to_the_stability_contract
    html = DocsContract.json_schema_html
    assert_includes html, "https://github.com/davidteren/mutineer/blob/main/STABILITY.md"
    refute_includes html, "STABILITY.html"
  end

  def test_json_schema_html_carries_markdown_source_content
    md = File.read("docs/json-schema.md")
    html = DocsContract.json_schema_html
    assert_includes html, 'id="exit-codes"'
    assert_includes html, 'aria-label="Exit codes"'
    assert_includes html, "schema_version"
    assert_includes plain(html), plain(DocsContract.meaning_plain("0"))
    md.scan(/^\#{2,3}\s+(.+)$/).flatten.each do |title|
      id = DocsContract::HEADING_IDS[title]
      assert id, "json-schema.md heading #{title.inspect} needs a HEADING_IDS entry"
      assert_includes html, %(id="#{id}")
    end
  end

  def test_docs_cli_lists_every_run_option_flag
    registered = Mutineer::CLI.run_option_parser.top.list
      .grep(OptionParser::Switch)
      .flat_map { |sw| sw.short + sw.long }
    refute_empty registered

    documented = cli_run_table_flags
    refute_empty documented

    registered.each do |flag|
      assert_includes documented, flag, "docs/cli.md run options table is missing #{flag}"
    end
    assert_empty documented - registered,
      "docs/cli.md run options table lists flags that CLI.run_option_parser does not define"
  end

  def test_docs_cli_lists_every_cli_only_option
    line = File.read("docs/cli.md")[/^CLI-only: .+$/]
    refute_nil line, "docs/cli.md has no CLI-only: line"
    listed = line.scan(/`([^`]+)`/).flatten
    expected = Mutineer::CONFIG_OPTIONS.select { |opt| opt.yaml_key.nil? }.map { |opt| opt.field.to_s }
    refute_empty expected

    expected.each do |name|
      assert_includes listed, name, "docs/cli.md CLI-only list is missing #{name}"
    end
    assert_empty listed - expected,
      "docs/cli.md CLI-only list names options that are not CLI-only in CONFIG_OPTIONS"
  end

  private

  def cli_run_table_flags
    lines = File.read("docs/cli.md").lines.map(&:chomp)
    header_idx = lines.index { |line| line.start_with?("| Flag |") }
    flunk("docs/cli.md has no | Flag | options table") unless header_idx

    rows = lines[(header_idx + 2)..].take_while { |line| line.start_with?("|") }
    rows.flat_map do |row|
      first_col = row.sub(/\A\|/, "").split(/(?<!\\)\|/, 2).first
      first_col.scan(/`([^`]+)`/).flatten.map { |span| span.split.first }
    end
  end

  # The body of one `###` section of STABILITY.md.
  #
  # @param title [String]
  # @return [String]
  def stability_section(title)
    section = File.read("STABILITY.md")[/^### #{Regexp.escape(title)}\n(.*?)(?=^##)/m, 1]
    flunk("STABILITY.md has no ### #{title} section") unless section
    section
  end

  # Strip markup so HTML and Markdown meanings compare.
  #
  # @param text [String]
  # @return [String]
  def plain(text)
    text.gsub(/<[^>]+>/, "").gsub(/[`*]/, "").gsub(/\s+/, " ").gsub(/ +([,.;:])/, '\1').strip
  end
end
