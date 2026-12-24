# frozen_string_literal: true

require "json"
require "optparse"
require "set"
require_relative "config" # for Mutineer::ConfigError
require_relative "mutant_id"
require_relative "reporter"
require_relative "version"

module Mutineer
  # `mutineer matrix merge`: reads the JSON reports of several `--matrix` runs
  # over disjoint mutants and writes one kill matrix over all their mutants.
  #
  # Each report labels its tests against its own mutants only, so a test that
  # kills a mutant in one report reads as blind in another. The merge works the
  # labels out again over every row, by the rules of {KillMatrix}:
  #
  # - Kill counts and redundant tests come from the rows' killers.
  # - A row's `ran` is a count, not a list, so the only record of which tests
  #   ran in a complete row is each report's `blind[]`. A test in some report's
  #   `blind[]` ran in a complete row there, so it is blind in the merge unless
  #   it kills a mutant in another report.
  #
  # A test is its `file` and `id`. When reports give one test different names,
  # the merge keeps the name that sorts first, so the output is the same bytes
  # whatever order the reports come in.
  #
  # The output holds no run totals, since they do not add up across runs.
  # Every input it cannot merge soundly is refused with exit 2.
  module MatrixMerge
    # Usage line for a bad invocation.
    USAGE = "Usage: mutineer matrix merge REPORT.json..."

    # Reads the reports named in argv, prints the merged document on `out`, and
    # returns the process exit code: 0 on success, 2 when an argument or a
    # report is refused, after a message on `err`. `--version` prints the
    # version on `out` and exits 0, as `mutineer --version` does.
    #
    # @param argv [Array<String>] arguments after `matrix merge`.
    # @param out [IO] where the merged JSON goes.
    # @param err [IO] where refusals go.
    # @return [Integer] 0 or 2.
    # @raise [SystemExit] with status 0, on `--version`.
    def self.run(argv, out: $stdout, err: $stderr)
      OptionParser.new do |o|
        o.banner = USAGE
        o.on("--version") do
          out.puts Mutineer::VERSION
          exit 0
        end
      end.parse!(argv)
      raise ConfigError, "matrix merge requires at least one report file. #{USAGE}" if argv.empty?

      out.write("#{JSON.generate(merge(argv.map { |path| Report.read(path) }))}\n")
      0
    rescue OptionParser::ParseError, ConfigError => e
      err.puts "mutineer: #{e.message}"
      2
    end

    # The merged document: the schema version, the merged-matrix marker, the id
    # format, and one `matrix` block over every report's rows.
    #
    # @param reports [Array<Mutineer::MatrixMerge::Report>] the checked reports.
    # @return [Hash] the merged JSON document.
    # @raise [Mutineer::ConfigError] when two reports share a mutant id.
    def self.merge(reports)
      refuse_shared_mutants(reports)
      tests = merged_tests(reports)
      index = tests.each_with_index.to_h { |(file, _name, id), i| [[file, id], i] }
      rows = merged_rows(reports, index)
      kills = Array.new(tests.size, 0)
      rows.each { |row| row[:killed_by].each { |i| kills[i] += 1 } }
      # Blind: ran in a complete row of some report (its blind[]) and killed
      # nothing in any report.
      blind = reports.flat_map(&:blind).map { |key| index.fetch(key) }.uniq.select { |i| kills[i].zero? }.sort
      # Redundant: killed a mutant, and no mutant has it as its only killer.
      sole_killers = rows.filter_map { |row| row[:killed_by].first if row[:killed_by].size == 1 }.to_set
      redundant = tests.each_index.select { |i| kills[i].positive? && !sole_killers.include?(i) }
      {
        schema_version: Reporter::SCHEMA_VERSION,
        merged_matrix: true,
        summary: { id_format: MutantId::FORMAT },
        matrix: {
          complete: rows.all? { |row| row[:complete] },
          tests: tests.each_with_index.map { |test, i| Reporter.test_json(test).merge(kills: kills[i]) },
          mutants: rows,
          blind: blind.map { |i| Reporter.test_json(tests[i]) },
          redundant: redundant.map { |i| Reporter.test_json(tests[i]) }
        }
      }
    end

    # Every report's rows, with their killers as indexes into the merged
    # tests, sorted in the order {Reporter} writes a run's rows.
    #
    # @api private
    # @param reports [Array<Mutineer::MatrixMerge::Report>]
    # @param index [Hash{Array(String, String) => Integer}] `[file, id]` => its index in the merged tests.
    # @return [Array<Hash>] the merged `matrix.mutants`.
    def self.merged_rows(reports, index)
      Reporter.sort_matrix_rows(reports.flat_map(&:rows).map do |row|
        row.merge(killed_by: row[:killed_by].map { |key| index.fetch(key) }.sort)
      end)
    end

    # Refuses a mutant id that two reports share, or that one report path lists
    # twice (a report given twice lists all its ids twice).
    #
    # @api private
    # @param reports [Array<Mutineer::MatrixMerge::Report>]
    # @return [void]
    # @raise [Mutineer::ConfigError] naming the id and the file or files it is in.
    def self.refuse_shared_mutants(reports)
      owner = {}
      reports.each do |report|
        report.rows.each do |row|
          id = row[:id]
          if (first = owner[id])
            where = first.path == report.path ? "twice in #{report.path}" : "in both #{first.path} and #{report.path}"
            raise ConfigError, "matrix merge: mutant #{id} is #{where}. Merge reports of runs over " \
                               "different sources, and pass each report once"
          end
          owner[id] = report
        end
      end
    end

    # Every test of every report, once each by `file` and `id`, with the name
    # that sorts first, sorted by file, name and id like a run's `tests[]`.
    #
    # @api private
    # @param reports [Array<Mutineer::MatrixMerge::Report>]
    # @return [Array<Array(String, String, String)>] `[file, name, id]` tests.
    def self.merged_tests(reports)
      names = {}
      reports.flat_map(&:tests).each do |file, name, id|
        key = [file, id]
        names[key] = name if !names.key?(key) || name < names[key]
      end
      names.map { |(file, id), name| [file, name, id] }.sort
    end

    # One input report's matrix, checked against docs/json-schema.md. Tests
    # are `[file, name, id]`; a row's `killed_by` and `blind` hold `[file, id]`
    # keys in place of indexes, so they mean the same thing in every report.
    #
    # @!attribute [r] path
    #   @return [String] the report's path, as given.
    # @!attribute [r] tests
    #   @return [Array<Array(String, String, String)>] the report's `matrix.tests`.
    # @!attribute [r] rows
    #   @return [Array<Hash>] the report's `matrix.mutants`, with symbol keys.
    # @!attribute [r] blind
    #   @return [Array<Array(String, String)>] the report's `matrix.blind`.
    Report = Data.define(:path, :tests, :rows, :blind) do
      # Reads and checks one report.
      #
      # @param path [String] the report's path.
      # @return [Mutineer::MatrixMerge::Report]
      # @raise [Mutineer::ConfigError] when the file cannot be merged, naming the problem.
      def self.read(path)
        from_doc(path, JSON.parse(File.read(path, encoding: "UTF-8")))
      rescue Errno::ENOENT
        raise ConfigError, "matrix merge: report not found: #{path}"
      rescue SystemCallError
        raise ConfigError, "matrix merge: report cannot be read: #{path}"
      rescue JSON::ParserError => e
        raise ConfigError, "matrix merge: #{path} is not JSON: #{e.message}"
      end

      # Checks one parsed report and keeps its matrix.
      #
      # @param path [String] the report's path, for messages.
      # @param doc [Object] the parsed JSON.
      # @return [Mutineer::MatrixMerge::Report]
      # @raise [Mutineer::ConfigError] when the document cannot be merged, naming the problem.
      def self.from_doc(path, doc)
        check = Check.new(path)
        check_header(check, doc)
        matrix = doc["matrix"]
        check.refuse("has no matrix block. Run it with --matrix --format json") if matrix.nil?
        check.refuse("has a matrix that is not an object") unless matrix.is_a?(Hash)

        complete = check.boolean(matrix["complete"], "matrix.complete")
        tests = check.list(matrix["tests"], "matrix.tests").each_with_index.map do |test, i|
          check.test(test, "matrix.tests[#{i}]", kills: true)
        end
        keys = tests.map { |file, _name, id| [file, id] }
        keys.tally.each { |(file, id), n| check.refuse("lists the test #{file} #{id} #{n} times in matrix.tests") if n > 1 }
        rows = check.list(matrix["mutants"], "matrix.mutants").each_with_index.map do |row, i|
          check.row(row, "matrix.mutants[#{i}]", keys)
        end
        check_follows_rows(check, complete, tests, rows)
        known = keys.to_set
        # Checked only: the merge works out redundant[] again. A bad entry
        # still means the report is not what its run wrote.
        check.listed_tests(matrix["redundant"], "matrix.redundant", known)
        new(path: path, tests: tests, rows: rows, blind: check.listed_tests(matrix["blind"], "matrix.blind", known))
      end

      # Refuses a matrix whose `complete` or `tests` does not follow from its
      # rows, as {KillMatrix} works them out: `complete` is true exactly when
      # every row is complete, and a matrix with no rows ran no test. A report
      # with no rows adds nothing to the merge only when its lists are empty.
      #
      # @param check [Mutineer::MatrixMerge::Check] the report's checks.
      # @param complete [Boolean] the report's `matrix.complete`.
      # @param tests [Array<Array(String, String, String)>] the report's tests.
      # @param rows [Array<Hash>] the report's rows.
      # @return [void]
      # @raise [Mutineer::ConfigError] naming the problem.
      def self.check_follows_rows(check, complete, tests, rows)
        if complete != rows.all? { |row| row[:complete] }
          check.refuse(complete ? "has matrix.complete true, but a row in matrix.mutants is incomplete"
                                : "has matrix.complete false, but no row in matrix.mutants is incomplete")
        end
        check.refuse("lists tests in matrix.tests but has no rows in matrix.mutants") if rows.empty? && tests.any?
      end

      # Refuses a document that is not an unmerged report of a schema and id
      # format the merge reads.
      #
      # @param check [Mutineer::MatrixMerge::Check] the report's checks.
      # @param doc [Object] the parsed JSON.
      # @return [void]
      # @raise [Mutineer::ConfigError] naming the problem.
      def self.check_header(check, doc)
        check.refuse("is not a Mutineer JSON report") unless doc.is_a?(Hash)
        if doc["merged_matrix"] == true
          check.refuse("is a merged kill matrix. Pass the reports it was merged from together instead")
        end
        version = doc["schema_version"]
        unless version.is_a?(String) && version.match?(/\A2\.\d+\z/)
          check.refuse("has schema_version #{version.inspect}. matrix merge reads schema 2.x. " \
                       "Run that job again with Mutineer 2.x (--matrix --format json)")
        end
        summary = doc["summary"]
        return if summary.is_a?(Hash) && summary["id_format"] == MutantId::FORMAT

        check.refuse("does not have summary.id_format #{MutantId::FORMAT}. " \
                     "Run it again with this version of Mutineer")
      end
    end

    # The field checks of one report. Each returns the field's value when it
    # has the right shape, and otherwise refuses the report, naming the field.
    #
    # @api private
    class Check
      # @param path [String] the report's path, for messages.
      def initialize(path)
        @path = path
      end

      # Refuses the report.
      #
      # @param problem [String] what is wrong, worded to follow the report's path.
      # @return [void]
      # @raise [Mutineer::ConfigError] always.
      def refuse(problem)
        raise ConfigError, "matrix merge: #{@path} #{problem}"
      end

      # A list field.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [Array]
      def list(value, field)
        value.is_a?(Array) ? value : wrong(field, "a list", value)
      end

      # A true or false field.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [Boolean]
      def boolean(value, field)
        [true, false].include?(value) ? value : wrong(field, "true or false", value)
      end

      # One `{ file, name, id }` test, with `kills` when the entry is in `tests[]`.
      #
      # @param test [Object] the entry.
      # @param field [String] the entry's path, for the message.
      # @param kills [Boolean] whether the entry carries a kill count.
      # @return [Array(String, String, String)] the `[file, name, id]` test.
      def test(test, field, kills: false)
        object(test, field)
        file = string(test["file"], "#{field}.file")
        name = display_name(test["name"], "#{field}.name")
        id = string(test["id"], "#{field}.id")
        count(test["kills"], "#{field}.kills") if kills
        [file, name, id]
      end

      # A list of `{ file, name, id }` tests that must all be in `matrix.tests`,
      # as `[file, id]` keys.
      #
      # @param value [Object] the list.
      # @param field [String] the list's path, for the message.
      # @param known [Set<Array(String, String)>] the report's test keys.
      # @return [Array<Array(String, String)>]
      def listed_tests(value, field, known)
        list(value, field).each_with_index.map do |test, i|
          file, _name, id = test(test, "#{field}[#{i}]")
          refuse("lists #{file} #{id} in #{field} but not in matrix.tests") unless known.include?([file, id])
          [file, id]
        end
      end

      # One `matrix.mutants[]` row, with its killers as `[file, id]` keys.
      # The fields the reporter can leave null may be null here too.
      #
      # @param row [Object] the row.
      # @param field [String] the row's path, for the message.
      # @param keys [Array<Array(String, String)>] the report's tests, in `tests[]` order.
      # @return [Hash] the row, with symbol keys in the reporter's order.
      def row(row, field, keys)
        object(row, field)
        killed_by = list(row["killed_by"], "#{field}.killed_by")
        killed_by.each do |i|
          next if i.is_a?(Integer) && i >= 0 && i < keys.size

          refuse("has #{i.inspect} in #{field}.killed_by, which is not an index into matrix.tests " \
                 "(#{keys.size} tests)")
        end
        refuse("names one killer twice in #{field}.killed_by") unless killed_by.uniq.size == killed_by.size
        {
          subject: string_or_null(row["subject"], "#{field}.subject"),
          file: string_or_null(row["file"], "#{field}.file"),
          line: integer_or_null(row["line"], "#{field}.line"),
          operator: string_or_null(row["operator"], "#{field}.operator"),
          id: string(row["id"], "#{field}.id"),
          status: string(row["status"], "#{field}.status"),
          killed_by: killed_by.map { |i| keys[i] },
          ran: count(row["ran"], "#{field}.ran"),
          complete: boolean(row["complete"], "#{field}.complete")
        }
      end

      private

      # An object field.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [Hash]
      def object(value, field)
        value.is_a?(Hash) ? value : wrong(field, "an object", value)
      end

      # A non-empty string field.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [String]
      def string(value, field)
        value.is_a?(String) && !value.empty? ? value : wrong(field, "a non-empty string", value)
      end

      # A test's display name: a string, which may be empty. RSpec leaves it
      # empty for an example with no description and no matcher, in groups
      # with no description.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [String]
      def display_name(value, field)
        value.is_a?(String) ? value : wrong(field, "a string", value)
      end

      # A string field that may be null.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [String, nil]
      def string_or_null(value, field)
        value.nil? || value.is_a?(String) ? value : wrong(field, "a string or null", value)
      end

      # An integer field that may be null.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [Integer, nil]
      def integer_or_null(value, field)
        value.nil? || value.is_a?(Integer) ? value : wrong(field, "an integer or null", value)
      end

      # A count: an integer of 0 or more.
      #
      # @param value [Object] the field's value.
      # @param field [String] the field's path, for the message.
      # @return [Integer]
      def count(value, field)
        value.is_a?(Integer) && value >= 0 ? value : wrong(field, "a count", value)
      end

      # Refuses a field with the wrong type.
      #
      # @param field [String] the field's path.
      # @param expected [String] what the field should be.
      # @param value [Object] what it is.
      # @return [void]
      def wrong(field, expected, value)
        shown = value.nil? ? "missing or null" : JSON.generate(value)[0, 40]
        refuse("has #{field} #{shown}, which should be #{expected}")
      end
    end
  end
end
