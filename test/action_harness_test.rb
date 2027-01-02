# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "yaml"

# End-to-end harness for action.yml's run script: test/fixtures/action_harness.sh
# extracts the script from the YAML and executes it the way GitHub does
# (bash -e -o pipefail) against a stub mutineer binary. Scenarios cover the
# PR-base resolution chain (event-payload sha, branch-tip fallback,
# pull_request_target guard, since: none), report freshness vs staleness,
# summary/annotation rendering (workflow-command escaping included), the
# extra-args --format/--output guard, no old-format id annotation (2.0), and a
# failing run whose output and baseline are the same file (#160). The stub
# answers `mutineer config` with the real CLI, a fixed value, or as an older
# release without that command (#394). One table of unusual path names runs
# through every path input (#401). The install step pins 2.x when the
# version input is blank, and a 1.x gem stops the run (#633). A glob that
# bash leaves as typed runs on a 2.x gem (#646).
class ActionHarnessTest < Minitest::Test
  HARNESS = File.expand_path("fixtures/action_harness.sh", __dir__)

  # An expression in a run script is pasted in as shell code, so a value must
  # come through `env:`. GitHub also reads one in a comment.
  def test_no_run_script_holds_an_expression
    scripts = YAML.load_file(File.expand_path("../action.yml", __dir__)).dig("runs", "steps").filter_map { |step| step["run"] }
    refute_empty scripts
    scripts.each { |script| refute_includes script, "${{" }
  end

  def test_action_run_script_scenarios
    %w[bash git jq].each do |tool|
      skip "#{tool} not on PATH" unless system("command -v #{tool} >/dev/null 2>&1")
    end
    # Section 33 runs one glob for each mark of the CLI (#646). It does not
    # check the Action's own mark list: the v2 floor stops an older gem before
    # that list, and #568 removes it. Only the five plain characters are compared.
    marks = (32..126).map(&:chr).grep(Mutineer::Pairing::TEST_GLOB_MARK).join
    out, err, status = Open3.capture3({ "MARKS" => marks }, "bash", HARNESS)
    assert status.success?, "harness exited #{status.exitstatus}\nstdout:\n#{out}\nstderr:\n#{err}"
    refute_match(/FAIL:/, out, "harness reported failures:\n#{out}")

    { "case1" => 1, "case1c" => 0, "case1d" => 0, "case1e" => 0, "case1f" => 0, "case2" => 0, "case3" => 1, "case3b" => 1, "case4" => 1,
      "case5" => 1, "case6" => 2, "case7" => 1, "case8" => 2, "case8b" => 2, "case9" => 0,
      "case10" => 1, "case11" => 2, "case11b" => 2, "case12" => 1,
      "case13" => 2, "case5b" => 2, "case14" => 2, "case14b" => 2, "case15" => 1,
      "case16" => 2, "case17" => 2, "case17b" => 2, "case18" => 0, "case18b" => 2, "case18c" => 0,
      "case18d" => 0, "case18i" => 0, "case18e" => 0, "case18f" => 0, "case18g" => 0, "case18h" => 0,
      "case13b" => 2, "case14c" => 2,
      "case20" => 1, "case21" => 1, "case22" => 1, "case23" => 2, "case24" => 0, "case25" => 1,
      "case26" => 2, "case26b" => 2, "case26c" => 2, "case26d" => 1, "case26e" => 0, "case26f" => 0,
      "case26g" => 1, "case26h" => 2, "case26i" => 2, "case27" => 3, "case28" => 0, "case28b" => 3,
      "case29" => 0, "case29b" => 0, "case30" => 0,
      "case32" => 2, "case32b" => 0, "case32c" => 2, "case32d" => 2, "case32e" => 2,
      "case33d" => 0, "case33e" => 0, "case33" => 2,
      "case34" => 0, "case34b" => 0, "case34c" => 2, "case34d" => 0, "case34e" => 2, "case34f" => 0,
      "case34g" => 0, "case34h" => 0, "case34i" => 0 }.each do |c, code|
      assert_includes out, "#{c}: exit=#{code}", "#{c} exit code drifted:\n#{out}"
    end
    assert_includes out, "OK: abbreviation rejected"
    assert_includes out, "OK: case30 narrowed run has a Tests line"
    assert_includes out, "OK: case1 has no Tests line"
    assert_includes out, "OK: caller output delivered"
    assert_includes out, "OK: report output names caller path"
    assert_includes out, "OK: trailing-newline baseline kept"
    assert_includes out, "OK: trailing-newline path rejected before running"
    assert_includes out, "OK: cache dir created"
    assert_includes out, "OK: output delivered into fresh cache dir"
    assert_includes out, "OK: non-cache missing parent rejected"
    assert_includes out, "OK: yml cache dir created"
    assert_includes out, "OK: output delivered into yml cache dir"
    assert_includes out, "OK: newline-ended cache dir created"
    assert_includes out, "OK: no truncated cache dir"
    assert_includes out, "OK: extra-args cache dir created"
    assert_includes out, "OK: extra-args = cache dir created"
    assert_includes out, "OK: short-form cache dir created"
    assert_includes out, "OK: CLI-named cache dir created"
    assert_includes out, "OK: fallback cache dir created"
    assert_includes out, "OK: CLI-named baseline kept"
    assert_includes out, "OK: CLI-named baseline rejected before running"
    assert_includes out, "OK: fallback baseline kept"
    assert_includes out, "OK: fallback baseline rejected before running"
    assert_includes out, "OK: scoped to base.sha"
    assert_includes out, "OK: skipped score check without a selection gap"
    assert_includes out, "OK: skipped score check names the selection gap"
    assert_includes out, "OK: stale file NOT deleted (baseline-safe)"
    assert_includes out, "OK: rejected before running"
    assert_includes out, "OK: preflight exit sets exit-code=2" # #584
    assert_includes out, "OK: case11 preflight sets exit-code=2"
    assert_includes out, "OK: case13 preflight sets exit-code=2"
    assert_includes out, "OK: case18b preflight sets exit-code=2"
    assert_includes out, "OK: case5b preflight sets exit-code=2"
    assert_includes out, "OK: blank version installs ~> 2.0" # #633
    assert_includes out, "OK: written version passed as given"
    assert_includes out, "OK: 1.x message names @v1"
    assert_includes out, "OK: case32 preflight sets exit-code=2"
    assert_includes out, "OK: a 1.x gem never runs"
    assert_includes out, "OK: Gemfile 1.x message names @v1"
    assert_includes out, "OK: gem-install 1.x message names the 'version' input"
    assert_includes out, "OK: Gemfile 1.x message does not name the 'version' input"
    assert_includes out, "OK: case33 stops at the v2 floor" # #646
    assert_includes out, "OK: case33 preflight sets exit-code=2"
    assert_includes out, "OK: a ~/ test file with a bracket runs on 2.0.0"
    assert_includes out, "OK: a failed version probe skips the glob check"
    assert_includes out, "OK: a failed version probe warns"
    assert_includes out, "OK: a failed version probe skips the since floor"
    assert_includes out, "OK: a failed version probe skips the PR since floor"
    # Each mark gives two rows (old gem stops, 2.0.0 runs), plus 5 plain
    # characters and 4 paths that must not stop the run.
    assert_equal (marks.size * 2) + 9, out.scan("GLOB-OK:").size, "a glob row did not pass:\n#{out}"
    assert_includes out, "OK: passing-run warnings"
    assert_includes out, "OK: dropped summary line"
    assert_includes out, "OK: dropped copy id on the survivor"
    assert_includes out, "OK: dropped copy id on the annotation"
    assert_includes out, "OK: old report has no dropped line"
    assert_includes out, "OK: unpaired summary line"
    assert_includes out, "OK: no not-counted part when every source is counted"
    assert_includes out, "OK: unpaired hint keeps pairing for the other sources"
    assert_includes out, "OK: unpaired line names the uncounted source"
    assert_includes out, "OK: no unpaired line at zero"
    assert_includes out, "OK: old report has no unpaired line"
    assert_includes out, "OK: scoped unpaired line names changed lines"
    assert_includes out, "OK: no errors on passing run"
    assert_includes out, "OK: no old-format id annotation"
    assert_includes out, "OK: same-file baseline kept"
    assert_includes out, "OK: same file rejected before running"
    assert_includes out, "OK: same-file message names the CLI"
    assert_includes out, "OK: hard-link baseline kept"
    assert_includes out, "OK: hard link rejected before running"
    assert_includes out, "OK: distinct baseline kept"
    assert_includes out, "OK: distinct output delivered"
    assert_includes out, "OK: yml baseline kept"
    assert_includes out, "OK: yml baseline rejected before running"
    assert_includes out, "OK: extra-args baseline kept"
    assert_includes out, "OK: extra-args baseline rejected before running"
    assert_includes out, "OK: abbreviated baseline kept"
    assert_includes out, "OK: abbreviated baseline rejected before running"
    assert_includes out, "OK: yml baseline left in place"
    assert_includes out, "OK: different output still delivered"
    assert_includes out, "OK: numeric baseline kept"
    assert_includes out, "OK: numeric baseline rejected before running"
    assert_includes out, "OK: escaped-path baseline kept"
    assert_includes out, "OK: escaped path rejected before running"
    assert_includes out, "a%25b%0Ac.json"
    incomplete = out[/case20 baseline line: .*/].to_s
    assert_includes incomplete, "; 1 unverified survivor(s) (see baseline.unverified_survivors in the report)",
                    "unverified count missing:\n#{out}"
    assert_includes out[/case21 baseline line: .*/].to_s, "; incomplete run (read no_verdict[] first): REGRESSED.", "regressed+incomplete drifted"
    assert_includes incomplete, ": INCOMPLETE (too many mutants produced no verdict; see no_verdict[]).",
                    "incomplete marker missing"
    assert_includes out[/case22 baseline line: .*/].to_s, ": INCOMPLETE (nothing could be scored; see no_verdict[]).",
                    "nil-score incomplete marker missing"
    assert_includes out, "OK: old baseline report needs an upgrade"
    assert_includes out, "OK: old baseline report delivered"
    assert_includes out[/case23 baseline line: .*/].to_s, "completeness unavailable (upgrade the gem)",
                    "an old report must not imply that completeness passed"
    refute_includes out[/case3 baseline line: .*/].to_s, "unverified", "no empty unverified count should appear"
    hidden = "(less than the rounding shows; the check uses the exact counts)"
    assert_includes out[/case25 baseline line: .*/].to_s, "; score 99.9 -> 99.9 #{hidden}", "hidden drop not explained"
    refute_includes out[/case1 baseline line: .*/].to_s, hidden, "a visible drop needs no note"
    assert_includes out[/case1 baseline line: .*/].to_s, "; score 80.0 -> 75.0", "case1 baseline line missing"
    %w[case26 case26b case26c].each { |c| assert_includes out, "OK: #{c} old gem refused before running" }
    %w[case5b case26 case26b case26c].each { |c| assert_includes out, "OK: #{c} stops at the v2 floor" }
    assert_includes out, "OK: case26 preflight sets exit-code=2" # #584 for the #343 floor
    assert_includes out, "OK: case26d gem 2.0.0 ran"
    assert_includes out, "OK: case26e prerelease ran"
    assert_includes out, "OK: case26f ran without a baseline"
    assert_includes out, "OK: case26g json ran"
    assert_includes out, "OK: case26h version escaped"
    assert_includes out, "OK: case26i prints only the version token"
    assert_includes out, "OK: case27 sets exit-code=3"
    assert_includes out, "OK: case28 exit 0 is vacuous"
    assert_includes out, "OK: case28b exit 3 not vacuous"
    assert_includes out, "OK: case28b names exit 3"
    assert_includes out, "OK: case29 patterns passed as typed"
    assert_includes out, "OK: case29b source glob reaches the CLI as typed"
    assert_includes out, "::error file=lib/we%2Cird%3Aname.rb", "property escaping regressed"
    assert_includes out, "100%25", "msg percent-escaping of the survivor token regressed"
    refute_match(/::(?:error|warning)[^\n]*<\n/, out, "msg must collapse newlines in the survivor token")

    # Exit codes alone cannot discriminate the scoping scenarios (a regressed
    # branch keeps the same code), so assert each case's decisive line.
    sections = out.split(/^== /)
    sec = ->(prefix) do
      sections.find { |x| x.start_with?(prefix) } || flunk("missing section #{prefix}:\n#{out}")
    end
    # Compare against the invocation line only: the section TITLES name the
    # flags they are about, so matching the whole section would self-trigger.
    args_of = ->(prefix) { sec.call(prefix)[/STUB-ARGS:.*/] || "" }
    assert_includes args_of.call("3b:"), "--since origin/main", "branch-tip fallback regressed"
    refute_includes args_of.call("4:"), "--since", "pull_request_target must not be scoped"
    assert_includes args_of.call("5:"), "--no-since", "since: none must pass --no-since through"
    refute_includes args_of.call("5:"), "--since origin", "since: none must not also scope"
    assert_includes sec.call("7:"), "file=sub/lib/calc.rb", "working-directory prefix regressed"

    # #401: every cell of the unusual-path table ran. 5 names x 5 rows, plus
    # 3 names x 2 extra-args rows; the rest are known gaps with an issue.
    table = sec.call("19:")
    gaps = table.scan(/TABLE-GAP: (\S+)/).flatten
    assert_equal [], gaps, "known gaps drifted:\n#{table}"
    assert_equal 36 - gaps.size, table.scan("TABLE-OK:").size, "a table cell did not run:\n#{table}"
    near = sec.call("19b:")
    assert_includes near, "OK: newline parent is not the cache dir"
    assert_includes near, "OK: newline cache dir created"
    refute_includes near, "FAIL:"
    assert_includes out, "OK: case34 pins the newest 2.x gem in each call" # #693
    assert_includes out, "OK: case34 prints no error"
    assert_includes out, "OK: the run step does not set VERSION"
    assert_includes out, "OK: case34b pins the version input"
    assert_includes out, "OK: case34g: a 1.x or 3.x gem that the range also fits does not change the gem that runs"
    assert_includes out, "OK: case34h reads a comma range"
    assert_includes out, "OK: case34c stops at the v2 floor"
    assert_includes out, "OK: case34c message names only the version input"
    assert_includes out, "OK: case34d never pins with Bundler"
    assert_includes out, "OK: case34e says the pin failed"
    assert_includes out, "OK: case34f runs the plain command when the pin is not read"
    assert_includes out, "OK: case34f gives the CLI no pin"
    assert_includes out, "OK: case34i runs the plain command when the pinned command fails"
  end
end
