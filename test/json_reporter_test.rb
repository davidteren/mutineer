# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "stringio"
require "tmpdir"
require "open3"

class JsonReporterTest < Minitest::Test
  SRC = "class Pricing\n  def total(price)\n    if price >= 100\n    end\n  end\nend\n"
  FILE = "pricing.rb"

  # The encoded diff keys depend on configured credentials (#540), so each
  # test starts with none and gets the caller's back after.
  def setup
    @saved_database_url = ENV.fetch("DATABASE_URL", nil)
    @saved_extra_urls = Mutineer::Redaction.extra_urls
    ENV.delete("DATABASE_URL")
    Mutineer::Redaction.extra_urls = []
  end

  def teardown
    @saved_database_url ? ENV["DATABASE_URL"] = @saved_database_url : ENV.delete("DATABASE_URL")
    Mutineer::Redaction.extra_urls = @saved_extra_urls
  end

  def mutation_at(token, replacement, operator)
    off = SRC.index(token)
    Mutineer::Mutation.new(start_offset: off, end_offset: off + token.length,
                         replacement: replacement, operator: operator)
  end

  def subject
    def_node = Mutineer::Parser.parse_string(SRC).value.statements.body.first.body.body.first
    Mutineer::Subject.new(file: FILE, namespace: ["Pricing"], name: :total,
                        singleton: false, def_node: def_node)
  end

  def survivor
    Mutineer::Result.survived.with(subject: subject, mutation: mutation_at(">=", ">", :comparison))
  end

  # A killed mutant with the fields lean lists need (subject, mutation, id).
  def killed_mutant(token: "100", replacement: "0", operator: :literal_mutation, id: "killedid0001")
    Mutineer::Result.killed.with(subject: subject, mutation: mutation_at(token, replacement, operator), id: id)
  end

  def render(results)
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { FILE => SRC })
                    .report(out: out, err: StringIO.new, format: "json")
    JSON.parse(out.string)
  end

  def report_unpaired(results, unpaired)
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { FILE => SRC }, unpaired: unpaired)
                      .report(out: out, err: StringIO.new, format: "json")
    JSON.parse(out.string)
  end

  def test_schema_version_is_the_reporter_constant
    assert_equal Mutineer::Reporter::SCHEMA_VERSION, render([survivor])["schema_version"]
  end

  # Renders one survivor's JSON diff and checks that git applies it to `src`
  # and gives the same file as Mutation#apply.
  def assert_git_applies(subj, src, mutation, header)
    result = Mutineer::Result.survived.with(subject: subj, mutation: mutation)
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([result]), { "foo.rb" => src })
                      .report(out: out, err: StringIO.new, format: "json")
    diff = JSON.parse(out.string)["survivors"].first["diff"]
    assert_includes diff, header

    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "foo.rb"), src)
      File.write(File.join(dir, "m.patch"), diff)
      _, err, status = Open3.capture3("git", "apply", "--unidiff-zero", "m.patch", chdir: dir)
      assert status.success?, "git apply rejected #{header}: #{err}\n#{diff}"
      assert_equal mutation.apply(src), File.read(File.join(dir, "foo.rb"))
    end
  end

  # #510: the JSON diff is UTF-8. For a source in another encoding the entry
  # names that encoding in `diff_encoding`; a consumer transcodes the hunk
  # lines (not the two path headers) back to it, and then git applies the
  # patch to the file's own bytes.
  NON_UTF8_SOURCES = [
    ["EUC-JP", "\u3042\u3044"], ["Shift_JIS", "\u3042\u3044"], ["ISO-8859-1", "caf\u00e9"], ["ISO-8859-1", "cafe"]
  ].freeze

  # Renders the `>=` -> `>` survivor of `src` (a Foo#bar source) as JSON.
  # @return [Array(Mutineer::Mutation, Hash)] the mutation and its survivors[] row.
  def survivor_row_for(src)
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subj, mutation: mutation)]),
                           { "foo.rb" => src }).report(out: out, err: StringIO.new, format: "json")
    [mutation, JSON.parse(out.string)["survivors"].first]
  end

  def test_diff_applies_with_git_after_transcoding_to_diff_encoding
    NON_UTF8_SOURCES.each do |name, text|
      label = "#{name} #{text}"
      enc = Encoding.find(name)
      src = "# encoding: #{name}\nclass Foo\n  def bar(x) # #{text}\n    x >= 1 ? \"#{text}\" : 0\n  end\nend\n"
      src = src.encode(enc, undef: :replace).force_encoding(enc)
      mutation, row = survivor_row_for(src)
      assert_equal name, row["diff_encoding"], label
      header, hunk = row["diff"].split(/^(?=@@)/, 2)
      assert row["diff"].valid_encoding?, label
      patch = header.b + hunk.encode(enc).b
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, "foo.rb"), src)
        File.binwrite(File.join(dir, "m.patch"), patch)
        _, err, status = Open3.capture3("git", "apply", "--unidiff-zero", "m.patch", chdir: dir)
        assert status.success?, "git apply rejected #{label}: #{err}"
        assert_equal mutation.apply(src).b, File.binread(File.join(dir, "foo.rb")), label
      end
    end
  end

  # #510 with #498 and #526: the lists that carry a diff name the source's encoding too.
  def test_killed_unplaceable_and_ran_at_load_rows_have_diff_encoding
    src = "# encoding: EUC-JP\nclass Foo\n  def bar(x) = x >= 1 ? \"\u3042\" : 0\nend\n".encode("EUC-JP")
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    results = %i[killed unplaceable ran_at_load].map.with_index do |status, i|
      Mutineer::Result.public_send(status).with(subject: subj, mutation: mutation, id: "enc#{i}")
    end
    results << Mutineer::Result.error("boom").with(subject: subj, mutation: mutation, id: "enc3")
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { "foo.rb" => src })
                      .report(out: out, err: StringIO.new, format: "json")
    doc = JSON.parse(out.string)
    %w[killed unplaceable ran_at_load no_verdict].each do |list|
      assert_equal "EUC-JP", doc[list].first["diff_encoding"], list
    end
  end

  # Each list keeps its own key order. A survivors[] row has seconds before
  # diff_encoding; a killed[] row has it after (#498). diff_base64 follows
  # diff_encoding (#518).
  def test_diff_key_order_of_each_list
    src = "# encoding: EUC-JP\nclass Foo\n  def bar(x) = x >= 1 ? \"\u3042\" : 0\nend\n".encode("EUC-JP")
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    results = [Mutineer::Result.survived.with(subject: subj, mutation: mutation, id: "ord0"),
               Mutineer::Result.killed.with(subject: subj, mutation: mutation, id: "ord1"),
               Mutineer::Result.error("boom").with(subject: subj, mutation: mutation, id: "ord2")]
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { "foo.rb" => src })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "ord2" => ["dup2"] })
    doc = JSON.parse(out.string)
    assert_equal %w[diff seconds diff_encoding diff_base64], doc["survivors"].first.keys.last(4)
    assert_equal %w[diff diff_encoding diff_base64 seconds], doc["killed"].first.keys.last(4)
    assert_equal %w[details diff diff_encoding diff_base64 seconds copies], doc["no_verdict"].first.keys.last(6)
  end

  # #518: the sources the rule covers. Each is a Foo#bar source whose
  # changed line holds `text`, and whether the row carries diff_base64.
  def diff_base64_sources
    rows = NON_UTF8_SOURCES.map do |name, text|
      src = "# encoding: #{name}\nclass Foo\n  def bar(x) = x >= 1 ? \"#{text}\" : 0\nend\n"
      ["#{name} #{text}", src.encode(name).force_encoding(name), !text.ascii_only?]
    end
    rows + [
      ["UTF-8 ASCII", "class Foo\n  def bar(x) = x >= 1 ? 1 : 0\nend\n", false],
      ["UTF-8 non-ASCII", "class Foo\n  def bar(x) = x >= 1 ? \"\u3042\" : 0\nend\n", false],
      ["EUC-JP ASCII line", "# encoding: EUC-JP\n# \u3042\nclass Foo\n  def bar(x) = x >= 1 ? 1 : 0\nend\n".encode("EUC-JP"), false],
      ["Windows-31J 0xFA4A", "# encoding: Windows-31J\nclass Foo\n  def bar(x) = x >= 1 ? \"\xFA\x4A\" : 0\nend\n".b.force_encoding("Windows-31J"), true],
      ["binary UTF-8 bytes", "# encoding: binary\nclass Foo\n  def bar(x) = x >= 1 ? \"\xE3\x81\x82\" : 0\nend\n".b, false],
      ["binary FF FE", "# encoding: binary\nclass Foo\n  def bar(x) = x >= 1 ? \"\xFF\xFE\" : 0\nend\n".b, true],
      ["ISO-8859-3 unmappable comment",
       "# encoding: ISO-8859-3\nclass Foo\n  def bar(x) = x >= 1 ? 1 : 0 # \xA5\nend\n".b.force_encoding("ISO-8859-3"), true],
      ["UTF-8 invalid comment", "class Foo\n  def bar(x) = x >= 1 ? 1 : 0 # caf\xE9\nend\n".b.force_encoding("UTF-8"), true],
      ["UTF-8 invalid comment, CRLF, no final newline",
       "class Foo\r\n  def bar(x) = x >= 1 ? 1 : 0 # caf\xE9\r\nend".b.force_encoding("UTF-8"), true]
    ]
  end

  # #518, the consumer recipe steps 2 and 3: apply diff_base64 when present,
  # else diff as it is. The file git writes equals the mutant's bytes, and
  # diff_base64 is present exactly when diff alone would not give them.
  def test_diff_base64_or_diff_applies_for_every_source
    diff_base64_sources.each do |label, src, want_base64|
      mutation, row = survivor_row_for(src)
      assert_equal want_base64, row.key?("diff_base64"), label
      patch = row["diff_base64"]&.unpack1("m") || row["diff"].b
      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, "foo.rb"), src)
        File.binwrite(File.join(dir, "m.patch"), patch)
        _, err, status = Open3.capture3("git", "apply", "--unidiff-zero", "m.patch", chdir: dir)
        assert status.success?, "git apply rejected #{label}: #{err}"
        assert_equal mutation.apply(src).b, File.binread(File.join(dir, "foo.rb")), label
      end
    end
  end

  # A byte with no Unicode mapping (0xA5 in ISO-8859-3) on an errored
  # mutant's line prints as \xNN, and no format raises.
  def test_an_unmappable_byte_on_an_errored_line_renders_in_every_format
    src = "# encoding: ISO-8859-3\nclass Foo\n  def bar(x) = x >= 1 ? 1 : 0 # \xA5\nend\n".b.force_encoding("ISO-8859-3")
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    result = Mutineer::Result.error("boom").with(subject: subj, mutation: mutation, id: "unmap0000001")
    %w[json html human].each do |format|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([result]), { "foo.rb" => src })
                        .report(out: out, err: StringIO.new, format: format, verbose: true)
      next unless format == "json"

      row = JSON.parse(out.string)["no_verdict"].first
      assert_includes row["diff"], "# \\xA5"
      refute row.key?("diff_encoding")
      assert_includes row["diff_base64"].unpack1("m"), "# \xA5".b
    end
  end

  # Base64 would carry a password past the stdout redaction that hides it in
  # `diff`, so a change line that redaction alters gets no diff_base64.
  def test_no_diff_base64_when_the_change_holds_a_credential
    saved = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = "postgres://u:s3cretpw@db/app"
    src = "# encoding: ISO-8859-1\nclass Foo\n  def bar(x) = x >= 1 ? \"caf\u00e9 s3cretpw\" : 0\nend\n"
    src = src.encode("ISO-8859-1").force_encoding("ISO-8859-1")
    _, row = survivor_row_for(src)
    refute row.key?("diff_encoding")
    refute row.key?("diff_base64")

    # The bytes count too: a Latin-1 file that holds the UTF-8 bytes of the
    # password shows mojibake in `diff`, which redaction does not match.
    ENV["DATABASE_URL"] = "postgres://app:p\u00e4sswort9@db/prod"
    src = "# encoding: ISO-8859-1\nclass Foo\n  def bar(x) = x >= 1 ? \"p\u00e4sswort9\" : 0\nend\n".b.force_encoding("ISO-8859-1")
    _, row = survivor_row_for(src)
    refute row.key?("diff_base64")
    refute row.key?("diff_encoding"), "diff_encoding would let a consumer transcode the mojibake back (#540)"
  ensure
    saved ? ENV["DATABASE_URL"] = saved : ENV.delete("DATABASE_URL")
  end

  # Fail closed: bytes that are not valid UTF-8 cannot be checked against a
  # configured credential, so both encoded keys stay out. With no credential
  # configured they are present.
  def test_no_encoded_keys_for_unreadable_bytes_when_a_credential_is_set
    saved = ENV.fetch("DATABASE_URL", nil)
    src = "# encoding: ISO-8859-1\nclass Foo\n  def bar(x) = x >= 1 ? \"p\u00e4sswort9\" : 0\nend\n"
    src = src.encode("ISO-8859-1").force_encoding("ISO-8859-1")
    ENV.delete("DATABASE_URL")
    _, row = survivor_row_for(src)
    assert_equal "ISO-8859-1", row["diff_encoding"]
    assert row.key?("diff_base64")

    ENV["DATABASE_URL"] = "postgres://app:p\xE4sswort9@db/prod".b
    _, row = survivor_row_for(src)
    refute row.key?("diff_encoding")
    refute row.key?("diff_base64")
  ensure
    saved ? ENV["DATABASE_URL"] = saved : ENV.delete("DATABASE_URL")
  end

  # diff_base64 is one line of standard base64, and diff keeps its text.
  def test_diff_base64_is_one_line_of_standard_base64
    src = "class Foo\n  def bar(x) = x >= 1 ? 1 : 0 # caf\xE9\nend\n".b.force_encoding("UTF-8")
    _, row = survivor_row_for(src)
    encoded = row["diff_base64"]
    refute_includes encoded, "\n"
    assert_equal encoded, [encoded.unpack1("m")].pack("m0")
    assert_includes row["diff"], "caf\\xE9"
  end

  # The header is bytes too: a UTF-8 path with a non-ASCII character and an
  # invalid byte on the changed line render, and the patch applies.
  def test_diff_base64_with_a_non_ascii_path_applies
    src = "class Foo\n  def bar(x) = x >= 1 ? 1 : 0 # caf\xE9\nend\n".b.force_encoding("UTF-8")
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: "caf\u00e9.rb", namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subj, mutation: mutation)]),
                           { "caf\u00e9.rb" => src }).report(out: out, err: StringIO.new, format: "json")
    patch = JSON.parse(out.string)["survivors"].first["diff_base64"].unpack1("m")
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, "caf\u00e9.rb"), src)
      File.binwrite(File.join(dir, "m.patch"), patch)
      _, err, status = Open3.capture3("git", "apply", "--unidiff-zero", "m.patch", chdir: dir)
      assert status.success?, err
      assert_equal mutation.apply(src).b, File.binread(File.join(dir, "caf\u00e9.rb"))
    end
  end

  # #532: a path that is not UTF-8 prints as \xNN in `diff`, so the row carries
  # diff_base64, whose header holds the path's own bytes, and git applies it.
  def test_a_non_utf8_path_gives_a_diff_base64_that_git_applies
    src = "class Foo\n  def bar(x) = x >= 1 ? 1 : 0\nend\n"
    path = "caf\xE9.rb".b
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: path, namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subj, mutation: mutation)]),
                           { path => src }).report(out: out, err: StringIO.new, format: "json")
    row = JSON.parse(out.string)["survivors"].first
    assert_includes row["diff"], "caf\\xE9.rb"
    patch = row["diff_base64"].unpack1("m")
    assert_includes patch, "--- a/caf\xE9.rb\n".b
    skip "APFS refuses a file name that is not UTF-8" if RUBY_PLATFORM.include?("darwin")

    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, path), src)
      File.binwrite(File.join(dir, "m.patch"), patch)
      _, err, status = Open3.capture3("git", "apply", "--unidiff-zero", "m.patch", chdir: dir)
      assert status.success?, err
      assert_equal mutation.apply(src).b, File.binread(File.join(dir, path))
    end
  end

  # #532: a non-UTF-8 path cannot be checked against a configured credential, so no diff_base64.
  def test_a_non_utf8_path_gets_no_diff_base64_when_a_credential_is_set
    saved = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = "postgres://u:s3cretpw@db/app"
    src = "class Foo\n  def bar(x) = x >= 1 ? 1 : 0\nend\n"
    path = "caf\xE9.rb".b
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: path, namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subj, mutation: mutation)]),
                           { path => src }).report(out: out, err: StringIO.new, format: "json")
    refute JSON.parse(out.string)["survivors"].first.key?("diff_base64")
  ensure
    saved ? ENV["DATABASE_URL"] = saved : ENV.delete("DATABASE_URL")
  end

  # #532: a name with a tab is written in Git's quoted form, so git applies the patch to that file.
  def test_a_path_with_a_tab_is_quoted_in_the_patch_header
    src = "class Foo\n  def bar(x) = x >= 1 ? 1 : 0\nend\n"
    ["a\tb.rb", "caf\xE9\tb.rb".b].each do |path|
      tok = src.byteindex(">=")
      mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
      subj = Mutineer::Subject.new(file: path, namespace: ["Foo"], name: :bar, singleton: false,
                                   def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.survived.with(subject: subj, mutation: mutation)]),
                             { path => src }).report(out: out, err: StringIO.new, format: "json")
      row = JSON.parse(out.string)["survivors"].first
      patch = row["diff_base64"]&.unpack1("m") || row["diff"].b
      assert_includes patch, "--- \"a/".b
      assert_includes patch, "\\t".b
      next unless path.dup.force_encoding("UTF-8").valid_encoding?

      Dir.mktmpdir do |dir|
        File.binwrite(File.join(dir, path), src)
        File.binwrite(File.join(dir, "m.patch"), patch)
        _, err, status = Open3.capture3("git", "apply", "--unidiff-zero", "m.patch", chdir: dir)
        assert status.success?, err
        assert_equal mutation.apply(src).b, File.binread(File.join(dir, path))
      end
    end
  end

  # Every list with a diff carries diff_base64; a stub row has neither.
  def test_every_list_with_a_diff_has_diff_base64
    src = "class Foo\n  def bar(x) = x >= 1 ? 1 : 0 # caf\xE9\nend\n".b.force_encoding("UTF-8")
    tok = src.byteindex(">=")
    mutation = Mutineer::Mutation.new(start_offset: tok, end_offset: tok + 2, replacement: ">", operator: :comparison)
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar, singleton: false,
                                 def_node: Mutineer::Parser.parse_string(src).value.statements.body[0].body.body[0])
    results = %i[killed unplaceable ran_at_load].map.with_index do |status, i|
      Mutineer::Result.public_send(status).with(subject: subj, mutation: mutation, id: "b64#{i}")
    end
    results << Mutineer::Result.error("boom").with(subject: subj, mutation: mutation, id: "b643")
    results << Mutineer::Result.error("boot failed")
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { "foo.rb" => src })
                      .report(out: out, err: StringIO.new, format: "json")
    doc = JSON.parse(out.string)
    %w[killed unplaceable ran_at_load].each { |list| assert doc[list].first.key?("diff_base64"), list }
    stub, errored = doc["no_verdict"].partition { |e| e["file"].nil? }
    assert errored.first.key?("diff_base64")
    assert_nil stub.first["diff"]
    refute stub.first.key?("diff_base64")
  end

  def test_utf8_source_has_no_diff_encoding
    refute render([survivor])["survivors"].first.key?("diff_encoding")
  end

  def test_lossy_roundtrip_source_has_no_diff_encoding
    src = "# encoding: Windows-31J\nclass Foo\n  def bar(x) = x >= 1 ? \"\xFA\x4A\" : 0\nend\n".b.force_encoding("Windows-31J")
    refute survivor_row_for(src).last.key?("diff_encoding")
    kana = src.b.sub("\xFA\x4A".b, "\x82\xA0".b).force_encoding("Windows-31J") # same source, a character that round-trips
    assert_equal "Windows-31J", survivor_row_for(kana).last["diff_encoding"]
  end

  def test_binary_source_has_no_diff_encoding
    src = "# encoding: binary\nclass Foo\n  def bar(x) = x >= 1 ? \"\xE3\x81\x82\" : 0\nend\n".b
    _, row = survivor_row_for(src)
    refute row.key?("diff_encoding")
    assert_includes row["diff"], "\u3042" # read as UTF-8, so it applies as it is
  end

  def test_valid_json_with_summary_and_score
    doc = render([killed_mutant, survivor])
    assert_equal Mutineer::Reporter::SCHEMA_VERSION, doc["schema_version"] # 2.0 = baseline completeness, fixed_survivors corrected; 1.14 = narrowed_clean_failed; 1.12 = tests_narrowed; 1.11 = diff on killed, unplaceable, ran_at_load, timing, seconds; 1.10 = unmutated_subjects, killed[], no_verdict operator/token; 1.9 = declined
    assert_equal 1, doc["summary"]["killed"]
    assert_equal 1, doc["summary"]["survived"]
    assert_equal 50.0, doc["summary"]["score"]
    assert doc["summary"].key?("timeout")
    assert_equal false, doc["summary"]["scoped"], "unscoped run records scoped: false"
  end

  def test_summary_reports_unpaired_sources_and_mutants
    doc = report_unpaired([Mutineer::Result.killed], { "lib/b.rb" => 2, "lib/a.rb" => 0 })
    assert_equal 2, doc["summary"]["unpaired_sources"]
    assert_equal 2, doc["summary"]["unpaired_mutants"]
    assert_equal 1, doc["summary"]["total"]
    assert_equal [
      { "file" => "lib/a.rb", "mutants" => 0 },
      { "file" => "lib/b.rb", "mutants" => 2 }
    ], doc["unpaired_sources"]
  end

  def test_unpaired_defaults_to_zero_and_an_empty_list
    doc = render([Mutineer::Result.killed])
    assert_equal 0, doc["summary"]["unpaired_sources"]
    assert_equal 0, doc["summary"]["unpaired_mutants"]
    assert_equal [], doc["unpaired_sources"]
  end

  def test_unknown_unpaired_count_is_null_and_left_out_of_the_sum
    doc = report_unpaired([Mutineer::Result.killed], { "a.rb" => nil, "b.rb" => 2 })
    assert_nil doc["unpaired_sources"].find { |row| row["file"] == "a.rb" }["mutants"]
    assert_equal 2, doc["summary"]["unpaired_sources"]
    assert_equal 2, doc["summary"]["unpaired_mutants"]
  end

  # #361: killed[] lists every killed mutant so two runs can be joined by id
  # without subtracting every unscored category from the full id set.
  def test_killed_array_matches_summary_count_and_shape
    a = killed_mutant(token: "100", replacement: "0", operator: :literal_mutation, id: "killedlit0001")
    b = killed_mutant(token: ">=", replacement: ">", operator: :comparison, id: "killedcmp0001")
    doc = render([a, b, survivor])
    assert_equal 2, doc["summary"]["killed"]
    assert_equal 2, doc["killed"].size
    assert_equal doc["summary"]["killed"], doc["killed"].size
    entry = doc["killed"].find { |h| h["id"] == "killedlit0001" }
    assert_equal ["Pricing#total", FILE, 3], entry.values_at("subject", "file", "line")
    assert_equal %w[literal_mutation 100 killedlit0001], entry.values_at("operator", "token", "id")
    assert_equal %w[subject file line operator token id diff seconds], entry.keys
  end

  # #498, #526: killed[], unplaceable[], ran_at_load[] and no_verdict[] carry
  # the diff that the same mutant gets as a survivor. Checked for each
  # mutation of each list, and for each no-verdict status.
  def test_diff_lists_match_the_survivor_diff_of_the_same_mutant
    mutations = [mutation_at("100", "0", :literal_mutation), mutation_at(">=", ">", :comparison),
                 mutation_at("    if price >= 100\n    end\n", "", :statement_removal)]
    [["killed", Mutineer::Result.killed], ["unplaceable", Mutineer::Result.unplaceable],
     ["ran_at_load", Mutineer::Result.ran_at_load], ["no_verdict", Mutineer::Result.error("boom")],
     ["no_verdict", Mutineer::Result.timeout], ["no_verdict", Mutineer::Result.uncapturable]].each do |list, base|
      mutations.each_with_index do |m, i|
        id = "id#{list}#{i}"
        listed = render([base.with(subject: subject, mutation: m, id: id)])[list].first
        survived = render([Mutineer::Result.survived.with(subject: subject, mutation: m, id: id)])["survivors"].first
        assert_equal survived["diff"], listed["diff"], "#{list} #{m.operator}"
        assert listed["diff"].start_with?("--- a/#{FILE}\n"), "#{list} #{m.operator}"
      end
    end
  end

  # A stub result with no subject keeps null fields, and its diff is null too.
  def test_diff_is_null_for_a_result_with_no_subject
    entry = render([Mutineer::Result.killed.with(id: "stub00000001")])["killed"].first
    assert entry.key?("diff")
    assert_nil entry["diff"]
    assert_nil entry["file"]
  end

  # Renders one killed mutant with `callback_growth` rows (#505), as JSON text.
  def render_growth(rows)
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json", callback_growth: rows)
    out.string
  end

  # #505: the key is present and null when the caller gives no rows.
  def test_callback_growth_is_null_without_a_caller_value
    summary = render([killed_mutant])["summary"]
    assert summary.key?("callback_growth")
    assert_nil summary["callback_growth"]
    assert_equal [], JSON.parse(render_growth([]))["summary"]["callback_growth"]
  end

  # Sorted by file, then class, whatever order the workers logged them in.
  # One class logged from two files gives two rows.
  def test_callback_growth_rows_sort_by_file_then_class
    rows = [%w[B z.rb], %w[A z.rb], %w[C a.rb], %w[A a.rb]]
    text = render_growth(rows)
    assert_equal [{ "class" => "A", "file" => "a.rb" }, { "class" => "C", "file" => "a.rb" },
                  { "class" => "A", "file" => "z.rb" }, { "class" => "B", "file" => "z.rb" }],
                 JSON.parse(text)["summary"]["callback_growth"]
    assert_equal text, render_growth(rows.reverse)
  end

  # json_safe covers the key: a control character survives as itself, and a
  # byte that is not UTF-8 still gives valid JSON.
  def test_callback_growth_names_with_odd_bytes_render_as_valid_json
    rows = JSON.parse(render_growth([["Once\e[2J", "a.rb"], ["Caf\xE9".b, "b.rb"]]))["summary"]["callback_growth"]
    assert_equal "Once\e[2J", rows[0]["class"]
    assert rows[1]["class"].valid_encoding?
    assert_equal "b.rb", rows[1]["file"]
  end

  # #495: timing is null when the caller gives none, and each phase rounds to
  # three decimals with a nil phase kept as null.
  def test_timing_is_null_without_a_caller_value
    doc = render([killed_mutant])
    assert doc.key?("timing")
    assert_nil doc["timing"]
  end

  def test_timing_rounds_and_keeps_null_phases
    out = StringIO.new
    timing = { total_seconds: 1.23456, boot_seconds: nil, coverage_seconds: 0.0004,
               clean_check_seconds: 2.0, mutants_seconds: 0.5 }
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json", timing: timing)
    assert_equal({ "total_seconds" => 1.235, "boot_seconds" => nil, "coverage_seconds" => 0.0,
                   "clean_check_seconds" => 2.0, "mutants_seconds" => 0.5 }, JSON.parse(out.string)["timing"])
  end

  # #495: seconds on survivors, killed and no_verdict entries, rounded; null
  # when the result has none. Checked for each list.
  def test_seconds_on_survivors_killed_and_no_verdict
    m = mutation_at("100", "0", :literal_mutation)
    { "survivors" => Mutineer::Result.survived, "killed" => Mutineer::Result.killed,
      "no_verdict" => Mutineer::Result.timeout }.each do |list, base|
      timed = render([base.with(subject: subject, mutation: m, id: "t1", seconds: 0.12345)])[list].first
      assert_equal 0.123, timed["seconds"], list
      untimed = render([base.with(subject: subject, mutation: m, id: "t2")])[list].first
      assert untimed.key?("seconds"), list
      assert_nil untimed["seconds"], list
    end
  end

  # The other lists do not carry seconds (#495 names three).
  def test_other_lists_have_no_seconds
    m = mutation_at("100", "0", :literal_mutation)
    rows = [Mutineer::Result.unplaceable, Mutineer::Result.ran_at_load, Mutineer::Result.no_coverage,
            Mutineer::Result.ignored].each_with_index.map do |r, i|
      r.with(subject: subject, mutation: m, id: "noseconds#{i}", seconds: 1.0)
    end
    doc = render(rows)
    %w[unplaceable ran_at_load no_coverage ignored].each do |list|
      refute_empty doc[list], list
      doc[list].each { |entry| refute entry.key?("seconds"), list }
    end
  end

  # #498 and #526 name four lists. The other lean lists keep their shape.
  def test_other_lean_lists_have_no_diff
    rows = [Mutineer::Result.no_coverage, Mutineer::Result.uncapturable,
            Mutineer::Result.ignored].each_with_index.map do |r, i|
      r.with(subject: subject, mutation: mutation_at("100", "0", :literal_mutation), id: "lean0000000#{i}")
    end
    doc = render(rows)
    %w[no_coverage uncapturable ignored].each do |list|
      refute_empty doc[list], list
      doc[list].each { |entry| refute entry.key?("diff"), list }
    end
  end

  # #526: an uncapturable mutant's no_verdict[] entry has the diff that its
  # uncapturable[] entry lacks.
  def test_uncapturable_mutant_has_the_diff_only_in_no_verdict
    m = mutation_at("100", "0", :literal_mutation)
    doc = render([Mutineer::Result.uncapturable.with(subject: subject, mutation: m, id: "uncap0000001")])
    refute doc["uncapturable"].first.key?("diff")
    assert doc["no_verdict"].first["diff"].start_with?("--- a/#{FILE}\n")
  end

  # #286: a ran_at_load mutant that survived its tests is counted and marked,
  # so a reader can see survivors that ran_at_load hides.
  def test_ran_at_load_entries_say_which_survived_their_tests
    tested = Mutineer::Result.survived.with(status: :ran_at_load, tested_at_load: true, subject: subject,
                                            id: "aaa111", mutation: mutation_at(">=", ">", :comparison))
    plain = Mutineer::Result.ran_at_load.with(subject: subject, id: "bbb222",
                                              mutation: mutation_at("100", "0", :literal_mutation))
    doc = render([Mutineer::Result.killed, plain, tested])
    assert_equal [2, 1], doc["summary"].values_at("ran_at_load", "ran_at_load_tested")
    assert_equal [["aaa111", true], ["bbb222", false]], doc["ran_at_load"].map { |h| h.values_at("id", "tested") }
  end

  # #286: `tested` sits before `copies`, which stays the last key.
  def test_tested_precedes_copies_on_a_ran_at_load_row
    row = Mutineer::Result.ran_at_load.with(subject: subject, id: "kept00000004", tested_at_load: true,
                                            mutation: mutation_at("100", "0", :literal_mutation))
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([row]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "kept00000004" => ["drop00000004"] })
    entry = JSON.parse(out.string)["ran_at_load"].first
    assert_equal %w[diff tested copies], entry.keys.last(3)
  end

  # #286: only ran_at_load[] entries carry `tested`.
  def test_other_lists_have_no_tested
    m = mutation_at("100", "0", :literal_mutation)
    rows = [Mutineer::Result.killed, Mutineer::Result.unplaceable, Mutineer::Result.error,
            Mutineer::Result.ignored].each_with_index.map do |r, i|
      r.with(subject: subject, mutation: m, id: "notested#{i}", tested_at_load: true)
    end
    doc = render(rows)
    %w[killed unplaceable no_verdict ignored].each do |list|
      refute_empty doc[list], list
      doc[list].each { |entry| refute entry.key?("tested"), list }
    end
  end

  # copies stays the last key on a row that gains diff and seconds.
  def test_copies_follow_the_diff_on_a_killed_row
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant(id: "kept00000003")]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "kept00000003" => ["drop00000003"] })
    entry = JSON.parse(out.string)["killed"].first
    assert_equal %w[diff seconds copies], entry.keys.last(3)
    assert_equal ["drop00000003"], entry["copies"]
  end

  def test_killed_array_sorted_by_file_line_operator_id
    zid = killed_mutant(token: "100", replacement: "0", operator: :literal_mutation, id: "zid")
    aid = killed_mutant(token: "100", replacement: "1", operator: :literal_mutation, id: "aid")
    # Same file/line/operator; input order is zid then aid — sort by id.
    ids = render([zid, aid])["killed"].map { |h| h.values_at("operator", "id") }
    assert_equal [%w[literal_mutation aid], %w[literal_mutation zid]], ids
  end

  # #126: the report names its id format, so a later --baseline load knows its
  # ids include the file path. 2.0 removes summary.legacy_id_matches.
  def test_summary_records_the_id_format_and_omits_legacy_matches
    doc = render([killed_mutant, survivor])
    assert_equal 3, doc["summary"]["id_format"]
    refute doc["summary"].key?("legacy_id_matches")
    assert_equal [], doc["summary"]["unmatched_ignores"]
  end

  # #377: the ids stay in the order the caller passed. File order is the CLI's job.
  def test_summary_keeps_unmatched_ignore_ids_in_order
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              unmatched_ignores: %w[bbbbbbbbbbbb aaaaaaaaaaaa])
    assert_equal %w[bbbbbbbbbbbb aaaaaaaaaaaa], JSON.parse(out.string)["summary"]["unmatched_ignores"]
  end

  # A --since run's report must say so, so a consumer (or a later --baseline
  # load) knows its score covers only the changed-line mutants.
  # #552: a run that since_paired_tests narrowed says so; any other run reports false.
  def test_tests_narrowed_is_false_by_default_and_true_when_passed
    reports = [{}, { tests_narrowed: true }].map do |extra|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                        .report(out: out, err: StringIO.new, format: "json", **extra)
      JSON.parse(out.string)["summary"]["tests_narrowed"]
    end
    assert_equal [false, true], reports
  end

  # #652: the reporter's own fail_fast is enough, so a caller that forgets the
  # keyword cannot write a fail-fast report as a full one.
  def test_summary_marks_a_partial_run
    [[{}, {}, false], [{}, { partial: true }, true], [{ fail_fast: true }, {}, true]].each do |build, call, expected|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC }, **build)
                        .report(out: out, err: StringIO.new, format: "json", **call)
      assert_equal expected, JSON.parse(out.string)["summary"]["partial"], [build, call].inspect
    end
  end

  # 20-D2 R15: summary.backend and summary.strategy name the path that made
  # the verdicts. Left out, both are null.
  def test_summary_names_the_backend_and_the_strategy
    [%w[daemon reload], %w[in_process redefine], %w[test_command reload], [nil, nil]].each do |backend, strategy|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                        .report(out: out, err: StringIO.new, format: "json", backend: backend, strategy: strategy)
      summary = JSON.parse(out.string)["summary"]
      assert summary.key?("backend")
      assert summary.key?("strategy")
      assert_equal [backend, strategy], summary.values_at("backend", "strategy")
    end
  end

  # #651: a later --baseline run reads these to see if it covers the same code.
  def test_summary_records_the_selection
    [[{ sources: %w[lib/a.rb lib/b.rb], operators: %w[arithmetic] }, %w[lib/a.rb lib/b.rb], %w[arithmetic]],
     [{}, nil, nil]].each do |given, sources, operators|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                        .report(out: out, err: StringIO.new, format: "json", **given)
      summary = JSON.parse(out.string)["summary"]
      assert summary.key?("sources")
      assert summary.key?("operators")
      assert_equal [sources, operators], summary.values_at("sources", "operators")
    end
  end

  # #651: the cause of a skipped score check, null when the delta has none.
  def test_baseline_block_gives_the_selection_gap
    [nil, "this run uses other operators"].each do |gap|
      delta = Mutineer::Baseline::Delta.new(new_survivors: [], fixed_survivors: [], score_before: 90.0,
                                            score_after: 50.0, score_drop: false, score_comparable: false,
                                            regressed: false, **{ selection_gap: gap }.compact)
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                        .report(out: out, err: StringIO.new, format: "json", baseline: delta)
      baseline = JSON.parse(out.string)["baseline"]
      assert baseline.key?("selection_gap")
      assert_equal [gap], baseline.values_at("selection_gap")
    end
  end

  # #728: the narrowed clean check's files, sorted, when the wide retry let the
  # run go on; null otherwise.
  def test_narrowed_clean_failed_is_null_by_default_and_sorted_when_passed
    reports = [{}, { narrowed_clean_failed: %w[test/b_test.rb test/a_test.rb] }].map do |extra|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                        .report(out: out, err: StringIO.new, format: "json", **extra)
      JSON.parse(out.string)["summary"]["narrowed_clean_failed"]
    end
    assert_equal [nil, %w[test/a_test.rb test/b_test.rb]], reports
  end

  def test_scoped_run_records_scoped_true
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json", scoped: true)
    assert_equal true, JSON.parse(out.string)["summary"]["scoped"]
  end

  # Until this key existed, Result#details was built and rendered nowhere, so a
  # daemon crash reached the user as nothing but a bump in the errored count.
  def test_no_verdict_entries_carry_their_cause
    doc = render([Mutineer::Result.error("daemon worker crashed: Errno::EPIPE"),
                  Mutineer::Result.timeout, killed_mutant])
    entries = doc["no_verdict"]

    assert_equal 2, entries.size
    assert_equal doc["summary"]["no_verdict"], entries.size
    crash = entries.find { |e| e["status"] == "error" }
    assert_match(/daemon worker crashed/, crash["details"])
    assert_equal "timeout", entries.find { |e| e["status"] == "timeout" }["status"]
  end

  # An error without a subject or mutation has a null file and line.
  # It must still appear rather than break the sort or vanish from the array.
  def test_no_verdict_entry_without_a_subject_still_appears
    doc = render([Mutineer::Result.error("boot failed"), survivor])
    entry = doc["no_verdict"].first

    assert_nil entry["file"]
    assert_nil entry["line"]
    assert_nil entry["operator"]
    assert_nil entry["token"]
    assert entry.key?("diff")
    assert_nil entry["diff"]
    assert_equal "boot failed", entry["details"]
  end

  # #388: an errored mutant is named like a no_coverage one, and its cause is
  # redacted whatever produced it.
  def test_no_verdict_entries_name_the_mutant_and_hide_the_password
    url = "postgres://u:s3cret@ho st/db"
    saved = ENV.fetch("DATABASE_URL", nil)
    ENV["DATABASE_URL"] = url
    error = Mutineer::Result.error("RuntimeError: no connection: #{url}")
                            .with(subject: subject, mutation: mutation_at(">=", ">", :comparison), id: "abc")
    timeout = Mutineer::Result.timeout.with(subject: subject, mutation: mutation_at("100", "0", :literal_mutation))
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([error, timeout]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json")
    entries = JSON.parse(out.string)["no_verdict"]
    errored = entries.find { |e| e["status"] == "error" }

    assert_equal "comparison", errored["operator"]
    assert_equal ">=", errored["token"]
    assert_equal "RuntimeError: no connection: postgres://u:[REDACTED]@ho st/db", errored["details"]
    refute_includes out.string, "s3cret"
    assert_equal "literal_mutation", entries.find { |e| e["status"] == "timeout" }["operator"]
    assert_nil entries.find { |e| e["status"] == "timeout" }["details"]
  ensure
    ENV["DATABASE_URL"] = saved
  end

  # The gate counts uncapturable, and the docs send the user to no_verdict[] to see
  # what failed, so a run failed purely by uncapturable mutants must not find it empty.
  def test_no_verdict_includes_uncapturable_because_the_gate_counts_it
    unc = Mutineer::Result.uncapturable.with(subject: subject,
                                             mutation: mutation_at("100", "0", :literal_mutation))
    doc = render([unc, killed_mutant])

    assert_equal 1, doc["no_verdict"].size
    assert_equal "uncapturable", doc["no_verdict"].first["status"]
    assert_equal doc["summary"]["no_verdict"], doc["no_verdict"].size
    # It keeps its own lean array too, for consumers that already read that key.
    assert_equal 1, doc["uncapturable"].size
  end

  # Entries without a location share the same sort key. Several mutants
  # can also share a line, so ties must not preserve worker finish order.
  def test_no_verdict_order_is_stable_for_colliding_entries
    a = Mutineer::Result.error("one").with(subject: subject, mutation: mutation_at(">=", ">", :comparison), id: "aaa")
    b = Mutineer::Result.error("two").with(subject: subject, mutation: mutation_at(">=", ">", :comparison), id: "bbb")
    pre1 = Mutineer::Result.error("boot a")
    pre2 = Mutineer::Result.timeout

    forward = render([a, b, pre1, pre2])["no_verdict"]
    reverse = render([pre2, pre1, b, a])["no_verdict"]

    assert_equal forward, reverse, "the array must not carry input order between runs"
  end

  # The two figures the completeness gate is computed from, so a consumer never has
  # to re-derive which statuses count.
  def test_summary_carries_the_figures_the_gate_uses
    uncovered = Mutineer::Result.no_coverage.with(subject: subject,
                                                  mutation: mutation_at("100", "0", :literal_mutation))
    doc = render([Mutineer::Result.error("x"), killed_mutant, uncovered])

    assert_equal 2, doc["summary"]["attempted"] # no_coverage was never attempted
    assert_equal 1, doc["summary"]["no_verdict"]
  end

  def test_no_coverage_entry_names_the_mutation_and_carries_its_id
    uncovered = Mutineer::Result.no_coverage.with(subject: subject, id: "abc123def456",
                                                  mutation: mutation_at("100", "0", :literal_mutation))
    entry = render([uncovered])["no_coverage"].first

    expected = { "subject" => "Pricing#total", "file" => FILE, "line" => 3,
                 "operator" => "literal_mutation", "token" => "100", "id" => "abc123def456" }
    assert_equal expected, entry
  end

  def test_ignored_entries_on_one_line_and_operator_are_ordered_by_id
    later = Mutineer::Result.ignored.with(subject: subject, id: "bbbbbbbbbbbb",
                                          mutation: mutation_at(">=", ">", :comparison))
    earlier = Mutineer::Result.ignored.with(subject: subject, id: "aaaaaaaaaaaa",
                                            mutation: mutation_at(">=", "<", :comparison))

    assert_equal %w[aaaaaaaaaaaa bbbbbbbbbbbb], render([later, earlier])["ignored"].map { |e| e["id"] }
  end

  # The reason is present only when the user wrote one.
  def test_ignored_reason_is_omitted_when_absent
    with_reason = Mutineer::Result.ignored.with(subject: subject, id: "aaaaaaaaaaaa",
                                                reason: "only 20 is tested",
                                                mutation: mutation_at(">=", ">", :comparison))
    plain = Mutineer::Result.ignored.with(subject: subject, id: "bbbbbbbbbbbb",
                                          mutation: mutation_at(">=", "<", :comparison))
    rows = render([with_reason, plain])["ignored"]

    assert_equal "only 20 is tested", rows[0]["reason"]
    refute rows[1].key?("reason")
  end

  def test_no_coverage_entries_on_one_line_are_ordered_by_operator_then_id
    first = Mutineer::Result.no_coverage.with(subject: subject, id: "bbbbbbbbbbbb",
                                              mutation: mutation_at(">=", ">", :comparison))
    second = Mutineer::Result.no_coverage.with(subject: subject, id: "aaaaaaaaaaaa",
                                               mutation: mutation_at("100", "0", :literal_mutation))
    third = Mutineer::Result.no_coverage.with(subject: subject, id: "aaaaaaaaaaaa",
                                              mutation: mutation_at(">=", "<", :comparison))

    ids = render([second, first, third])["no_coverage"].map { |e| [e["operator"], e["id"]] }
    assert_equal [%w[comparison aaaaaaaaaaaa], %w[comparison bbbbbbbbbbbb], %w[literal_mutation aaaaaaaaaaaa]], ids
  end

  # #374: a dropped repeat is listed on the kept mutant and counted. A mutant
  # with none omits the key. A skipped mutant has no row, so its repeats
  # are not counted.
  def test_copies_are_listed_on_the_kept_mutant_and_counted
    kept = survivor.with(id: "kept00000001")
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([kept]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "kept00000001" => ["drop00000001"] })
    doc = JSON.parse(out.string)
    assert_equal ["drop00000001"], doc["survivors"].first["copies"]
    assert_equal 1, doc["summary"]["dropped"]
    assert_equal 1, doc["summary"]["total"]
    assert_equal 1, doc["summary"]["survived"]
    assert_equal 0.0, doc["summary"]["score"]

    plain = render([survivor.with(id: "kept00000002")])
    refute plain["survivors"].first.key?("copies")
    assert_equal 0, plain["summary"]["dropped"]

    # A copy of a mutant this report does not list (an unscheduled --fail-fast
    # mutant, for example) is not counted.
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([kept]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "kept00000001" => ["drop00000001"], "other0000001" => ["drop00000009"] })
    assert_equal 1, JSON.parse(out.string)["summary"]["dropped"]

    skipped = Mutineer::Result.skipped.with(subject: subject, id: "skip00000001",
                                            mutation: mutation_at(">=", ">", :comparison))
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([skipped]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "skip00000001" => ["drop00000002"] })
    assert_equal 0, JSON.parse(out.string)["summary"]["dropped"]
  end

  # An uncapturable mutant is in two arrays. Both rows show the same copies.
  # summary.dropped counts that copy once.
  def test_uncapturable_copies_are_listed_twice_and_counted_once
    row = Mutineer::Result.uncapturable.with(subject: subject, id: "uncap0000001",
                                             mutation: mutation_at(">=", ">", :comparison))
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([row]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "uncap0000001" => ["drop00000004"] })
    doc = JSON.parse(out.string)
    assert_equal ["drop00000004"], doc["uncapturable"].first["copies"]
    assert_equal ["drop00000004"], doc["no_verdict"].first["copies"]
    assert_equal 1, doc["summary"]["dropped"]
  end

  def test_ignored_row_lists_its_dropped_copies
    ignored = Mutineer::Result.ignored.with(subject: subject, id: "ignr00000001", reason: "same edit",
                                            mutation: mutation_at(">=", ">", :comparison))
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([ignored]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              copies: { "ignr00000001" => ["drop00000003"] })
    doc = JSON.parse(out.string)
    row = doc["ignored"].first
    assert_equal ["drop00000003"], row["copies"]
    assert_equal "same edit", row["reason"]
    assert_equal 1, doc["summary"]["dropped"]
  end

  def test_survivor_entry_has_all_keys_and_diff
    s = render([survivor])["survivors"].first
    assert_equal "Pricing#total", s["subject"]
    assert_equal FILE, s["file"]
    assert_equal 3, s["line"]
    assert_equal "comparison", s["operator"]
    assert_includes s["diff"], "--- a/#{FILE}"
    assert_includes s["diff"], "+++ b/#{FILE}"
    assert_includes s["diff"], "@@ -3 +3 @@"
    assert_includes s["diff"], "-    if price >= 100"
    assert_includes s["diff"], "+    if price > 100"
  end

  # #106: a mutant on the last line of a file with no final newline marks both
  # sides, so git apply does not add a newline.
  def test_survivor_diff_at_end_of_file_without_newline_applies_with_git
    src = "class Foo\n  def bar(x) = x >= 1\nend"
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                 singleton: false, def_node: def_node)
    tail = Mutineer::Mutation.new(start_offset: src.index("x >= 1"), end_offset: src.bytesize,
                                  replacement: "x > 1\nend", operator: :comparison)
    assert_git_applies(subj, src, tail, "@@ -2,2 +2,2 @@")
    # A one-line mutant on a last line with no final newline.
    one_line_src = "class Foo; def bar(x) = x >= 1; end"
    one_line = Mutineer::Mutation.new(start_offset: one_line_src.index(">="), end_offset: one_line_src.index(">=") + 2,
                                      replacement: ">", operator: :comparison)
    assert_git_applies(subj, one_line_src, one_line, "@@ -1 +1 @@\n-class Foo; def bar(x) = x >= 1; end\n\\ No newline")
  end

  # PR #194 review: the newline state is each side's own. A replacement that
  # adds the missing final newline, and a range that ends right after the
  # file's final newline, both apply.
  def test_survivor_diff_tracks_each_sides_final_newline
    src = "class Foo; def bar(x) = x >= 1; end"
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                 singleton: false, def_node: def_node)
    adds_newline = Mutineer::Mutation.new(start_offset: src.index("end"), end_offset: src.bytesize,
                                          replacement: "end\n", operator: :statement_removal)
    assert_git_applies(subj, src, adds_newline, "@@ -1 +1 @@\n-#{src}\n\\ No newline at end of file\n+#{src}\n")

    with_newline = "#{src}\n"
    covers_final_newline = Mutineer::Mutation.new(start_offset: with_newline.index(">="),
                                                  end_offset: with_newline.bytesize,
                                                  replacement: "> 1; end\n", operator: :comparison)
    assert_git_applies(subj, with_newline, covers_final_newline, "@@ -1 +1 @@")
  end

  # #106: a CRLF file keeps its "\r" in the diff, so git applies it unchanged.
  def test_survivor_diff_of_a_crlf_file_applies_with_git
    src = "class Foo\r\n  def bar(x)\r\n    log(x,\r\n        y)\r\n    x\r\n  end\r\nend\r\n"
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                 singleton: false, def_node: def_node)
    multiline = Mutineer::Mutation.new(start_offset: src.index("log"), end_offset: src.index("y)") + 2,
                                       replacement: "nil", operator: :statement_removal)
    assert_git_applies(subj, src, multiline, "@@ -3,2 +3 @@")
  end

  # #106: the hunk header counts the lines the diff removes and adds, so an
  # independent consumer (git apply) accepts the patch, and applying it gives
  # the same file as Mutation#apply.
  def test_survivor_diffs_apply_cleanly_with_git
    src = "class Foo\n  def bar(x)\n    log(x,\n        y)\n    \"caf\u00e9\" if x >= 1\n    x\n  end\nend\n"
    def_node = Mutineer::Parser.parse_string(src).value.statements.body.first.body.body.first
    subj = Mutineer::Subject.new(file: "foo.rb", namespace: ["Foo"], name: :bar,
                                 singleton: false, def_node: def_node)
    multiline = Mutineer::Mutation.new(start_offset: src.index("log"), end_offset: src.index("y)") + 2,
                                       replacement: "nil", operator: :statement_removal)
    utf8 = Mutineer::Mutation.new(start_offset: src.byteindex(">="), end_offset: src.byteindex(">=") + 2,
                                  replacement: ">", operator: :comparison)
    # Empties a line: the `+` side is one empty line, not zero lines.
    line_start = src.byteindex("    x\n  end")
    emptied = Mutineer::Mutation.new(start_offset: line_start, end_offset: line_start + 5,
                                     replacement: "", operator: :statement_removal)
    # A replacement ending in a newline adds a line.
    split = Mutineer::Mutation.new(start_offset: line_start + 4, end_offset: line_start + 5,
                                   replacement: "x\n", operator: :statement_removal)

    { multiline => "@@ -3,2 +3 @@", utf8 => "@@ -5 +5 @@", emptied => "@@ -6 +6 @@\n-    x\n+\n",
      split => "@@ -6 +6,2 @@" }.each { |m, header| assert_git_applies(subj, src, m, header) }
  end

  def test_empty_arrays_when_nothing_survives
    doc = render([killed_mutant])
    assert_equal [], doc["survivors"]
    assert_equal [], doc["no_coverage"]
    assert_equal 1, doc["killed"].size
    assert_equal 100.0, doc["summary"]["score"]
  end

  # C8: empty denominator emits null (not 0.0), matching the nil-vs-0.0 discipline.
  def test_zero_mutations_score_is_null_not_raise
    doc = render([])
    assert_nil doc["summary"]["score"]
    assert_equal 0, doc["summary"]["total"]
  end

  def test_all_errored_score_is_null_not_raise
    doc = render([Mutineer::Result.error, Mutineer::Result.timeout])
    assert_nil doc["summary"]["score"]
    assert_equal 2, doc["summary"]["total"]
    assert_operator doc["summary"]["errored"] + doc["summary"]["timeout"], :==, 2
  end

  def test_survivors_sorted_by_file_line_operator
    a = Mutineer::Result.survived.with(subject: subject, mutation: mutation_at("100", "0", :literal_mutation))
    b = Mutineer::Result.survived.with(subject: subject, mutation: mutation_at(">=", ">", :comparison))
    # input order [a (line 3, literal), b (line 3, comparison)]; comparison < literal
    ops = render([a, b])["survivors"].map { |s| s["operator"] }
    assert_equal %w[comparison literal_mutation], ops
  end

  # #9: additive uncapturable count + list, distinct from no_coverage; score unaffected.
  def test_uncapturable_summary_count_and_list
    unc = Mutineer::Result.uncapturable.with(subject: subject, id: "abc123def456",
                                             mutation: mutation_at("100", "0", :literal_mutation))
    doc = render([killed_mutant(id: "killedother01"), survivor, unc])
    assert_equal 1, doc["summary"]["uncapturable"]
    assert_equal 50.0, doc["summary"]["score"] # killed+survived only; uncapturable excluded
    entry = doc["uncapturable"].first
    assert_equal "Pricing#total", entry["subject"]
    assert_equal FILE, entry["file"]
    assert_equal 3, entry["line"]
    assert_equal %w[literal_mutation 100 abc123def456], entry.values_at("operator", "token", "id")
    assert_equal [], doc["no_coverage"] # not conflated with no_coverage
  end

  def test_unplaceable_summary_count_and_list_stay_out_of_no_verdict
    unp = Mutineer::Result.unplaceable.with(subject: subject, id: "abc123def456",
                                            mutation: mutation_at("100", "0", :literal_mutation))
    doc = render([killed_mutant(id: "killedother01"), survivor, unp])
    assert_equal 1, doc["summary"]["unplaceable"]
    assert_equal [0, 0, 2, 50.0], doc["summary"].values_at("uncapturable", "no_verdict", "attempted", "score")
    entry = doc["unplaceable"].first
    assert_equal ["Pricing#total", FILE, 3], entry.values_at("subject", "file", "line")
    assert_equal %w[literal_mutation 100 abc123def456], entry.values_at("operator", "token", "id")
    assert_equal [], doc["uncapturable"]
    assert_equal [], doc["no_verdict"]
  end

  def test_ran_at_load_summary_count_and_list_stay_out_of_no_verdict
    ral = Mutineer::Result.ran_at_load.with(subject: subject, id: "abc123def456",
                                            mutation: mutation_at("100", "0", :literal_mutation))
    doc = render([killed_mutant(id: "killedother01"), survivor, ral])
    assert_equal 1, doc["summary"]["ran_at_load"]
    assert_equal [0, 2, 50.0], doc["summary"].values_at("no_verdict", "attempted", "score")
    entry = doc["ran_at_load"].first
    assert_equal ["Pricing#total", FILE, 3], entry.values_at("subject", "file", "line")
    assert_equal %w[literal_mutation 100 abc123def456], entry.values_at("operator", "token", "id")
    assert_equal [], doc["survivors"].select { |h| h["id"] == "abc123def456" }
    assert_equal [], doc["no_verdict"]
  end

  # #11: additive per_source array, sorted by file, with per-file counts + score.
  def test_per_source_array_sorted_with_scores
    other = Mutineer::Subject.new(file: "z.rb", namespace: ["Z"], name: :m,
                                  singleton: false, def_node: nil)
    z_src = "class Z\n  def m\n    1 + 1\n  end\nend\n"
    z_mut = Mutineer::Mutation.new(start_offset: z_src.index("+"), end_offset: z_src.index("+") + 1,
                                   replacement: "-", operator: :arithmetic)
    results = [
      killed_mutant, # pricing.rb
      survivor,      # pricing.rb survivor
      Mutineer::Result.killed.with(subject: other, mutation: z_mut, id: "zkilled000001")
    ]
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { FILE => SRC, "z.rb" => z_src })
                      .report(out: out, err: StringIO.new, format: "json")
    per = JSON.parse(out.string)["per_source"]
    assert_equal [FILE, "z.rb"], per.map { |h| h["file"] }
    pricing = per.find { |h| h["file"] == FILE }
    assert_equal 2, pricing["total"]
    assert_equal 50.0, pricing["score"]
    assert_equal 100.0, per.find { |h| h["file"] == "z.rb" }["score"]
  end

  def test_output_to_file_keeps_stdout_clean
    Dir.mktmpdir do |dir|
      path = File.join(dir, "r.json")
      out = StringIO.new
      err = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([survivor]), { FILE => SRC })
                      .report(out: out, err: err, format: "json", output: path)
      assert_empty out.string
      assert_includes err.string, "Report written to"
      assert JSON.parse(File.read(path))
    end
  end

  # --- matrix (schema 1.5, only with --matrix) --------------------------------

  MT_A = ["test/pricing_test.rb", "PricingTest#test_a", "PricingTest#test_a"].freeze
  MT_B = ["test/pricing_test.rb", "PricingTest#test_b", "PricingTest#test_b"].freeze
  MT_C = ["test/other_test.rb", "OtherTest#test_c", "OtherTest#test_c"].freeze

  def mt(test) = { "file" => test[0], "name" => test[1], "id" => test[2] }

  def with_row(result, killed_by, ran, complete: true)
    result.with(kills: Mutineer::Kills.new(killed_by: killed_by.sort, ran: (ran + killed_by).uniq.sort,
                                           complete: complete))
  end

  # A killed mutant both MT_A and MT_B kill, and a survivor; MT_C kills nothing.
  def matrix_results
    killed = Mutineer::Result.killed.with(subject: subject, mutation: mutation_at("100", "0", :literal_mutation),
                                          id: "killedid0001")
    [with_row(killed, [MT_A, MT_B], [MT_C]), with_row(survivor.with(id: "survivorid01"), [], [MT_A, MT_C])]
  end

  def render_matrix(results)
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new(results), { FILE => SRC },
                           matrix: Mutineer::KillMatrix.new(results))
                      .report(out: out, err: StringIO.new, format: "json")
    out.string
  end

  def test_no_matrix_key_without_the_flag
    refute render(matrix_results).key?("matrix")
  end

  def test_matrix_block_lists_tests_rows_blind_and_redundant
    m = JSON.parse(render_matrix(matrix_results))["matrix"]

    assert_equal true, m["complete"]
    assert_equal [mt(MT_C).merge("kills" => 0), mt(MT_A).merge("kills" => 1), mt(MT_B).merge("kills" => 1)],
                 m["tests"]
    # Same file and line: rows sort by operator, so the comparison survivor is first.
    assert_equal [{ "subject" => "Pricing#total", "file" => FILE, "line" => 3, "operator" => "comparison",
                    "id" => "survivorid01", "status" => "survived", "killed_by" => [], "ran" => 2, "complete" => true },
                  { "subject" => "Pricing#total", "file" => FILE, "line" => 3, "operator" => "literal_mutation",
                    "id" => "killedid0001", "status" => "killed", "killed_by" => [1, 2], "ran" => 3,
                    "complete" => true }], m["mutants"]
    assert_equal [mt(MT_C)], m["blind"]
    assert_equal [mt(MT_A), mt(MT_B)], m["redundant"]
  end

  def test_matrix_block_is_byte_stable_across_result_order
    assert_equal render_matrix(matrix_results), render_matrix(matrix_results.reverse)
  end

  def test_matrix_block_marks_an_incomplete_run
    rows = [with_row(survivor, [], [MT_A], complete: false)]
    m = JSON.parse(render_matrix(rows))["matrix"]
    assert_equal false, m["complete"]
    assert_equal false, m["mutants"].first["complete"]
    assert_empty m["blind"]
  end

  def test_summary_reports_declined_per_operator
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([killed_mutant]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json",
                              declined: { "array_literal" => 1, "range" => 2 })
    summary = JSON.parse(out.string)["summary"]
    assert_equal 3, summary["declined"]
    assert_equal({ "array_literal" => 1, "range" => 2 }, summary["declined_by_operator"])
  end

  def test_summary_declined_defaults_to_zero
    summary = render([killed_mutant])["summary"]
    assert_equal 0, summary["declined"]
    assert_equal({}, summary["declined_by_operator"])
  end

  def test_summary_reports_unmutated_subjects
    out = StringIO.new
    entry = { subject: "Day#day", file: FILE, line: 2 }
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.killed]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json", subjects: 2, unmutated_subjects: [entry])
    doc = JSON.parse(out.string)
    assert_equal 2, doc["summary"]["subjects"]
    assert_equal 1, doc["summary"]["unmutated_subjects"]
    assert_equal [{ "subject" => "Day#day", "file" => FILE, "line" => 2 }], doc["unmutated_subjects"]
  end

  # A caller that passes no method counts gets null, not a made-up 0 next to
  # real mutants (unknown is nil, never 0).
  def test_unmutated_subjects_are_null_when_not_supplied
    doc = render([survivor])
    assert_equal 1, doc["summary"]["total"]
    %w[subjects unmutated_subjects].each { |key| assert doc["summary"].key?(key) }
    assert_nil doc["summary"]["subjects"]
    assert_nil doc["summary"]["unmutated_subjects"]
    assert doc.key?("unmutated_subjects")
    assert_nil doc["unmutated_subjects"]
  end

  def test_unmutated_subjects_report_zero_when_supplied_empty
    out = StringIO.new
    Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.killed]), { FILE => SRC })
                      .report(out: out, err: StringIO.new, format: "json", subjects: 3, unmutated_subjects: [])
    doc = JSON.parse(out.string)
    assert_equal [3, 0, []], [doc["summary"]["subjects"], doc["summary"]["unmutated_subjects"], doc["unmutated_subjects"]]
  end

  # The two values are one unit: half of them is unknown, never a count next
  # to a null.
  def test_unmutated_subjects_are_null_when_only_half_is_supplied
    entry = { subject: "Day#day", file: FILE, line: 2 }
    [{ unmutated_subjects: [entry] }, { subjects: 2 }].each do |half|
      out = StringIO.new
      Mutineer::Reporter.new(Mutineer::AggregateResult.new([Mutineer::Result.killed]), { FILE => SRC })
                        .report(out: out, err: StringIO.new, format: "json", **half)
      doc = JSON.parse(out.string)
      assert_equal [nil, nil, nil], [doc["summary"]["subjects"], doc["summary"]["unmutated_subjects"], doc["unmutated_subjects"]], half.inspect
    end
  end
end
