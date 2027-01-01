#!/usr/bin/env bash
# Executes action.yml's run script the way GitHub does (bash -e -o pipefail),
# with a stub `mutineer` that writes a fixture JSON report and exits as told.
# Run via test/action_harness_test.rb, which asserts the scenario outcomes.
# Needs: bash, git, jq, ruby (the wrapper skips when a tool is missing).
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

ruby -ryaml -e 'puts YAML.load_file("'"$ROOT"'/action.yml").dig("runs","steps",1,"run")' > "$SCRATCH/step.sh"

# Fixture: newline token, comma+colon in a path (escaping checks).
cat > "$SCRATCH/report.json" <<'JSON'
{"schema_version":"2.0","summary":{"total":10,"killed":6,"survived":2,"no_coverage":1,"uncapturable":0,"skipped_invalid":0,"errored":0,"timeout":0,"ignored":1,"attempted":8,"no_verdict":0,"score":75.0,"scoped":false},"survivors":[{"subject":"Calc#add","file":"lib/we,ird:name.rb","line":12,"operator":"arithmetic","id":"abc123def456","token":"+","diff":"d"},{"subject":"Calc#sub","file":"lib/calc.rb","line":20,"operator":"comparison","id":"fff000111222","token":"<\n100%","diff":"d"}],"baseline":{"regressed":true,"incomplete":false,"score_before":80.0,"score_after":75.0,"score_dropped":true,"score_comparable":true,"new_survivors":[{"subject":"Calc#add","file":"lib/calc.rb","line":12,"operator":"arithmetic","id":"abc123def456","token":"+"}],"fixed_survivors":[]}}
JSON
sed 's/"scoped":false/"scoped":true/; s/"score_comparable":true/"score_comparable":false/' "$SCRATCH/report.json" > "$SCRATCH/report-scoped.json"
jq '.baseline.score_comparable = false | .baseline.score_dropped = false | .baseline.selection_gap = "this run uses other operators than the baseline run (baseline: a, b; this run: a)"' "$SCRATCH/report.json" > "$SCRATCH/report-selection-gap.json"
sed 's/"scoped":false/"scoped":false,"id_format":2,"legacy_id_matches":{"ignore":2,"baseline":3}/' "$SCRATCH/report.json" > "$SCRATCH/report-legacy.json"
# #283: an incomplete run with one unverified baseline survivor and no regression.
jq '.baseline.regressed = false | .baseline.incomplete = true | .baseline.unverified_survivors = [{subject: "Calc#mul", file: "lib/calc.rb", line: 30, operator: "arithmetic", id: "aaa111bbb222", status: "error"}]' "$SCRATCH/report.json" > "$SCRATCH/report-incomplete.json"
jq '.baseline.incomplete = true' "$SCRATCH/report.json" > "$SCRATCH/report-regressed-incomplete.json"
jq '.summary.score = null | .baseline.regressed = false | .baseline.incomplete = true' "$SCRATCH/report.json" > "$SCRATCH/report-nil-incomplete.json"
jq '.schema_version = "1.8" | del(.baseline.incomplete) | .baseline.regressed = false' "$SCRATCH/report.json" > "$SCRATCH/report-old-baseline.json"
jq 'del(.baseline)' "$SCRATCH/report-old-baseline.json" > "$SCRATCH/report-old-no-baseline.json"

mkdir -p "$SCRATCH/bin" "$SCRATCH/no-gems"
cat > "$SCRATCH/bin/mutineer" <<STUB
#!/usr/bin/env bash
# A first argument _X.Y.Z_ is the RubyGems version pin (#693). By default the
# stub answers as a RubyGems wrapper: the pinned version, or a failure for a
# version that is not installed. STUB_IGNORE_PIN: a command that reads no pin.
# STUB_PIN_FAIL: a wrapper that fails for each pinned version.
pin=none
case "\${1:-}" in _*_) pin="\$1"; shift ;; esac
if [ "\$pin" != "none" ] && [ -z "\${STUB_IGNORE_PIN:-}" ]; then
  [ "\$pin" = "_0.0.0_" ] || [ -n "\${STUB_PIN_FAIL:-}" ] && exit 1
  STUB_VERSION="\${pin//_/}"
fi
# The action's version-floor check asks for --version before running.
if [ "\${1:-}" = "--version" ]; then [ -n "\${STUB_VERSION_FAIL:-}" ] && exit 1; echo "\${STUB_VERSION:-2.0.0}"; exit 0; fi
echo "STUB-PIN: \$pin" >> "$SCRATCH/stub-pin.txt"
if [ "\$pin" != "none" ] && [ -n "\${STUB_IGNORE_PIN:-}" ]; then echo "mutineer: unknown command '\$pin'" >&2; exit 2; fi
# The action asks \`mutineer config KEY\` for resolved settings (#394).
# STUB_CONFIG unset: answer with this checkout's real CLI. "old": act as a
# release without the command. Any other value: print that value.
if [ "\${1:-}" = "config" ]; then
  case "\${STUB_CONFIG:-}" in
    # The real CLI loads prism from the default gem folders, not from the
    # scratch folder that run_step sets.
    "") exec env -u GEM_HOME -u GEM_PATH ruby -I"$ROOT/lib" "$ROOT/bin/mutineer" "\$@" ;;
    old) echo "mutineer: unknown command 'config'" >&2; exit 2 ;;
    *) echo "\$STUB_CONFIG"; exit 0 ;;
  esac
fi
echo "STUB-ARGS: \$*" >> "$SCRATCH/stub-args.txt"
out=""
prev=""
for a in "\$@"; do [ "\$prev" = "--output" ] && out="\$a"; prev="\$a"; done
if [ "\${STUB_WRITE:-1}" = "1" ] && [ -n "\$out" ]; then cp "\${STUB_REPORT:-$SCRATCH/report.json}" "\$out"; fi
exit "\${STUB_EXIT:-1}"
STUB
chmod +x "$SCRATCH/bin/mutineer"
export PATH="$SCRATCH/bin:$PATH"

git init -q --bare -b main "$SCRATCH/upstream.git"
# Both repos set maintenance.auto in their own config (#174): a push runs it
# in upstream.git, and run_step's `env -i` drops the caller's GIT_CONFIG_* env.
git -C "$SCRATCH/upstream.git" config maintenance.auto false
mkdir -p "$SCRATCH/repo" && cd "$SCRATCH/repo"
git init -q -b main
git config maintenance.auto false
git config user.email "harness@test" && git config user.name "harness"
git commit -q --allow-empty -m x
git remote add origin "$SCRATCH/upstream.git" && git push -q origin main

run_step() { # name, then env overrides as KEY=VAL...
  local name=$1; shift
  local out="$SCRATCH/$name"
  mkdir -p "$out"
  : > "$SCRATCH/stub-args.txt"
  : > "$SCRATCH/stub-pin.txt"
  # The empty gem folder hides a mutineer gem installed on this computer.
  # env -i drops the suite's trace2 overrides (#174), so pass them on.
  env -i PATH="$PATH" HOME="$HOME" GIT_TRACE2=0 GIT_TRACE2_EVENT=0 GIT_TRACE2_PERF=0 \
    SOURCES="lib/calc.rb" TESTS="" THRESHOLD="90" BASELINE="" BASELINE_EPSILON="" \
    OPERATORS="" FRAMEWORK="" STRATEGY="" JOBS="" RAILS="false" FORMAT="json" \
    OUTPUT="" EXTRA_ARGS="" USE_BUNDLER="false" SINCE="" WORKING_DIRECTORY="." \
    MUTINEER_VERSION_INPUT="" GEM_HOME="$SCRATCH/no-gems" GEM_PATH="$SCRATCH/no-gems" \
    RUNNER_TEMP="$out" GITHUB_OUTPUT="$out/gh-output.txt" \
    GITHUB_STEP_SUMMARY="$out/summary.md" GITHUB_BASE_REF="" GITHUB_EVENT_NAME="" \
    STUB_EXIT=1 STUB_WRITE=1 \
    "$@" bash -e -o pipefail "$SCRATCH/step.sh" > "$out/stdout.txt" 2> "$out/stderr.txt"
  echo "$name: exit=$?"
  echo "  args: $(cat "$SCRATCH/stub-args.txt" 2>/dev/null)"
}

echo "== 1: failing run, default json (expects error annotations + escaped path + report output) =="
run_step case1
grep '::error' "$SCRATCH/case1/stdout.txt"
grep -A1 'report<<' "$SCRATCH/case1/gh-output.txt" | tail -1 | sed 's/^/  report: /' 
echo "  summary head: $(head -1 "$SCRATCH/case1/summary.md")"

echo; echo "== 1b: dropped copies (#374) =="
cat > "$SCRATCH/report-dropped.json" <<'JSON'
{"schema_version":"1.10","summary":{"total":1,"killed":0,"survived":1,"no_coverage":0,"ignored":0,"no_verdict":0,"score":0.0,"scoped":false,"dropped":2},"survivors":[{"subject":"G.kind","file":"lib/g.rb","line":2,"operator":"literal_mutation","id":"aaaaaaaaaaaa","token":".erb","diff":"d","copies":["bbbbbbbbbbbb"]}]}
JSON
run_step case1b STUB_REPORT="$SCRATCH/report-dropped.json" STUB_EXIT=1
grep -q 'Dropped: 2 repeat(s) of a kept mutant' "$SCRATCH/case1b/summary.md" && echo "  OK: dropped summary line" || echo "  FAIL: dropped summary line"
grep -q 'copies `bbbbbbbbbbbb`' "$SCRATCH/case1b/summary.md" && echo "  OK: dropped copy id on the survivor" || echo "  FAIL: copy id missing from the summary"
grep -q 'Copies: bbbbbbbbbbbb' "$SCRATCH/case1b/stdout.txt" && echo "  OK: dropped copy id on the annotation" || echo "  FAIL: copy id missing from the annotation"
grep -q 'Dropped:' "$SCRATCH/case1/summary.md" && echo "  FAIL: old report gained a dropped line" || echo "  OK: old report has no dropped line"

echo; echo "== 1b2: ran_at_load mutants that survived their tests (#286) =="
cat > "$SCRATCH/report-ran-at-load.json" <<'JSON'
{"schema_version":"2.0","summary":{"total":3,"killed":1,"survived":0,"no_coverage":0,"ignored":0,"no_verdict":0,"score":100.0,"scoped":false,"ran_at_load":2,"ran_at_load_tested":2},"survivors":[]}
JSON
run_step case1b2 STUB_REPORT="$SCRATCH/report-ran-at-load.json" STUB_EXIT=0
grep -q 'Ran at load after tests: 2 mutant(s) survived their tests' "$SCRATCH/case1b2/summary.md" && echo "  OK: ran_at_load tested summary line" || echo "  FAIL: ran_at_load tested summary line"
grep -q 'Ran at load after tests:' "$SCRATCH/case1/summary.md" && echo "  FAIL: report without the key gained a ran_at_load line" || echo "  OK: no ran_at_load line without the key"

echo; echo "== 1c: unpaired sources (#481) =="
cat > "$SCRATCH/report-unpaired.json" <<'JSON'
{"schema_version":"1.10","summary":{"total":1,"killed":1,"survived":0,"no_coverage":0,"ignored":0,"no_verdict":0,"score":100.0,"scoped":false,"unpaired_sources":3,"unpaired_mutants":12},"survivors":[],"unpaired_sources":[{"file":"lib/a.rb","mutants":4},{"file":"lib/b.rb","mutants":5},{"file":"lib/c.rb","mutants":3}]}
JSON
run_step case1c STUB_REPORT="$SCRATCH/report-unpaired.json" STUB_EXIT=0
grep -qF 'Unpaired: 12 mutant(s) not run; 3 source(s) have no paired test. They are not in the score.' "$SCRATCH/case1c/summary.md" && echo "  OK: unpaired summary line" || echo "  FAIL: unpaired summary line"
grep -q 'not counted' "$SCRATCH/case1c/summary.md" && echo "  FAIL: counted sources named as not counted" || echo "  OK: no not-counted part when every source is counted"
grep -qF 'run those sources in a separate step that sets the `sources` and `test` inputs' "$SCRATCH/case1c/summary.md" && echo "  OK: unpaired hint keeps pairing for the other sources" || echo "  FAIL: unpaired hint lost the separate-step advice"
cat > "$SCRATCH/report-unpaired-nil.json" <<'JSON'
{"schema_version":"1.10","summary":{"total":1,"killed":1,"survived":0,"no_coverage":0,"ignored":0,"no_verdict":0,"score":100.0,"scoped":false,"unpaired_sources":2,"unpaired_mutants":4},"survivors":[],"unpaired_sources":[{"file":"lib/a.rb","mutants":4},{"file":"lib/b.rb","mutants":null}]}
JSON
run_step case1d STUB_REPORT="$SCRATCH/report-unpaired-nil.json" STUB_EXIT=0
grep -qF 'Unpaired: 4 mutant(s) not run; 2 source(s) have no paired test; 1 source(s) not counted, so the mutant count is a lower bound.' "$SCRATCH/case1d/summary.md" && echo "  OK: unpaired line names the uncounted source" || echo "  FAIL: unpaired line misses the uncounted source"
cat > "$SCRATCH/report-unpaired-zero.json" <<'JSON'
{"schema_version":"1.10","summary":{"total":1,"killed":1,"survived":0,"no_coverage":0,"ignored":0,"no_verdict":0,"score":100.0,"scoped":false,"unpaired_sources":0,"unpaired_mutants":0},"survivors":[],"unpaired_sources":[]}
JSON
run_step case1e STUB_REPORT="$SCRATCH/report-unpaired-zero.json" STUB_EXIT=0
grep -q 'Unpaired:' "$SCRATCH/case1e/summary.md" && echo "  FAIL: zero unpaired sources gained a line" || echo "  OK: no unpaired line at zero"
grep -q 'Unpaired:' "$SCRATCH/case1/summary.md" && echo "  FAIL: old report gained an unpaired line" || echo "  OK: old report has no unpaired line"
cat > "$SCRATCH/report-unpaired-scoped.json" <<'JSON'
{"schema_version":"1.10","summary":{"total":1,"killed":1,"survived":0,"no_coverage":0,"ignored":0,"no_verdict":0,"score":100.0,"scoped":true,"unpaired_sources":1,"unpaired_mutants":2},"survivors":[],"unpaired_sources":[{"file":"lib/a.rb","mutants":2}]}
JSON
run_step case1f STUB_REPORT="$SCRATCH/report-unpaired-scoped.json" STUB_EXIT=0
grep -qF 'Unpaired: 2 mutant(s) on changed lines not run; 1 source(s) have no paired test.' "$SCRATCH/case1f/summary.md" && echo "  OK: scoped unpaired line names changed lines" || echo "  FAIL: scoped unpaired line misses changed lines"

echo; echo "== 2: PASSING run (expects ::warning annotations, 'passed' summary) =="
run_step case2 STUB_EXIT=0
grep -q '::warning file=' "$SCRATCH/case2/stdout.txt" && echo "  OK: passing-run warnings" || echo "  FAIL: no warnings on passing run"
grep -q '::error' "$SCRATCH/case2/stdout.txt" && echo "  FAIL: errors on passing run" || echo "  OK: no errors on passing run"
echo "  summary head: $(head -1 "$SCRATCH/case2/summary.md")"

echo; echo "== 3: pull_request + event payload (expects --since <base.sha>) =="
BASE_SHA=$(git rev-parse HEAD)
printf '{"pull_request":{"base":{"sha":"%s"}}}' "$BASE_SHA" > "$SCRATCH/event.json"
run_step case3 GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main GITHUB_EVENT_PATH="$SCRATCH/event.json" STUB_REPORT="$SCRATCH/report-scoped.json"
grep -q -- "--since $BASE_SHA" "$SCRATCH/stub-args.txt" && echo "  OK: scoped to base.sha" || echo "  FAIL: base.sha not used"
grep -qF 'baseline: the two scores do not share a comparable denominator)' "$SCRATCH/case3/summary.md" && echo "  OK: skipped score check without a selection gap" || echo "  FAIL: skipped score check lost its words"

# #651: the report names why the run's selection cannot be compared.
echo; echo "== 3-gap: baseline with another selection (expects the cause in the summary) =="
run_step case3gap STUB_REPORT="$SCRATCH/report-selection-gap.json"
grep -qF 'baseline: `this run uses other operators than the baseline run (baseline: a, b; this run: a)`)' "$SCRATCH/case3gap/summary.md" && echo "  OK: skipped score check names the selection gap" || echo "  FAIL: selection gap missing from the summary"

echo; echo "== 3b: pull_request, no event payload (expects --since origin/main branch fallback) =="
run_step case3b GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main

echo; echo "== 4: pull_request_target (expects NO --since: full scan) =="
run_step case4 GITHUB_EVENT_NAME=pull_request_target GITHUB_BASE_REF=main

echo; echo "== 5: since=none on a PR (expects --no-since, NO --since) =="
run_step case5 GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main SINCE=none

# The v2 Action stops on a gem below 2.0.0 before mutineer runs (#633).
v2_stop() { # case name; read right after its run_step
  if grep -q 'the v2 Action runs only mutineer 2.x' "$SCRATCH/$1/stdout.txt" && [ ! -s "$SCRATCH/stub-args.txt" ]; then echo "  OK: $1 stops at the v2 floor"; else echo "  FAIL: $1 did not stop at the v2 floor"; fi
}

# No run reaches the older floor for this case now: the v2 floor stops first. #568 removes both.
echo; echo "== 5b: since: none with gem 0.9.0 (expects exit 2 at the v2 floor) =="
run_step case5b GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main SINCE=none STUB_VERSION=0.9.0
v2_stop case5b
grep -qx 'exit-code=2' "$SCRATCH/case5b/gh-output.txt" && echo "  OK: case5b preflight sets exit-code=2" || echo "  FAIL: case5b left exit-code empty"

echo; echo "== 6: caller output pre-exists (stale) + run dies before writing =="
mkdir -p "$SCRATCH/case6" && cp "$SCRATCH/report.json" "$SCRATCH/case6/stale-out.json"
run_step case6 STUB_EXIT=2 STUB_WRITE=0 OUTPUT="$SCRATCH/case6/stale-out.json"
[ -f "$SCRATCH/case6/stale-out.json" ] && echo "  OK: stale file NOT deleted (baseline-safe)" || echo "  FAIL: pre-existing file was deleted"
grep -q 'did not produce a report (exit 2)' "$SCRATCH/case6/summary.md" && echo "  OK: fallback summary line" || echo "  FAIL: no fallback line"
grep -q '## Mutineer' "$SCRATCH/case6/summary.md" && echo "  FAIL: stale summary rendered" || echo "  OK: no stale summary"
grep -q '::error file=' "$SCRATCH/case6/stdout.txt" && echo "  FAIL: stale annotations" || echo "  OK: no annotations"
grep -q 'report<<' "$SCRATCH/case6/gh-output.txt" && echo "  FAIL: report output points at stale file" || echo "  OK: no report output"

echo "  case3 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case3/summary.md")"

echo; echo "== 7: WORKING_DIRECTORY ./sub (expects normalized file= prefix sub/...) =="
run_step case7 WORKING_DIRECTORY=./sub
grep -o 'file=[^,]*' "$SCRATCH/case7/stdout.txt" | head -2

echo; echo "== 8: extra-args smuggles --format (expects exit 2, mutineer never runs) =="
run_step case8 EXTRA_ARGS="--format human"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran despite the conflict" || echo "  OK: rejected before running"
grep -qx 'exit-code=2' "$SCRATCH/case8/gh-output.txt" && echo "  OK: preflight exit sets exit-code=2" || echo "  FAIL: preflight exit left exit-code empty"

echo; echo "== 8b: extra-args smuggles the --out abbreviation (expects exit 2) =="
run_step case8b EXTRA_ARGS="--out other.json"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: abbreviation bypassed the guard" || echo "  OK: abbreviation rejected"

echo; echo "== 9: caller output + passing run (expects delivered file + report= caller path) =="
mkdir -p "$SCRATCH/case9"
run_step case9 STUB_EXIT=0 OUTPUT="$SCRATCH/case9/out.json"
[ -s "$SCRATCH/case9/out.json" ] && echo "  OK: caller output delivered" || echo "  FAIL: caller output missing"
grep -A1 'report<<' "$SCRATCH/case9/gh-output.txt" | grep -q "case9/out.json" && echo "  OK: report output names caller path" || echo "  FAIL: report output wrong"

echo; echo "== 10: a report with 1.x old-format id counts (2.0: no old-format id annotation) =="
run_step case10 STUB_REPORT="$SCRATCH/report-legacy.json"
grep -q 'title=Old-format mutant ids' "$SCRATCH/case10/stdout.txt" && echo "  FAIL: 2.0 Action still annotates old-format ids" || echo "  OK: no old-format id annotation"

echo; echo "== 11: exit 1 with output and baseline as the same file (expects exit 2, file unchanged) =="
mkdir -p .mutineer
cp "$SCRATCH/report.json" .mutineer/baseline.json
ln -s baseline.json .mutineer/link.json
before=$(cksum .mutineer/baseline.json)
run_step case11 STUB_EXIT=1 OUTPUT=".mutineer/link.json" BASELINE="$(pwd)/.mutineer/baseline.json"
grep -qx 'exit-code=2' "$SCRATCH/case11/gh-output.txt" && echo "  OK: case11 preflight sets exit-code=2" || echo "  FAIL: case11 left exit-code empty"
after=$(cksum .mutineer/baseline.json)
[ "$before" = "$after" ] && echo "  OK: same-file baseline kept" || echo "  FAIL: baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran despite the same file" || echo "  OK: same file rejected before running"
grep -q 'Refresh the baseline with the CLI' "$SCRATCH/case11/stdout.txt" && echo "  OK: same-file message names the CLI" || echo "  FAIL: missing same-file message"

echo; echo "== 11b: exit 1 with output a hard link of the baseline (expects exit 2) =="
mkdir -p "$SCRATCH/case11b"
cp "$SCRATCH/report.json" "$SCRATCH/case11b/baseline.json"
ln "$SCRATCH/case11b/baseline.json" "$SCRATCH/case11b/hard.json"
before=$(cksum "$SCRATCH/case11b/baseline.json")
run_step case11b STUB_EXIT=1 OUTPUT="$SCRATCH/case11b/hard.json" BASELINE="$SCRATCH/case11b/baseline.json"
after=$(cksum "$SCRATCH/case11b/baseline.json")
[ "$before" = "$after" ] && echo "  OK: hard-link baseline kept" || echo "  FAIL: hard-link baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on a hard link" || echo "  OK: hard link rejected before running"

echo; echo "== 12: exit 1 with output and baseline as two files (expects the report copied) =="
mkdir -p "$SCRATCH/case12"
cp "$SCRATCH/report.json" "$SCRATCH/case12/baseline.json"
before=$(cksum "$SCRATCH/case12/baseline.json")
run_step case12 STUB_EXIT=1 OUTPUT="$SCRATCH/case12/out.json" BASELINE="$SCRATCH/case12/baseline.json"
after=$(cksum "$SCRATCH/case12/baseline.json")
[ "$before" = "$after" ] && echo "  OK: distinct baseline kept" || echo "  FAIL: distinct baseline changed"
[ -s "$SCRATCH/case12/out.json" ] && echo "  OK: distinct output delivered" || echo "  FAIL: distinct output missing"

echo; echo "== 13: baseline only in .mutineer.yml, output is that file (expects exit 2) =="
cat > .mutineer.yml <<'YAML'
baseline: .mutineer/baseline.json
YAML
before=$(cksum .mutineer/baseline.json)
run_step case13 STUB_EXIT=1 OUTPUT=".mutineer/baseline.json"
grep -qx 'exit-code=2' "$SCRATCH/case13/gh-output.txt" && echo "  OK: case13 preflight sets exit-code=2" || echo "  FAIL: case13 left exit-code empty"
after=$(cksum .mutineer/baseline.json)
[ "$before" = "$after" ] && echo "  OK: yml baseline kept" || echo "  FAIL: yml baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on a yml baseline" || echo "  OK: yml baseline rejected before running"

echo; echo "== 14: extra-args --baseline is the same file as output (expects exit 2) =="
mkdir -p "$SCRATCH/case14"
cp "$SCRATCH/report.json" "$SCRATCH/case14/baseline.json"
before=$(cksum "$SCRATCH/case14/baseline.json")
run_step case14 STUB_EXIT=1 OUTPUT="$SCRATCH/case14/baseline.json" EXTRA_ARGS="--baseline $SCRATCH/case14/baseline.json"
after=$(cksum "$SCRATCH/case14/baseline.json")
[ "$before" = "$after" ] && echo "  OK: extra-args baseline kept" || echo "  FAIL: extra-args baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on extra-args baseline" || echo "  OK: extra-args baseline rejected before running"

echo; echo "== 14b: extra-args --base abbreviation is the same file (expects exit 2) =="
run_step case14b STUB_EXIT=1 OUTPUT="$SCRATCH/case14/baseline.json" EXTRA_ARGS="--base $SCRATCH/case14/baseline.json"
[ "$(cksum "$SCRATCH/case14/baseline.json")" = "$before" ] && echo "  OK: abbreviated baseline kept" || echo "  FAIL: abbreviated baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on abbreviated baseline" || echo "  OK: abbreviated baseline rejected before running"

echo; echo "== 15: yml baseline and a different output (expects the report copied) =="
mkdir -p "$SCRATCH/case15"
before=$(cksum .mutineer/baseline.json)
run_step case15 STUB_EXIT=1 OUTPUT="$SCRATCH/case15/out.json"
after=$(cksum .mutineer/baseline.json)
[ "$before" = "$after" ] && echo "  OK: yml baseline left in place" || echo "  FAIL: yml baseline changed on a different output"
[ -s "$SCRATCH/case15/out.json" ] && echo "  OK: different output still delivered" || echo "  FAIL: different output was refused"

echo; echo "== 16: numeric baseline in .mutineer.yml is the same file as output (expects exit 2) =="
printf 'baseline: 123\n' > .mutineer.yml
cp "$SCRATCH/report.json" 123
before=$(cksum 123)
run_step case16 STUB_EXIT=1 OUTPUT="123"
after=$(cksum 123)
[ "$before" = "$after" ] && echo "  OK: numeric baseline kept" || echo "  FAIL: numeric baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on a numeric baseline" || echo "  OK: numeric baseline rejected before running"

echo; echo "== 17: same-file path escapes percent and newline (expects exit 2) =="
mkdir -p "$SCRATCH/case17"
weird="$SCRATCH/case17/a%b"$'\n'"c.json"
cp "$SCRATCH/report.json" "$weird"
before=$(cksum "$weird")
run_step case17 STUB_EXIT=1 OUTPUT="$weird" BASELINE="$weird"
after=$(cksum "$weird")
[ "$before" = "$after" ] && echo "  OK: escaped-path baseline kept" || echo "  FAIL: escaped-path baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on an escaped path" || echo "  OK: escaped path rejected before running"
grep '::error::' "$SCRATCH/case17/stdout.txt"

echo; echo "== 17b: same-file path that ends in a newline (expects exit 2) (#394 review) =="
mkdir -p "$SCRATCH/case17b"
trailing="$SCRATCH/case17b/same.json"$'\n'
cp "$SCRATCH/report.json" "$trailing"
before=$(cksum "$trailing")
run_step case17b STUB_EXIT=1 OUTPUT="$trailing" BASELINE="$trailing"
after=$(cksum "$trailing")
[ "$before" = "$after" ] && echo "  OK: trailing-newline baseline kept" || echo "  FAIL: trailing-newline baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on a trailing-newline path" || echo "  OK: trailing-newline path rejected before running"

echo; echo "== 18: output under missing .mutineer cache dir (expects mkdir + delivered file) (#340) =="
rm -rf .mutineer
rm -f .mutineer.yml
run_step case18 STUB_EXIT=0 OUTPUT=".mutineer/pr.json"
[ -d .mutineer ] && echo "  OK: cache dir created" || echo "  FAIL: cache dir missing"
[ -s .mutineer/pr.json ] && echo "  OK: output delivered into fresh cache dir" || echo "  FAIL: output not delivered"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  OK: mutineer ran after mkdir" || echo "  FAIL: mutineer never ran"

echo; echo "== 18b: output under other missing dir still exits 2 (#340) =="
run_step case18b STUB_EXIT=0 OUTPUT="reports/pr.json"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran for a non-cache missing parent" || echo "  OK: non-cache missing parent rejected"
grep -q 'cannot write output' "$SCRATCH/case18b/stdout.txt" && echo "  OK: missing-dir error" || echo "  FAIL: missing-dir error absent"
grep -qx 'exit-code=2' "$SCRATCH/case18b/gh-output.txt" && echo "  OK: case18b preflight sets exit-code=2" || echo "  FAIL: case18b left exit-code empty"

echo; echo "== 18c: output under missing custom cache-dir from yml (#340) =="
printf 'cache_dir: mcache\n' > .mutineer.yml
run_step case18c STUB_EXIT=0 OUTPUT="mcache/pr.json"
[ -d mcache ] && echo "  OK: yml cache dir created" || echo "  FAIL: yml cache dir missing"
[ -s mcache/pr.json ] && echo "  OK: output delivered into yml cache dir" || echo "  FAIL: yml cache output missing"
rm -f .mutineer.yml

echo; echo "== 18i: cache dir whose name ends in a newline (#394 review) =="
printf 'cache_dir: "nlcache\\n"\n' > .mutineer.yml
nl_out="nlcache"$'\n'"/pr.json"
run_step case18i STUB_EXIT=0 OUTPUT="$nl_out"
[ -s "$nl_out" ] && echo "  OK: newline-ended cache dir created" || echo "  FAIL: newline-ended cache dir output missing"
[ -e nlcache ] && echo "  FAIL: created the cache dir without its newline" || echo "  OK: no truncated cache dir"
rm -f .mutineer.yml

echo; echo "== 18d: cache dir from extra-args, as two words (#340) =="
run_step case18d STUB_EXIT=0 OUTPUT="xcache/pr.json" EXTRA_ARGS="--cache-dir xcache"
[ -s xcache/pr.json ] && echo "  OK: extra-args cache dir created" || echo "  FAIL: extra-args cache dir output missing"

echo; echo "== 18e: cache dir from extra-args, with = (#340) =="
run_step case18e STUB_EXIT=0 OUTPUT="ecache/pr.json" EXTRA_ARGS="--cache-dir=ecache"
[ -s ecache/pr.json ] && echo "  OK: extra-args = cache dir created" || echo "  FAIL: extra-args = cache dir output missing"

echo; echo "== 18f: cache dir from a short extra-args form the CLI accepts (#340) =="
run_step case18f STUB_EXIT=0 OUTPUT="scache/pr.json" EXTRA_ARGS="--cache=scache"
[ -s scache/pr.json ] && echo "  OK: short-form cache dir created" || echo "  FAIL: short-form cache dir output missing"

echo; echo "== 18g: the CLI names the cache dir (#394) =="
run_step case18g STUB_EXIT=0 OUTPUT="zcache/pr.json" STUB_CONFIG="zcache"
[ -s zcache/pr.json ] && echo "  OK: CLI-named cache dir created" || echo "  FAIL: the action did not ask the CLI for cache_dir"

echo; echo "== 18h: an older CLI without the config command falls back (#394) =="
run_step case18h STUB_EXIT=0 OUTPUT="ocache/pr.json" EXTRA_ARGS="--cache=ocache" STUB_CONFIG="old"
[ -s ocache/pr.json ] && echo "  OK: fallback cache dir created" || echo "  FAIL: fallback cache dir output missing"

echo; echo "== 13b: the CLI names the baseline, output is that file (#394) =="
mkdir -p "$SCRATCH/case13b"
cp "$SCRATCH/report.json" "$SCRATCH/case13b/baseline.json"
before=$(cksum "$SCRATCH/case13b/baseline.json")
run_step case13b STUB_EXIT=1 OUTPUT="$SCRATCH/case13b/baseline.json" STUB_CONFIG="$SCRATCH/case13b/baseline.json"
[ "$(cksum "$SCRATCH/case13b/baseline.json")" = "$before" ] && echo "  OK: CLI-named baseline kept" || echo "  FAIL: CLI-named baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: the action did not ask the CLI for baseline" || echo "  OK: CLI-named baseline rejected before running"

echo; echo "== 14c: an older CLI without the config command, abbreviated baseline (#394) =="
before=$(cksum "$SCRATCH/case14/baseline.json")
run_step case14c STUB_EXIT=1 OUTPUT="$SCRATCH/case14/baseline.json" EXTRA_ARGS="--base $SCRATCH/case14/baseline.json" STUB_CONFIG="old"
[ "$(cksum "$SCRATCH/case14/baseline.json")" = "$before" ] && echo "  OK: fallback baseline kept" || echo "  FAIL: fallback baseline was replaced"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: mutineer ran on the fallback baseline" || echo "  OK: fallback baseline rejected before running"

# == 19: one table of unusual path names, run through every path input (#401) ==
# Each name goes through every input that takes a path. A row asserts the
# files and folders the Action leaves, not only its exit code. extra-args is
# split on whitespace by design, so names with a space or a newline skip the
# extra-args rows. A known gap prints TABLE-GAP while it fails, and FAIL once
# it passes, so the list cannot go stale.
echo; echo "== 19: unusual path names through every path input (#401) =="
rm -rf .mutineer .mutineer.yml
TABLE_LABELS=(space newline dash glob unicode tilde)
TABLE_NAMES=("sp ace" "nl"$'\n' "-dash" "gl*ob" "ünï" "~tl")
# " row/label=#issue " entries while a row still fails, space-separated.
KNOWN_GAPS=""
children() { ruby -e 'print Dir.children(".").sort.inspect'; }
CLEAN_TREE="$(children; printf .)"
why() { echo "$*" > "$SCRATCH/table-why"; return 1; }
# Runs one row, removes what it made, and checks that nothing else was left.
table_row() { # row, label, name, the row's function
  local row=$1 label=$2 name=$3 fn=$4 ok=0 gap=""
  : > "$SCRATCH/table-why"
  rm -rf "$SCRATCH/t"
  "$fn" "$name" > "$SCRATCH/table-row.log" 2>&1 || ok=1
  rm -rf -- "./$name" .mutineer.yml
  if [ "$ok" = 0 ] && [ "$(children; printf .)" != "$CLEAN_TREE" ]; then
    why "left a stray entry: $(children)"; ok=1
  fi
  rm -rf -- "${name%%[[:space:]]*}"
  case "$KNOWN_GAPS" in *" $row/$label="*) gap="${KNOWN_GAPS#*" $row/$label="}"; gap="${gap%% *}" ;; esac
  if [ "$ok" = 0 ] && [ -z "$gap" ]; then echo "  TABLE-OK: $row/$label"
  elif [ "$ok" = 0 ]; then echo "  FAIL: $row/$label passes now; remove it from KNOWN_GAPS ($gap)"
  elif [ -n "$gap" ]; then echo "  TABLE-GAP: $row/$label ($gap)"
  else echo "  FAIL: $row/$label: $(cat "$SCRATCH/table-why")"
  fi
}
baseline_rejected() { # name: the baseline is untouched and the run refused
  [ "$(cat -- "./$1")" = "{}" ] || why "baseline was replaced" || return
  [ -s "$SCRATCH/stub-args.txt" ] && { why "mutineer ran on a same-file baseline"; return; }
  grep -q 'are the same file' "$SCRATCH/t/stdout.txt" || why "no same-file error" || return
  case "$1" in
    *$'\n'*) grep -q '%0A' "$SCRATCH/t/stdout.txt" || why "same-file error dropped a newline" ;;
  esac
}

# output: a folder and a file with the name.
row_output() {
  mkdir -- "./$1"
  run_step t STUB_EXIT=0 OUTPUT="$1/$1"
  [ -s "./$1/$1" ] || why "report not delivered to output" || return
  local got
  # -Eutf-8: with no locale Ruby reads the file as US-ASCII and the match raises on the unicode row.
  got="$(ruby -Eutf-8 -e 'print File.read(ARGV[0])[/^report<<(\S+)\n(.*)\n\1$/m, 2], "."' "$SCRATCH/t/gh-output.txt")"
  [ "${got%.}" = "$(pwd -P)/$1/$1" ] || why "report= is not the output path"
}
# output under a missing cache folder that .mutineer.yml names.
row_yml_cache() {
  ruby -ryaml -e 'File.write(".mutineer.yml", {"cache_dir" => ARGV[0]}.to_yaml)' -- "$1"
  run_step t STUB_EXIT=0 OUTPUT="$1/pr.json"
  [ -s "./$1/pr.json" ] || why "cache folder not created or report not delivered"
}
# output under a missing cache folder that extra-args names.
row_args_cache() {
  run_step t STUB_EXIT=0 OUTPUT="$1/pr.json" EXTRA_ARGS="--cache-dir=$1"
  [ -s "./$1/pr.json" ] || why "cache folder not created or report not delivered"
}
# baseline input, output the same file.
row_baseline() {
  echo "{}" > "./$1"
  run_step t STUB_EXIT=1 OUTPUT="$1" BASELINE="$1"
  baseline_rejected "$1"
}
# baseline from .mutineer.yml, output the same file.
row_yml_baseline() {
  echo "{}" > "./$1"
  ruby -ryaml -e 'File.write(".mutineer.yml", {"baseline" => ARGV[0]}.to_yaml)' -- "$1"
  run_step t STUB_EXIT=1 OUTPUT="$1"
  baseline_rejected "$1"
}
# baseline from extra-args, output the same file.
row_args_baseline() {
  echo "{}" > "./$1"
  run_step t STUB_EXIT=1 OUTPUT="$1" EXTRA_ARGS="--baseline=$1"
  baseline_rejected "$1"
}
# working-directory: the annotation file= field keeps the escaped name.
row_workdir() {
  run_step t WORKING_DIRECTORY="$1"
  local want="${1//%/%25}"
  want="${want//$'\n'/ }"; want="${want//:/%3A}"; want="${want//,/%2C}"
  grep -qF -- "::error file=$want/lib/calc.rb,line=20," "$SCRATCH/t/stdout.txt" || why "annotation file= lost the name"
}

for i in "${!TABLE_NAMES[@]}"; do
  name="${TABLE_NAMES[$i]}" label="${TABLE_LABELS[$i]}"
  table_row output "$label" "$name" row_output
  table_row baseline "$label" "$name" row_baseline
  table_row yml-baseline "$label" "$name" row_yml_baseline
  table_row workdir "$label" "$name" row_workdir
  case "$name" in
    # A leading `~` is a home shortcut for cache_dir (CLI expand_path), not a
    # literal folder name under cwd, so the cache-dir rows do not apply.
    "~"*) echo "  TABLE-SKIP: yml-cache/$label, args-cache/$label (~ cache_dir is home-relative)" ;;
    *) table_row yml-cache "$label" "$name" row_yml_cache ;;
  esac
  case "$name" in
    *[[:space:]]*) echo "  TABLE-SKIP: args-cache/$label, args-baseline/$label (extra-args splits on whitespace)" ;;
    "~"*) table_row args-baseline "$label" "$name" row_args_baseline ;;
    *)
      table_row args-cache "$label" "$name" row_args_cache
      table_row args-baseline "$label" "$name" row_args_baseline
      ;;
  esac
done

# A cache directory and an output parent that differ only by a newline are
# not the same folder. Creating the parent would put the report beside the
# cache, not in it.
echo; echo "== 19b: cache dir and output parent differ by a newline =="
rm -rf .mutineer.yml plain $'plain\n'
ruby -ryaml -e 'File.write(".mutineer.yml", {"cache_dir" => "plain"}.to_yaml)'
run_step t19b STUB_EXIT=0 OUTPUT=$'plain\n/pr.json'
if [ -d $'plain\n' ] || [ -d plain ]; then
  echo "  FAIL: created a folder that is not the cache dir"
elif grep -q 'no such directory' "$SCRATCH/t19b/stdout.txt"; then
  echo "  OK: newline parent is not the cache dir"
else
  echo "  FAIL: expected a missing-directory error"
fi
ruby -ryaml -e 'File.write(".mutineer.yml", {"cache_dir" => ARGV[0]}.to_yaml)' -- $'plain\n'
run_step t19c STUB_EXIT=0 OUTPUT=$'plain\n/pr.json'
[ -s $'plain\n/pr.json' ] && echo "  OK: newline cache dir created" || echo "  FAIL: newline cache dir not created"
rm -rf -- plain $'plain\n' .mutineer.yml

# A missing dash-leading parent that is not the cache dir must exit 2 without
# creating the folder (ruby must see ARGV, not switches) (#401 OCR).
echo; echo "== 19d: dash-leading output parent is not the cache dir =="
rm -rf .mutineer.yml .mutineer -- -dash
run_step t19d STUB_EXIT=0 OUTPUT="-dash/pr.json"
if [ -d -- "-dash" ]; then
  echo "  FAIL: created a dash-leading folder that is not the cache dir"
elif grep -q 'no such directory' "$SCRATCH/t19d/stdout.txt"; then
  echo "  OK: dash-leading parent is not the cache dir"
else
  echo "  FAIL: expected a missing-directory error"
fi
rm -rf -- -dash .mutineer.yml

# Home-relative cache_dir (~/...) must still match an absolute output parent
# under that home (CLI expand_path semantics) (#401 cubic).
echo; echo "== 19e: home-relative cache_dir matches absolute output parent =="
rm -rf .mutineer.yml
fake_home="$SCRATCH/fake-home"
rm -rf "$fake_home"
mkdir -p "$fake_home"
ruby -ryaml -e 'File.write(".mutineer.yml", {"cache_dir" => "~/mcache"}.to_yaml)'
HOME="$fake_home" run_step t19e STUB_EXIT=0 OUTPUT="$fake_home/mcache/pr.json"
[ -s "$fake_home/mcache/pr.json" ] && echo "  OK: home-relative cache dir created" || echo "  FAIL: home-relative cache dir not created"
rm -rf "$fake_home" .mutineer.yml

echo; echo "== 20: incomplete baseline run (expects the INCOMPLETE baseline line) =="
run_step case20 STUB_REPORT="$SCRATCH/report-incomplete.json"
echo "  case20 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case20/summary.md")"

echo; echo "== 21: regressed and incomplete baseline run (expects both on the baseline line) =="
run_step case21 STUB_REPORT="$SCRATCH/report-regressed-incomplete.json"
echo "  case21 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case21/summary.md")"

echo; echo "== 22: incomplete baseline run with no score (expects the nothing-scored line) =="
run_step case22 STUB_REPORT="$SCRATCH/report-nil-incomplete.json"
echo "  case22 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case22/summary.md")"

echo; echo "== 23: old gem omitted baseline completeness (expects exit 2, report preserved) =="
run_step case23 STUB_EXIT=0 STUB_REPORT="$SCRATCH/report-old-baseline.json" OUTPUT="$SCRATCH/case23/out.json"
grep -q 'baseline.incomplete' "$SCRATCH/case23/stdout.txt" && echo "  OK: old baseline report needs an upgrade" || echo "  FAIL: missing completeness silently accepted"
cmp -s "$SCRATCH/report-old-baseline.json" "$SCRATCH/case23/out.json" && echo "  OK: old baseline report delivered" || echo "  FAIL: old report changed or lost"
echo "  case23 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case23/summary.md")"

echo; echo "== 24: old gem report without a baseline (expects exit 0) =="
run_step case24 STUB_EXIT=0 STUB_REPORT="$SCRATCH/report-old-no-baseline.json"

echo; echo "== 25: a score drop hidden by rounding (#343) =="
jq '.baseline.score_before = 99.9 | .baseline.score_after = 99.9 | .baseline.new_survivors = []' "$SCRATCH/report.json" > "$SCRATCH/report-hidden-drop.json"
run_step case25 STUB_REPORT="$SCRATCH/report-hidden-drop.json"
echo "  case25 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case25/summary.md")"
echo "  case1 baseline line: $(grep -o 'Baseline: .*' "$SCRATCH/case1/summary.md")"

# #343: a baseline with a non-JSON format cannot prove completeness from the
# report, so the action needs gem 2.0.0 or later (a 2.0.0 prerelease passes).
cp "$SCRATCH/report.json" "$SCRATCH/base26.json"
# No run reaches the older floor for this case now: the v2 floor stops first. #568 removes both.
echo; echo "== 26: html format, baseline input, a 1.x gem (expects exit 2 at the v2 floor) =="
run_step case26 FORMAT=html BASELINE="$SCRATCH/base26.json" STUB_VERSION=1.0.0
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: case26 ran an old gem" || echo "  OK: case26 old gem refused before running"
v2_stop case26
grep -qx 'exit-code=2' "$SCRATCH/case26/gh-output.txt" && echo "  OK: case26 preflight sets exit-code=2" || echo "  FAIL: case26 left exit-code empty"

# No run reaches the older floor for this case now: the v2 floor stops first. #568 removes both.
echo; echo "== 26b: human format, baseline from .mutineer.yml, a 1.x gem (expects exit 2 at the v2 floor) =="
ruby -ryaml -e 'File.write(".mutineer.yml", {"baseline" => ARGV[0]}.to_yaml)' -- "$SCRATCH/base26.json"
run_step case26b FORMAT=human STUB_VERSION=1.0.0
rm -f .mutineer.yml
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: case26b ran an old gem" || echo "  OK: case26b old gem refused before running"
v2_stop case26b

# No run reaches the older floor for this case now: the v2 floor stops first. #568 removes both.
echo; echo "== 26c: html format, baseline in extra-args, a 1.x gem (expects exit 2 at the v2 floor) =="
run_step case26c FORMAT=html EXTRA_ARGS="--baseline=$SCRATCH/base26.json" STUB_VERSION=1.0.0
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: case26c ran an old gem" || echo "  OK: case26c old gem refused before running"
v2_stop case26c

echo; echo "== 26d: html format, baseline, gem 2.0.0 (expects the run, exit 1) =="
run_step case26d FORMAT=html BASELINE="$SCRATCH/base26.json" STUB_VERSION=2.0.0 STUB_EXIT=1
[ -s "$SCRATCH/stub-args.txt" ] && echo "  OK: case26d gem 2.0.0 ran" || echo "  FAIL: case26d gem 2.0.0 refused"

echo; echo "== 26e: html format, baseline, gem 2.0.0.rc1 (expects the run, exit 0) =="
run_step case26e FORMAT=html BASELINE="$SCRATCH/base26.json" STUB_VERSION=2.0.0.rc1 STUB_EXIT=0
[ -s "$SCRATCH/stub-args.txt" ] && echo "  OK: case26e prerelease ran" || echo "  FAIL: case26e prerelease refused"

echo; echo "== 26f: html format, no baseline, gem 2.0.0 (expects the run, exit 0) =="
run_step case26f FORMAT=html STUB_EXIT=0
[ -s "$SCRATCH/stub-args.txt" ] && echo "  OK: case26f ran without a baseline" || echo "  FAIL: case26f refused without a baseline"

echo; echo "== 26g: json format, baseline, gem 2.0.0 (expects the run, exit 1) =="
run_step case26g BASELINE="$SCRATCH/base26.json" STUB_EXIT=1
[ -s "$SCRATCH/stub-args.txt" ] && echo "  OK: case26g json ran" || echo "  FAIL: case26g json refused"

echo; echo "== 26h: a gem version with % and a newline is escaped in the floor message =="
run_step case26h FORMAT=html BASELINE="$SCRATCH/base26.json" STUB_VERSION=$'9%\nX'
grep -q 'resolved mutineer 9%25%0AX, but a baseline' "$SCRATCH/case26h/stdout.txt" && echo "  OK: case26h version escaped" || echo "  FAIL: case26h version not escaped"

echo; echo "== 26i: the v2 floor prints only the version token of a value with % and a newline =="
run_step case26i SINCE=none STUB_VERSION=$'0.9%\nX'
if grep -q 'resolved mutineer 0.9, but the v2 Action' "$SCRATCH/case26i/stdout.txt" && ! grep -qE '0\.9%|^X' "$SCRATCH/case26i/stdout.txt"; then echo "  OK: case26i prints only the version token"; else echo "  FAIL: case26i printed more than the version token"; fi

echo; echo "== 27: an untrustworthy run (2.0, exit 3) =="
run_step case27 STUB_EXIT=3
grep -qx 'exit-code=3' "$SCRATCH/case27/gh-output.txt" && echo "  OK: case27 sets exit-code=3" || echo "  FAIL: case27 exit-code is not 3"

echo; echo "== 28: an empty scoped report: vacuous on exit 0, a reason on exit 3 =="
jq '.summary.total = 0 | .summary.scoped = true | .survivors = [] | del(.baseline)' "$SCRATCH/report.json" > "$SCRATCH/report-empty-scoped.json"
run_step case28 STUB_EXIT=0 STUB_REPORT="$SCRATCH/report-empty-scoped.json"
grep -q 'gate is vacuous' "$SCRATCH/case28/summary.md" && echo "  OK: case28 exit 0 is vacuous" || echo "  FAIL: case28 exit 0 lost the vacuous line"
run_step case28b STUB_EXIT=3 STUB_REPORT="$SCRATCH/report-empty-scoped.json"
grep -q 'gate is vacuous' "$SCRATCH/case28b/summary.md" && echo "  FAIL: case28b exit 3 called vacuous" || echo "  OK: case28b exit 3 not vacuous"
grep -q 'No mutant ran, so the run exits 3' "$SCRATCH/case28b/summary.md" && echo "  OK: case28b names exit 3" || echo "  FAIL: case28b gives no exit-3 reason"

# == 29: a glob in test and extra-args reaches the CLI as typed (#406) ==
# Bash without globstar matches `**` as one directory level, so the Action
# passed 2 of the 4 test files here. The CLI expands the pattern itself.
# OUTPUT is set so the `mutineer config` call gets extra-args too.
echo; echo "== 29: globs in test and extra-args are not expanded by bash (#406) =="
mkdir -p test/a/b spec/a/b lib/sub
touch test/top_test.rb test/a/one_test.rb test/a/two_test.rb test/a/b/deep_test.rb
touch spec/a/one_spec.rb spec/a/two_spec.rb lib/one.rb lib/two.rb lib/sub/three.rb
run_step case29 TESTS='test/**/*_test.rb test/a' OUTPUT="out29.json" EXTRA_ARGS='--test spec/**/*_spec.rb --only Calc#a*' STUB_EXIT=0
want29='STUB-ARGS: run lib/calc.rb --test test/**/*_test.rb --test test/a --threshold 90 --format json --output'
got29="$(cat "$SCRATCH/stub-args.txt")"
case "$got29" in
  "$want29 "*" --test spec/**/*_spec.rb --only Calc#a*") echo "  OK: case29 patterns passed as typed" ;;
  *) echo "  FAIL: case29 patterns changed: $got29" ;;
esac
# The CLI takes no glob for a source, so bash still expands one, at one level.
run_step case29b SOURCES='lib/*.rb' STUB_EXIT=0
case "$(cat "$SCRATCH/stub-args.txt")" in
  "STUB-ARGS: run lib/one.rb lib/two.rb --threshold 90 "*) echo "  OK: case29b source glob still expands" ;;
  *) echo "  FAIL: case29b sources: $(cat "$SCRATCH/stub-args.txt")" ;;
esac
rm -rf test spec lib/sub lib/one.rb lib/two.rb out29.json

# == 30: a report with tests_narrowed gets the Tests line (#553) ==
echo; echo "== 30: tests_narrowed gives a Tests line =="
jq '.summary.tests_narrowed = true' "$SCRATCH/report.json" > "$SCRATCH/report-narrowed.json"
run_step case30 STUB_EXIT=0 STUB_REPORT="$SCRATCH/report-narrowed.json"
grep -q '^Tests: this run used only the test files paired' "$SCRATCH/case30/summary.md" && echo "  OK: case30 narrowed run has a Tests line" || echo "  FAIL: case30 no Tests line"
grep -q '^Tests:' "$SCRATCH/case1/summary.md" && echo "  FAIL: case1 gained a Tests line" || echo "  OK: case1 has no Tests line"

# The v2 Action installs only a 2.x gem (#633). Step 0 runs with a stub
# `gem` that records its arguments.
echo; echo "== 31: install step pins 2.x when version is blank (#633) =="
ruby -ryaml -e 'puts YAML.load_file("'"$ROOT"'/action.yml").dig("runs","steps",0,"run")' > "$SCRATCH/install.sh"
mkdir -p "$SCRATCH/gembin"
cat > "$SCRATCH/gembin/gem" <<STUB
#!/usr/bin/env bash
printf '%s|' "\$@" > "$SCRATCH/gem-args.txt"
STUB
chmod +x "$SCRATCH/gembin/gem"
run_install() { # version input
  : > "$SCRATCH/gem-args.txt"
  env -i PATH="$SCRATCH/gembin:$PATH" HOME="$HOME" VERSION="$1" bash -e -o pipefail "$SCRATCH/install.sh" >/dev/null 2>&1
  cat "$SCRATCH/gem-args.txt"
}
[ "$(run_install "")" = "install|mutineer|-v|~> 2.0|--no-document|" ] && echo "  OK: blank version installs ~> 2.0" || echo "  FAIL: blank version args: $(run_install "")"
[ "$(run_install "2.0.1")" = "install|mutineer|-v|2.0.1|--no-document|" ] && echo "  OK: written version passed as given" || echo "  FAIL: written version args: $(run_install "2.0.1")"

# The run step stops on a 1.x gem, before mutineer runs (#633). A
# prerelease of 2.0 counts as 2.0; the last 1.x still stops.
echo; echo "== 32: a 1.x gem stops the v2 Action (#633) =="
run_step case32 STUB_EXIT=0 STUB_VERSION=1.12.0
grep -q 'davidteren/mutineer@v1' "$SCRATCH/case32/stdout.txt" && echo "  OK: 1.x message names @v1" || echo "  FAIL: 1.x message misses @v1"
grep -qx 'exit-code=2' "$SCRATCH/case32/gh-output.txt" && echo "  OK: case32 preflight sets exit-code=2" || echo "  FAIL: case32 left exit-code empty"
grep -q "'version' input" "$SCRATCH/case32/stdout.txt" && echo "  OK: gem-install 1.x message names the 'version' input" || echo "  FAIL: gem-install 1.x message misses the 'version' input"
[ -s "$SCRATCH/stub-args.txt" ] && echo "  FAIL: a 1.x gem ran" || echo "  OK: a 1.x gem never runs"
run_step case32b STUB_EXIT=0 STUB_VERSION=2.0.0.rc1
run_step case32c STUB_EXIT=0 STUB_VERSION=1.99.0
run_step case32e STUB_EXIT=0 STUB_VERSION='mutineer 1.12.0'
mkdir -p "$SCRATCH/bundlebin"
cat > "$SCRATCH/bundlebin/bundle" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "exec" ] && shift
exec "$@"
STUB
chmod +x "$SCRATCH/bundlebin/bundle"
run_step case32d STUB_EXIT=0 STUB_VERSION=1.12.0 USE_BUNDLER=true PATH="$SCRATCH/bundlebin:$PATH"
grep 'davidteren/mutineer@v1' "$SCRATCH/case32d/stdout.txt" | grep -q 'in the Gemfile' && echo "  OK: Gemfile 1.x message names @v1" || echo "  FAIL: Gemfile 1.x message misses @v1 or the Gemfile"
grep -q "'version' input" "$SCRATCH/case32d/stdout.txt" && echo "  FAIL: Gemfile 1.x message names the 'version' input" || echo "  OK: Gemfile 1.x message does not name the 'version' input"

# The CLI of a 2.x gem expands a glob in `test` that bash leaves as typed (#646).
# MARKS comes from the CLI's Pairing::TEST_GLOB_MARK (the Ruby test sets it).
# It does not guard the Action's own mark list: the v2 floor stops an older gem
# before that list, and #568 removes it. Only the five plain characters below
# are compared with the CLI's marks.
echo; echo "== 33: a glob that matched no file runs on 2.x and stops at the v2 floor on 1.x (#646) =="
rm -rf glob33 && mkdir -p glob33/dir && : > 'glob33/a[b_test.rb' && : > glob33/m1_test.rb
glob_case() { # label, tests value, gem version, expected exit
  run_step "g33-$1" STUB_EXIT=0 STUB_VERSION="$3" TESTS="$2" > "$SCRATCH/g33.out"
  if grep -q "exit=$4\$" "$SCRATCH/g33.out" && { [ "$4" != 2 ] || v2_stop "g33-$1" | grep -q OK; }; then echo "  GLOB-OK: $1"; else echo "  FAIL: $1 expected exit $4, got $(head -1 "$SCRATCH/g33.out")"; fi
}
marks="${MARKS:-}"
[ -n "$marks" ] || echo "  FAIL: MARKS is empty (run through test/action_harness_test.rb)"
# No old row reaches the 1.9.0 glob floor now: the v2 floor stops first. #568 removes both.
i=0
while [ $i -lt ${#marks} ]; do
  c="${marks:$i:1}"
  glob_case "mark$i-old" "glob33/no${c}pe_test.rb" 1.8.0 2
  glob_case "mark$i-new" "glob33/no${c}pe_test.rb" 2.0.0 0
  i=$((i + 1))
done
for c in ']' '}' '!' '+' '^'; do
  case "$marks" in *"$c"*) echo "  FAIL: '$c' is now a mark; update this list" ;; esac
  glob_case "plain-$c" "glob33/no${c}pe_test.rb" 2.0.0 0
done
glob_case existing-bracket-file 'glob33/a[b_test.rb' 2.0.0 0
glob_case matched-glob 'glob33/m*_test.rb' 2.0.0 0
glob_case directory 'glob33/dir' 2.0.0 0
glob_case missing-plain 'glob33/missing_test.rb' 2.0.0 0
# No run reaches the older floor for this case now: the v2 floor stops first. #568 removes both.
run_step case33 STUB_EXIT=0 STUB_VERSION=1.8.0 TESTS='glob33/**/*_test.rb'
v2_stop case33
grep -qx 'exit-code=2' "$SCRATCH/case33/gh-output.txt" && echo "  OK: case33 preflight sets exit-code=2" || echo "  FAIL: case33 left exit-code empty"
# The CLI expands a leading ~ before it checks a path; bash does not.
mkdir -p "$SCRATCH/home33" && : > "$SCRATCH/home33/t[x]_test.rb"
run_step case33b STUB_EXIT=0 STUB_VERSION=2.0.0 HOME="$SCRATCH/home33" TESTS='~/t[x]_test.rb' > "$SCRATCH/g33.out"
grep -q 'exit=0$' "$SCRATCH/g33.out" && echo "  OK: a ~/ test file with a bracket runs on 2.0.0" || echo "  FAIL: a ~/ test file with a bracket was stopped"
# A failed --version probe must not claim the gem is too old.
run_step case33c STUB_EXIT=0 STUB_VERSION_FAIL=1 TESTS='glob33/no*pe_test.rb' > "$SCRATCH/g33.out"
if grep -q 'exit=0$' "$SCRATCH/g33.out" && ! grep -q '1.9.0 or later' "$SCRATCH/case33c/stdout.txt"; then echo "  OK: a failed version probe skips the glob check"; else echo "  FAIL: a failed version probe stopped the run: $(cat "$SCRATCH/g33.out")"; fi
grep -q '::warning::mutineer: could not read the gem version' "$SCRATCH/case33c/stdout.txt" && echo "  OK: a failed version probe warns" || echo "  FAIL: a failed version probe gave no warning"
run_step case33d GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main SINCE=none STUB_EXIT=0 STUB_VERSION_FAIL=1
grep -q 'needs >= 1.0.0' "$SCRATCH/case33d/stdout.txt" && echo "  FAIL: a failed version probe hit the since floor" || echo "  OK: a failed version probe skips the since floor"
run_step case33e GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main STUB_EXIT=0 STUB_VERSION_FAIL=1
grep -q 'needs >= 1.0.0' "$SCRATCH/case33e/stdout.txt" && echo "  FAIL: a failed version probe hit the PR since floor" || echo "  OK: a failed version probe skips the PR since floor"
rm -rf glob33

# Other gems beside the 2.x gem on a self-hosted runner (#693): the run step
# pins the version that the install step's requirement selects. RubyGems runs
# the newest installed gem for a plain command, so that is 3.0.0 here.
echo; echo "== 34: the 2.x gem runs beside an installed 1.x and 3.x gem (#693) =="
mkdir -p "$SCRATCH/gems/specifications"
for v in 1.9.0 2.0.0 2.1.0 3.0.0; do
  cat > "$SCRATCH/gems/specifications/mutineer-$v.gemspec" <<SPEC
Gem::Specification.new { |s| s.name = "mutineer"; s.version = "$v"; s.summary = "stub"; s.authors = ["harness"] }
SPEC
done
run_pin() { # case name, then env overrides
  run_step "$@" STUB_EXIT=0 GEM_HOME="$SCRATCH/gems" GEM_PATH="$SCRATCH/gems"
}
ran_with() { # label, expected pin: the CLI ran, and each call had this pin
  if [ -s "$SCRATCH/stub-args.txt" ] && [ "$(sort -u "$SCRATCH/stub-pin.txt")" = "STUB-PIN: $2" ]; then
    echo "  OK: $1"
  else
    echo "  FAIL: $1; pins: $(sort -u "$SCRATCH/stub-pin.txt" | tr '\n' ' ')"
  fi
}
run_pin case34 STUB_VERSION=3.0.0
ran_with "case34 pins the newest 2.x gem in each call" _2.1.0_
grep -q '::error::' "$SCRATCH/case34/stdout.txt" && echo "  FAIL: case34 printed an error: $(grep '::error::' "$SCRATCH/case34/stdout.txt")" || echo "  OK: case34 prints no error"
# The run step runs the project's tests, so it must not set VERSION for them.
ruby -ryaml -e 'env = YAML.load_file(ARGV[0]).dig("runs", "steps", 1, "env"); exit(env.key?("MUTINEER_VERSION_INPUT") && !env.key?("VERSION") ? 0 : 1)' -- "$ROOT/action.yml" && echo "  OK: the run step does not set VERSION" || echo "  FAIL: the run step sets VERSION"
run_pin case34b STUB_VERSION=3.0.0 MUTINEER_VERSION_INPUT=2.0.0
ran_with "case34b pins the version input" _2.0.0_
run_pin case34g STUB_VERSION=3.0.0 MUTINEER_VERSION_INPUT='>= 1.8'
ran_with "case34g: a 1.x or 3.x gem that the range also fits does not change the gem that runs" _2.1.0_
run_pin case34h STUB_VERSION=3.0.0 MUTINEER_VERSION_INPUT='>= 2.0, < 2.1'
ran_with "case34h reads a comma range" _2.0.0_
run_pin case34c STUB_VERSION=3.0.0 MUTINEER_VERSION_INPUT=1.9.0
v2_stop case34c
grep -q "resolved mutineer 1.9.0.*leave the 'version' input blank" "$SCRATCH/case34c/stdout.txt" && ! grep -q 'could not pin' "$SCRATCH/case34c/stdout.txt" && echo "  OK: case34c message names only the version input" || echo "  FAIL: case34c message: $(cat "$SCRATCH/case34c/stdout.txt")"
run_pin case34d STUB_VERSION=2.0.0 USE_BUNDLER=true PATH="$SCRATCH/bundlebin:$PATH"
ran_with "case34d never pins with Bundler" none
# A wrapper of another gem folder, which holds only the 1.x gem: each 2.x pin fails.
run_pin case34e STUB_VERSION=1.9.0 STUB_PIN_FAIL=1
v2_stop case34e
grep -q "could not pin the 'version' input, so the plain command ran mutineer 1.9.0\..*uninstall the other mutineer gem from this runner, or set 'use-bundler: true'" "$SCRATCH/case34e/stdout.txt" && ! grep -q "leave the 'version' input blank" "$SCRATCH/case34e/stdout.txt" && echo "  OK: case34e says the pin failed" || echo "  FAIL: case34e message: $(cat "$SCRATCH/case34e/stdout.txt")"
run_pin case34f STUB_VERSION=3.0.0 STUB_IGNORE_PIN=1
ran_with "case34f runs the plain command when the pin is not read" none
grep -q 'unknown command' "$SCRATCH/case34f/stderr.txt" && echo "  FAIL: case34f gave the pin to the CLI" || echo "  OK: case34f gives the CLI no pin"
run_pin case34i STUB_VERSION=3.0.0 STUB_PIN_FAIL=1
ran_with "case34i runs the plain command when the pinned command fails" none
