# frozen_string_literal: true

require "json"
require "set"
require_relative "config" # for Mutineer::ConfigError
require_relative "fs_path"
require_relative "mutant_id"
require_relative "project_path"

module Mutineer
  # CI baseline/delta gating. A baseline is a prior
  # `mutineer run --format json` document (no bespoke format to version).
  # Diff the current run against it by survivor id: a NEW survivor
  # (id present now, absent in the baseline) OR a score drop is a regression the
  # CLI turns into exit 1 (an incomplete run exits 3). Pure data, stdlib `json` only, no fork, no Rails, so
  # it is testable in isolation from a canned JSON + a hand-built AggregateResult.
  class Baseline
    # The verdict of diffing a current run against the baseline.
    #   new_survivors   - current Result objects whose id is absent from
    #                     the baseline (the regressions to name). An id that
    #                     either report lists as a dropped repeat (`copies`)
    #                     names the same mutant (#566).
    #   fixed_survivors - baseline survivor hashes that this run killed or
    #                     ignored, or that it no longer has (informational, never
    #                     gates). Empty when this run has no results, or either
    #                     side is diff-scoped: an out-of-scope baseline survivor
    #                     was never re-tested, so absence does not mean fixed.
    #                     A partial run counts only known kills and ignores.
    #                     A stored id is matched through `copies` too (#566).
    #   unverified_survivors - baseline survivor hashes whose current result is
    #                     undecided (not killed, survived or ignored: an error,
    #                     a timeout, ran_at_load, no_coverage and so on), each
    #                     with its current `status`. Not fixed, and never gates.
    #                     Omitted ids in a partial or empty unscoped run use
    #                     `not_run`, a baseline-only label, not a Result status.
    #                     An absent id with a stored path from another machine
    #                     uses `foreign_path`, also baseline-only (#343), in a
    #                     full run with results, given sources and a selected
    #                     operator. With `sources: nil` it counts as fixed.
    #                     Filled on a diff-scoped side too (#283, #286).
    #   score_drop      - the exact score fell by more than epsilon (see
    #                     #diff). nil on either side skips the check, and a
    #                     diff-scoped run (`scoped: true`), a partial run
    #                     (`partial: true`) or a selection_gap never sets it.
    #                     score_before and score_after are rounded, so a drop
    #                     can show with equal values.
    #   score_comparable - the two scores share a denominator (neither side was
    #                     diff-scoped, the run was not partial, its selection
    #                     covers the baseline's, and both are non-nil), so a
    #                     consumer may render them side by side. False means the
    #                     score-drop check was skipped, not that it passed.
    #   selection_gap   - why this run's operators or sources do not cover the
    #                     baseline's, as text, or nil (#651). nil also when the
    #                     baseline records no selection, and on a diff-scoped
    #                     side or a partial run. A missing score does not clear
    #                     it.
    #   regressed       - any new survivors OR a score drop.
    #   incomplete      - the run fails the completeness rule
    #                     (AggregateResult#incomplete?, #78). The CLI fails a
    #                     `--baseline` run on it (exit 3) as well as on
    #                     `regressed` (exit 1).
    Delta = Data.define(:new_survivors, :fixed_survivors,
                        :score_before, :score_after, :score_drop, :score_comparable, :regressed,
                        :unverified_survivors, :incomplete, :selection_gap) do
      # @param unverified_survivors [Array<Hash>] stored survivors this run did not decide.
      # @param incomplete [Boolean] the run fails the completeness rule.
      # @param selection_gap [String, nil] why this run's selection does not cover the baseline's.
      # @return [void]
      def initialize(unverified_survivors: [], incomplete: false, selection_gap: nil, **) = super
    end

    # The statuses that decide a mutant. Any other current result for a stored
    # survivor leaves it unverified, not fixed.
    DECIDED = %i[killed survived ignored].freeze

    # How to make a report that {.load} takes, for its two "make it again" errors.
    NEW_BASELINE_STEPS = "Make a new baseline: run this version one time with no baseline (leave out " \
                         "--baseline, or take the baseline key out of .mutineer.yml for that run), with " \
                         "--no-since and --no-fail-fast, with no --only flag and no only: key, and with " \
                         "--format json --output <new file>."

    # Load a prior --format json run. Raises ConfigError (NOT exit: a data class
    # must never kill the host) on a missing/unreadable file, unparseable JSON,
    # a doc that is not a baseline shape, or a report whose
    # `summary.id_format` is not {MutantId::FORMAT}. A missing key or `2` is a
    # 1.x report. Any other value is a format this version does not read. The
    # CLI maps the error to exit 2 (usage) like every other bad-path flag.
    #
    # @param path [String] baseline JSON file path.
    # @return [Mutineer::Baseline] baseline object.
    # @raise [Mutineer::ConfigError] when the file is missing or invalid.
    def self.load(path)
      doc = JSON.parse(File.read(path, encoding: "UTF-8"))
      if doc.is_a?(Hash) && doc["merged_matrix"] == true
        raise ConfigError, "#{path} is a merged kill matrix from mutineer matrix merge and lists no " \
                           "survivors; use the --format json report of a mutineer run as the baseline"
      end
      unless doc.is_a?(Hash) && doc["schema_version"] && doc["survivors"].is_a?(Array)
        raise ConfigError, "not a Mutineer JSON report: #{path}"
      end
      # A diff-scoped report covers only that diff's mutants: used as a
      # baseline, every survivor outside the original diff would read as a NEW
      # regression, and its score shares no denominator with any other run.
      # Refuse loudly (exit 2 via the CLI) rather than gate unreliably.
      summary = doc["summary"].is_a?(Hash) ? doc["summary"] : {}
      if summary["scoped"] == true
        raise ConfigError, "#{path} was written by a --since run and covers only that diff's " \
                           "mutants; regenerate the baseline from a full run " \
                           "(use --no-since if .mutineer.yml sets since:)"
      end
      # An --only or fail-fast report can leave out survivors, and each one
      # would read as new (#652).
      if summary["partial"] == true
        raise ConfigError, "#{path} was written by a --fail-fast or --only run and can leave out survivors. " \
                           "#{NEW_BASELINE_STEPS}"
      end
      # No report has a path with a NUL byte. File.exist? would raise on it in
      # #diff, after all the mutants ran.
      files = [*summary["sources"], *doc["survivors"].grep(Hash).map { |entry| entry["file"] }]
      if files.grep(String).any? { |file| file.include?("\0") }
        raise ConfigError, "not a Mutineer JSON report: #{path} (a file path has a NUL byte)"
      end
      if (found = MutantId.format_problem(doc))
        raise ConfigError, "#{path} has #{found}. This version reads only " \
                           "id_format #{MutantId::FORMAT} (#508). #{NEW_BASELINE_STEPS}"
      end

      new(doc)
    rescue JSON::ParserError => e
      raise ConfigError, "invalid baseline JSON in #{path}: #{e.message}"
    end

    attr_reader :score

    # The strategy (`reload`, `redefine` or `full_reload`) of the run that recorded this
    # baseline, from `summary.strategy` (2.0). nil for a report without the
    # key, so for each 1.x baseline.
    #
    # @return [String, nil]
    attr_reader :strategy

    # Builds a baseline from a JSON document.
    #
    # The baseline retains the survivor document, score, and scope marker from
    # the JSON report. A report whose `summary.scoped` is true came from a
    # `--since` run: its score covers only changed-line mutants, so later diffs
    # must not compare a full-run score against it.
    #
    # @param doc [Hash] parsed JSON document.
    def initialize(doc)
      @survivors = doc["survivors"] || []
      @score = doc.dig("summary", "score")
      # The exact counts behind the rounded score (#343).
      @killed = doc.dig("summary", "killed")
      @survived = doc.dig("summary", "survived")
      # Strict literal true only: a malformed value (say the STRING "false" in a
      # hand-edited baseline) must not silently disable the score-drop gate.
      @scoped = doc.dig("summary", "scoped") == true
      strategy = doc.dig("summary", "strategy")
      @strategy = strategy.is_a?(String) ? strategy : nil
      # The selection of the baseline run (#651). nil when the report has none.
      @sources, @operators = %w[sources operators].map do |key|
        list = doc.dig("summary", key)
        list if list.is_a?(Array) && list.all?(String)
      end
    end

    # Diff a current AggregateResult against this baseline by survivor id.
    # `epsilon` tolerates a score drop of that many percentage points (default
    # 0.0 = any drop gates). The drop is measured on the exact score,
    # `killed / (killed + survived)` from the counts of both reports, not on the
    # rounded `summary.score` (#343).
    #
    # A stored survivor is fixed only when this run killed it, ignored it, or no
    # longer has it. When its current result is undecided (an error, a timeout,
    # ran_at_load, no_coverage, ...) the run says nothing about it, so it goes
    # to Delta#unverified_survivors instead. Delta#incomplete carries the
    # completeness rule, so a broken run that errors every stored survivor
    # fails `--baseline` rather than reading as a fix (#283). An empty run
    # cannot verify a fix, so it reports no fixed survivors.
    # `partial: true` marks a run that can omit mutants (`--only`): known kills
    # and ignores still count as fixes, but absent ids do not, and the score
    # check is skipped (#570).
    # Those absent ids are unverified with the baseline-only `not_run` label.
    # With source/operator selections, an absent id outside the selection is
    # also `not_run`. A deleted project file still counts as a genuine fix.
    #
    # `scoped: true` marks the current run as diff-scoped (`--since`): its score
    # is computed over only the changed-line mutants, a different denominator
    # from a full-run baseline, so comparing the two scores manufactures false
    # regressions. A scoped diff keeps the new-survivor gate (ids compare
    # fine across scopes) and still reports both scores, but never sets
    # score_drop.
    #
    # Survivors match on the current id only. {.load} refuses a baseline of
    # old-format ids (2.0).
    #
    # Two operators can make the same edit on one line, and a run keeps one
    # copy and drops the others (`copies`). The kept copy can differ between
    # the baseline run and this run, so a stored survivor also matches a
    # current result through the ids this run dropped as repeats of it
    # (`copies:`), and through the ids its own stored `copies` list holds
    # (#566). A stored copy id is old evidence: the source can change under it
    # and MutantId can give a different edit the same id (a `"\ "` emptied
    # yesterday, a string of only a line continuation filled today, #812). So
    # any match other than the stored id equal to the result's own id also
    # needs the stored `diff` to equal this result's diff (`diff_of:`), `@@`
    # site line included. Without that evidence the link does not count, and
    # the result reads as a new survivor (loud, never a silent pass). A line
    # shift above the edit also breaks it.
    # When a stored survivor matches more than one current result, the
    # worst kind wins: a survivor, then an undecided result, then a kill or an
    # ignore. A stored edit that still survives under one id is never fixed.
    #
    # @param aggregate [Mutineer::AggregateResult] current results.
    # @param epsilon [Float] score-drop tolerance.
    # @param scoped [Boolean] current run was diff-scoped (`--since`).
    # @param partial [Boolean] current run can omit mutants (`--only` or fail-fast).
    # @param sources [Array<String>, nil] selected source paths; nil keeps full-source semantics.
    # @param unpaired [Array<String>] selected source paths that pairing dropped (no paired test).
    #   Their stored survivors are `not_run`, and they are no selection gap (#651).
    # @param operators [Array<String>, nil] selected operator names; nil keeps all-operator semantics.
    # @param copies [Hash{String => Array<String>}] this run's kept id => the ids it dropped as
    #   repeats of that edit ({JobPlan.collect_jobs}, #566).
    # @param diff_of [#call, nil] result => its unified diff text (Reporter#unified_diff); the
    #   evidence a stored `copies` id needs. nil makes every stored `copies` link count as none.
    # @param project_root [String] root that survivor `file` paths resolve against.
    # @return [Mutineer::Baseline::Delta] delta summary.
    def diff(aggregate, epsilon: 0.0, scoped: false, partial: false, sources: nil, unpaired: [],
             operators: nil, copies: {}, diff_of: nil, project_root: Dir.pwd)
      current = aggregate.surviving_mutants
      source_keys = sources&.map { |path| ProjectPath.relative(path, project_root) }&.to_set
      operator_names = operators&.map(&:to_s)&.to_set

      survivor_index = match_index(current, copies)
      stored_by_id = Hash.new { |hash, id| hash[id] = [] }
      @survivors.each { |h| stored_ids(h).each { |id| stored_by_id[id] << h } }
      new_survivors = current.reject do |r|
        index = match_index([r], copies)
        index.keys.flat_map { |id| stored_by_id.fetch(id, []) }.any? { |h| stored_match(index, h, diff_of) }
      end
      undecided_index = match_index(aggregate.results.reject { |r| DECIDED.include?(r.status) }, copies)
      fixed_index = match_index(aggregate.results.select { |r| r.killed? || r.ignored? }, copies)
      # Under a diff-scoped side an out-of-scope baseline survivor was never
      # re-tested, so reporting it "fixed" would be false: empty is honest.
      unscoped = !scoped && !@scoped
      fixed = []
      unverified = []
      @survivors.each do |h|
        next if stored_match(survivor_index, h, diff_of)

        if (r = stored_match(undecided_index, h, diff_of))
          unverified << h.merge("status" => r.status.to_s)
        elsif unscoped
          status = if stored_match(fixed_index, h, diff_of) then nil
                   elsif partial || aggregate.total.zero? then "not_run"
                   else absent_status(h, source_keys, operator_names, project_root)
                   end
          status ? unverified << h.merge("status" => status) : fixed << h
        end
      end

      current_score = aggregate.mutation_score
      # nil-score discipline (mirrors Reporter#exit_code): a score absent on
      # either side cannot be compared. Skip the drop check, keep the new-
      # survivor check. Same when EITHER side is diff-scoped (the current run
      # via `scoped:`, or the stored baseline via its `summary.scoped` marker):
      # the denominators differ, so the scores are not comparable. A partial
      # run (`--only`) scores a part of the mutants, so its denominator differs
      # too (#570). So does a run with other operators than the baseline run, or
      # one that does not select a source of it that still exists (#651).
      gap = unscoped && !partial ? selection_gap(source_keys, unpaired, operator_names, project_root) : nil
      comparable = unscoped && !partial && gap.nil? && !@score.nil? && !current_score.nil?
      score_drop = comparable && score_dropped?(aggregate, epsilon)

      Delta.new(new_survivors: new_survivors, fixed_survivors: fixed,
                score_before: @score, score_after: current_score,
                score_drop: score_drop, score_comparable: comparable,
                regressed: !new_survivors.empty? || score_drop,
                unverified_survivors: unverified, incomplete: aggregate.incomplete?,
                selection_gap: gap)
    end

    private

    # Why this run's selection does not cover the baseline run's, or nil when it
    # does or when one side did not record it (#651). Another operator list
    # makes another set of mutants. A baseline source that still exists and
    # that this run does not select takes its mutants out of the score. So does
    # one outside the project: this machine cannot tell if it was deleted
    # ({#absent_status}). A deleted project file, and a source that only this run
    # has, keep the score check. So does a source that pairing dropped: a lost
    # test file must not turn the gate off. The scores are then over different
    # mutants, so only a lower score shows it (#816).
    #
    # @param source_keys [Set<String>, nil] normalized source paths of the run.
    # @param unpaired [Array<String>] selected source paths that pairing dropped.
    # @param operator_names [Set<String>, nil] selected operator names.
    # @param project_root [String] root for stored project-relative paths.
    # @return [String, nil]
    def selection_gap(source_keys, unpaired, operator_names, project_root)
      return if source_keys.nil? || operator_names.nil?

      if @operators && @operators.to_set != operator_names
        before, now = [@operators, operator_names].map { |names| names.to_a.uniq.sort.join(", ") }
        return "this run uses other operators than the baseline run (baseline: #{before}; this run: #{now})"
      end

      root = ProjectPath.root_real(project_root)
      selected = source_keys | unpaired.map { |path| ProjectPath.relative(path, root) }
      missing = (@sources || []).select do |stored|
        path = disk_path(stored, root)
        key = ProjectPath.relative(path, root)
        !selected.include?(key) && (File.absolute_path?(key) || File.exist?(ProjectPath.absolute(path, root)))
      end
      return if missing.empty?

      "this run does not mutate #{missing.size} source file(s) that the baseline run mutated (first: #{missing.min})"
    end

    # A stored path as it is on disk. A report writes each byte that is not
    # UTF-8 as `\xNN` (Reporter#utf8_text), so such a file looks deleted under
    # its stored name. A file that has the stored name itself wins. A report
    # stores `./~foo/a.rb` as `~foo/a.rb`, which ProjectPath reads as the home
    # directory of a user, so a project file or an unknown user gets its `./` back.
    #
    # @param path [String] a path from the report.
    # @param root [String] root for stored project-relative paths.
    # @return [String]
    def disk_path(path, root)
      if path.start_with?("~")
        in_project = "./#{path}"
        path = in_project if File.exist?(ProjectPath.absolute(in_project, root)) || !home?(path)
      end
      return path if File.exist?(ProjectPath.absolute(path, root))

      FsPath.read(path.b.gsub(/\\x([89A-F]\h)/n) { $1.hex.chr })
    end

    # Whether the leading `~` of a path names a home directory on this machine.
    #
    # @param path [String] a path that starts with `~`.
    # @return [Boolean]
    def home?(path)
      File.expand_path(path)
      true
    rescue ArgumentError
      false
    end

    # Whether the score fell by more than `epsilon` percentage points. Uses the
    # exact counts of both reports, like AggregateResult#meets_threshold?, so a
    # drop hidden by rounding gates and a drop inside epsilon does not (#343).
    # A stored report with no integer counts (hand-made) compares the rounded
    # scores, as before (#567).
    #
    # @param aggregate [Mutineer::AggregateResult] current results; its score is non-nil.
    # @param epsilon [Numeric] score-drop tolerance in percentage points.
    # @return [Boolean]
    def score_dropped?(aggregate, epsilon)
      counts = [@killed, @survived]
      exact = counts.all? { |n| n.is_a?(Integer) && !n.negative? } && counts.sum.positive?
      return aggregate.mutation_score < @score - epsilon unless exact

      before = Rational(@killed * 100, @killed + @survived)
      after = Rational(aggregate.killed_count * 100, aggregate.covered_count)
      after < before - epsilon.to_s.to_r
    end

    # The status of a stored survivor that a full run with results no longer
    # has, or nil when that absence counts as a fix. A missing project file is a
    # removal. A stored id outside the selected sources or operators is
    # `not_run`. A stored path outside the project that does not exist on this
    # machine (a baseline written elsewhere) is `foreign_path`: the run cannot
    # check it (#343). Matched results bypass this metadata check.
    #
    # @param stored [Hash] stored baseline survivor.
    # @param sources [Set<String>, nil] normalized selected source paths.
    # @param operators [Set<String>, nil] selected operator names.
    # @param project_root [String] root for stored project-relative paths.
    # @return [String, nil] `"not_run"`, `"foreign_path"`, or nil for fixed.
    def absent_status(stored, sources, operators, project_root)
      path = stored["file"] && disk_path(stored["file"].to_s, project_root)
      key = path && ProjectPath.relative(path, ProjectPath.root_real(project_root))
      foreign = key && File.absolute_path?(key)
      # A source file removed from this checkout is a fix whatever was selected.
      return if key && !foreign && !File.exist?(ProjectPath.absolute(path, project_root))
      return "not_run" if operators && !operators.include?(stored["operator"].to_s)
      return unless sources
      return if key && sources.include?(key)
      # Outside the project and not on this machine: the run cannot check it.
      foreign && !File.exist?(key) ? "foreign_path" : "not_run"
    end

    # Indexes results by their current id, and by each id this run dropped as
    # a repeat of that result (#566). The first result for an id wins. One run
    # never has an id as a result and as a dropped copy ({JobPlan.collect_jobs}
    # gives a copy no job), so one pass is enough.
    #
    # @param results [Array<Mutineer::Result>] the current results to index.
    # @param copies [Hash{String => Array<String>}] kept id => dropped ids of this run.
    # @return [Hash{String => Mutineer::Result}]
    def match_index(results, copies)
      index = {}
      results.each do |r|
        next if r.id.nil?

        [r.id, *copies.fetch(r.id, [])].each { |id| index[id] ||= r }
      end
      index
    end

    # The current result in `index` that a stored survivor names under any of
    # its ids, or nil. Only the stored survivor's own id equal to the result's
    # own id needs no more evidence. Every other link (an id from its stored
    # `copies`, or a copy this run dropped) counts only when the stored diff is
    # this result's diff, site included: a false known survivor is silent.
    #
    # @param index [Hash{String => Mutineer::Result}] from {#match_index}.
    # @param stored [Hash] a stored survivor.
    # @param diff_of [#call, nil] result => its unified diff text.
    # @return [Mutineer::Result, nil]
    def stored_match(index, stored, diff_of)
      stored_ids(stored).each_with_index do |id, i|
        r = index[id]
        return r if r && ((i.zero? && r.id == id) || same_edit?(stored, r, diff_of))
      end
      nil
    end

    # True when a stored survivor's `diff` and a current result's diff are the
    # same text, the `@@` site line included, so the same edit at another
    # occurrence does not match. A line shift above the edit breaks the match
    # and reads as a new survivor. A missing diff on either side is no evidence.
    #
    # @param stored [Hash] a stored survivor.
    # @param result [Mutineer::Result] a current result.
    # @param diff_of [#call, nil] result => its unified diff text.
    # @return [Boolean]
    def same_edit?(stored, result, diff_of)
      before = stored["diff"]
      now = diff_of&.call(result)
      before.is_a?(String) && now.is_a?(String) && before == now
    end

    # Every id that names a stored survivor: its own id first, then the ids
    # its report listed as dropped repeats of the same edit (`copies`, #566).
    # A `copies` value that is not a list counts as none.
    #
    # @param stored [Hash] a stored survivor.
    # @return [Array<String>]
    def stored_ids(stored)
      listed = stored["copies"]
      [stored["id"], *(listed.is_a?(Array) ? listed : [])]
    end
  end
end
