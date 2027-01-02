# frozen_string_literal: true

require "digest"

module Mutineer
  # Content-based id for a mutant — NOT byte offsets. Pure function, reused
  # by the Runner (matching the ignore list), the Reporter (emitting a copy-
  # pasteable id per survivor), and #13 baseline gating (diffing id-sets run to
  # run). `digest` is stdlib, so zero new deps.
  #
  # Offset-free by design: keyed on the subject's project-relative file path +
  # qualified_name (a method, not a byte position) + operator + the normalized
  # mutated token + an occurrence ordinal among same-(operator, token) twins
  # WITHIN the subject + (only when positive) the subject's ordinal among
  # same-named subjects in its file. A macro subject has no ordinal: its
  # occurrences are counted over all same-named macro calls in the file (#661).
  # Unrelated edits that only shift byte offsets
  # can preserve the id. File moves, renames, project-root changes, and changes to
  # repeated-name or repeated-mutation order can change it.
  #
  # Format 3 hashes the format number first, so no id equals an id of another
  # format. A declined candidate takes an occurrence number, so a later mutant
  # keeps its id when a decline rule changes (#508).
  module MutantId
    # The id format this version writes (`summary.id_format`). It is hashed
    # into every id, so no id of this format equals an id of another (#508).
    FORMAT = 3

    module_function

    # What a JSON report says about its id format when this version cannot use
    # its ids (#508, #677). A missing key or `2` is a 1.x report. Any other
    # value is a format this version does not read.
    #
    # @param doc [Hash] parsed `--format json` report.
    # @return [String, nil] the text after "has" in an error message, or nil for {FORMAT}.
    def format_problem(doc)
      summary = doc["summary"]
      format = summary["id_format"] if summary.is_a?(Hash)
      case format
      when FORMAT then nil
      when nil then "no summary.id_format, so Mutineer 1.x wrote it"
      when 2 then "summary.id_format 2, so Mutineer 1.x wrote it"
      else "summary.id_format #{format.inspect}"
      end
    end

    # Computes the stable id for a single mutant.
    #
    # NUL-joined so token delimiters (`||=`, spaces, `::`, `#`) can never collide
    # with the separator; `SHA256[0,12]` gives a fixed-length, copy-pasteable key.
    # The file path is part of the key, so the same qualified name in two files
    # (an owner-less `def`, or a class reopened elsewhere) cannot collide. `path`
    # is required so no caller can get the colliding legacy id by accident.
    #
    # @param subject [Mutineer::Subject] the subject (method) the mutant lives in;
    #   its `qualified_name` anchors the id to a method rather than a byte position.
    # @param mutation [Mutineer::Mutation] the atomic edit whose operator is hashed.
    # @param source [String] the full, unmutated source the mutation indexes into.
    # @param occurrence [Integer] 0-based ordinal among twins sharing the same
    #   (operator, token) within the subject, disambiguating otherwise-identical mutants.
    #   For a macro mutant, within all same-named macro calls of the file (#661).
    # @param path [String] the subject's file, normalized with {ProjectPath.relative}
    #   against the project root (an absolute real path when outside the root).
    # @param subject_ordinal [Integer] 0-based ordinal among subjects in the same
    #   file sharing this qualified name (two owner-less `def index` in two DSL
    #   blocks). Hashed only when positive, so a subject whose name is unique in
    #   its file keeps the id it had without it. A macro mutant leaves it at 0 (#661).
    # @return [String] a 12-character hex id, stable while its keyed identity and
    #   occurrence order stay unchanged.
    def for(subject, mutation, source, occurrence = 0, path:, subject_ordinal: 0)
      parts = [FORMAT, path, subject.qualified_name, mutation.operator, normalized_token(mutation, source), occurrence]
      parts << subject_ordinal if subject_ordinal.positive?
      digest(parts)
    end

    # Computes one id per mutation, in `mutations` order. Each occurrence is
    # the 0-based count of earlier `candidates` with the same (operator, token),
    # declined candidates included. This disambiguates `a + b + c`'s two `+`
    # mutants without an offset.
    #
    # @param subject [Mutineer::Subject] the subject the mutations belong to.
    # @param source [String] the full, unmutated source for token normalization.
    # @param mutations [Array<Mutineer::Mutation>] the subject's mutations, in
    #   the order the returned ids follow.
    # @param path [String] the subject's normalized file path (see {.for}).
    # @param subject_ordinal [Integer] the subject's ordinal among same-named
    #   subjects in its file (see {.for}).
    # @param candidates [Array<Mutineer::Mutation>] the visit order to number,
    #   declined candidates included. Defaults to `mutations`.
    # @param seen [Hash] the occurrence counter (see {.with_occurrences}).
    # @return [Array<String>] one 12-character id per mutation, in `mutations` order.
    def for_subject(subject, source, mutations, path:, subject_ordinal: 0, candidates: mutations, seen: Hash.new(0))
      by_mutation = {}.compare_by_identity
      with_occurrences(mutations, source, candidates: candidates, seen: seen) do |mutation, occurrence|
        (by_mutation[mutation] ||= []) << self.for(subject, mutation, source, occurrence,
                                                   path: path, subject_ordinal: subject_ordinal)
      end
      mutations.map { |mutation| by_mutation.fetch(mutation).shift }
    end

    # The format-2 id, from Mutineer 1.3.0 through 1.x: the {.for} formula
    # without {FORMAT}. Ids written before 1.3.0 use another formula.
    # Numbered over the mutations only, so a declined candidate takes no
    # number. 2.0 never matches it. `mutineer migrate` and the old-id warning
    # are the only readers.
    #
    # @param subject [Mutineer::Subject] the subject (method) the mutant lives in.
    # @param mutation [Mutineer::Mutation] the atomic edit whose operator is hashed.
    # @param source [String] the full, unmutated source the mutation indexes into.
    # @param occurrence [Integer] 0-based ordinal among same-(operator, token) twins.
    # @param path [String] the subject's file, as {.for} hashes it.
    # @param subject_ordinal [Integer] the subject's ordinal among same-named
    #   subjects in its file (see {.for}).
    # @return [String] a 12-character hex id in the 1.x format.
    def legacy_for(subject, mutation, source, occurrence = 0, path:, subject_ordinal: 0)
      parts = [path, subject.qualified_name, mutation.operator, legacy_token(mutation, source), occurrence]
      parts << subject_ordinal if subject_ordinal.positive?
      digest(parts)
    end

    # {.for_subject} for the format-2 id (see {.legacy_for}).
    # Numbers over the mutations only.
    #
    # @param subject [Mutineer::Subject] the subject the mutations belong to.
    # @param source [String] the full, unmutated source for token normalization.
    # @param mutations [Array<Mutineer::Mutation>] the subject's mutations, in order.
    # @param path [String] the subject's file, as {.for} hashes it.
    # @param subject_ordinal [Integer] the subject's ordinal among same-named
    #   subjects in its file (see {.for}).
    # @return [Array<String>] one 1.x id per mutation, positionally aligned.
    def legacy_for_subject(subject, source, mutations, path:, subject_ordinal: 0)
      with_occurrences(mutations, source, legacy: true) do |m, occ|
        legacy_for(subject, m, source, occ, path: path, subject_ordinal: subject_ordinal)
      end
    end

    # Maps each mutation to the block's result, passing its 0-based occurrence
    # among earlier candidates with the same (operator, token).
    #
    # Numbers over `candidates` and yields only for `mutations`, matched by
    # object identity. A declined candidate therefore takes a number and is
    # not yielded (#508).
    #
    # @param mutations [Array<Mutineer::Mutation>] the mutations to yield, in
    #   any order. Each must be one of `candidates`.
    # @param source [String] the full, unmutated source for token normalization.
    # @param candidates [Array<Mutineer::Mutation>] the visit order to number.
    #   Defaults to `mutations`.
    # @param legacy [Boolean] compare tokens in their 1.x form ({.legacy_token}).
    # @param seen [Hash{Array => Integer}] the count so far of each
    #   (operator, token), 0 by default. This method adds to it. Pass one hash
    #   to several calls to number across subjects (#661).
    # @yieldparam mutation [Mutineer::Mutation] the current mutation.
    # @yieldparam occurrence [Integer] its ordinal among same-(operator, token) twins.
    # @return [Array] the block's results, in `candidates` order.
    # @raise [ArgumentError] when a mutation is missing from its candidates.
    def with_occurrences(mutations, source, candidates: mutations, legacy: false, seen: Hash.new(0))
      live = {}.compare_by_identity
      mutations.each { |mutation| live[mutation] = true }
      results = candidates.each_with_object([]) do |mutation, out|
        key = [mutation.operator, legacy ? legacy_token(mutation, source) : normalized_token(mutation, source)]
        occurrence = seen[key]
        seen[key] += 1
        out << yield(mutation, occurrence) if live.key?(mutation)
      end
      raise ArgumentError, "a mutation is missing from its candidates" if results.size != mutations.size

      results
    end

    # NUL-joins the id parts and returns the first 12 hex chars of their SHA256.
    #
    # @param parts [Array] the values that make up the id.
    # @return [String] a 12-character hex id.
    def digest(parts)
      # Each part keeps its own bytes. A UTF-8 path joined with an EUC-JP
      # token would raise, and an ASCII token's bytes do not change (#346).
      blob = parts.map { |part| part.to_s.b }.join("\x00".b)
      Digest::SHA256.hexdigest(blob)[0, 12]
    end

    # Extracts the exact code being mutated, whitespace-collapsed — the same
    # normalization the Reporter's `diff_for` uses for its token label.
    # A token of only whitespace stays one space: `string_literal` empties a
    # `" "` and fills a `""`, so the two need different ids (#688). A string of
    # only a line continuation and a `"\ "` still share a token (#812).
    #
    # @param mutation [Mutineer::Mutation] supplies the byte range to slice.
    # @param source [String] the source to byteslice (byte offsets, never char).
    # @return [String] the mutated token with runs of whitespace collapsed to one space
    #   and, unless it is only whitespace, none at its ends.
    def normalized_token(mutation, source)
      token = source.byteslice(mutation.start_offset...mutation.end_offset)
      # On bytes, so an invalid byte in a comment inside the span cannot raise (#538).
      collapsed = token.b.gsub(/\s+/n, " ")
      stripped = collapsed.strip
      (stripped.empty? ? collapsed : stripped).force_encoding(token.encoding)
    end

    # The token as 1.x hashed it: a token of only whitespace is empty (#688).
    # Only the format-2 id reads it ({.legacy_for}).
    #
    # @param mutation [Mutineer::Mutation] supplies the byte range to slice.
    # @param source [String] the source to byteslice (byte offsets, never char).
    # @return [String] the mutated token, whitespace-collapsed and stripped.
    def legacy_token(mutation, source)
      token = source.byteslice(mutation.start_offset...mutation.end_offset)
      # On bytes, as in {.normalized_token} (#538).
      token.b.gsub(/\s+/n, " ").strip.force_encoding(token.encoding)
    end
  end
end
