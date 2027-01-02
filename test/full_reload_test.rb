# frozen_string_literal: true

require_relative "test_helper"
require "mutineer/full_reload"
require "tmpdir"
require "fileutils"
require "English"

# FullReload is stdlib only and runs in the app process. These tests stub
# Rails and RubyVM so the zero-dependency suite does not boot a Rails app.
class FullReloadTest < Minitest::Test
  def setup
    @previous_verbose = $VERBOSE
  end

  def teardown
    $VERBOSE = @previous_verbose
  end

  def test_the_hook_gives_the_mutant_on_require
    value, hits = in_fork do
      with_source_pair do |source, mutant|
        arm(source, mutant) { require source }
        [widget_value, Mutineer::FullReload.hits]
      end
    end

    assert_equal :mutant, value
    assert_equal 1, hits
  end

  def test_the_hook_gives_the_mutant_on_load
    value, hits = in_fork do
      with_source_pair do |source, mutant|
        arm(source, mutant) { load source }
        [widget_value, Mutineer::FullReload.hits]
      end
    end

    assert_equal :mutant, value
    assert_equal 1, hits
  end

  def test_dir_and_require_relative_resolve_as_for_the_source
    file, dir, side = in_fork do
      Dir.mktmpdir do |root|
        source = File.join(root, "widget.rb")
        mutant = File.join(root, ".mutant.rb")
        File.write(File.join(root, "side.rb"), "SIDE = :neighbor\n")
        File.write(source, "def widget_value; :original; end\n")
        File.write(mutant, <<~RUBY)
          WIDGET_FILE = __FILE__
          WIDGET_DIR = __dir__
          require_relative "side"
        RUBY
        arm(source, mutant) { require source }
        [File.basename(WIDGET_FILE), File.realpath(WIDGET_DIR) == File.realpath(File.dirname(WIDGET_FILE)), SIDE]
      end
    end

    assert_equal [".mutant.rb", true, :neighbor], [file, dir, side]
  end

  def test_loaded_features_holds_the_real_path
    listed = in_fork do
      with_source_pair do |source, mutant|
        real = File.realpath(source)
        arm(source, mutant) { require real }
        $LOADED_FEATURES.any? { |feature| File.basename(feature) == "widget.rb" && File.realpath(feature) == real }
      end
    end

    assert listed
  end

  def test_same_file_matches_the_target_and_nothing_else
    Dir.mktmpdir do |root|
      source_dir = File.join(root, "src")
      other_dir = File.join(root, "other")
      FileUtils.mkdir_p(source_dir)
      FileUtils.mkdir_p(other_dir)
      source = File.join(source_dir, "widget.rb")
      File.write(source, "def widget_value; :original; end\n")
      real = File.realpath(source)
      link_dir = File.join(root, "link")
      File.symlink(source_dir, link_dir)
      linked = File.join(link_dir, "widget.rb")
      same_base = File.join(other_dir, "widget.rb")
      File.write(same_base, "def widget_value; :other; end\n")
      other_base = File.join(source_dir, "other.rb")
      File.write(other_base, "def widget_value; :other; end\n")
      missing = File.join(source_dir, "missing.rb")

      rows = {
        real => true,
        linked => true,
        same_base => false,
        other_base => false,
        missing => false
      }
      Dir.chdir(source_dir) do
        rows["widget.rb"] = true
        rows.each do |path, expected|
          assert_equal expected, Mutineer::FullReload.same_file?(path, real), path
        end
      end
    end
  end

  def test_the_hook_calls_an_earlier_load_iseq_for_other_files
    seen = in_fork do
      with_source_pair do |source, mutant|
        other = File.join(File.dirname(source), "other.rb")
        File.write(other, "OTHER = 1\n")
        asked = []
        earlier = Module.new do
          define_method(:load_iseq) do |path|
            asked << File.basename(path)
            nil
          end
        end
        RubyVM::InstructionSequence.singleton_class.prepend(earlier)
        arm(source, mutant) do
          require source
          require other
        end
        asked
      end
    end

    assert_includes seen, "other.rb"
    refute_includes seen, "widget.rb"
  end

  def test_a_mutant_with_a_syntax_error_raises_before_the_reload
    called = in_fork do
      Dir.mktmpdir do |dir|
        source = File.join(dir, "widget.rb")
        mutant = File.join(dir, "mutant.rb")
        File.write(source, "def widget_value; :original; end\n")
        File.write(mutant, "def widget_value(\n")
        reloaded = false
        with_rails(reload: -> { reloaded = true }) do
          assert_raises(SyntaxError) { Mutineer::FullReload.reload!(source, mutant) }
        end
        reloaded
      end
    end

    refute called
  end

  def test_zero_hits_raises_with_the_file_name
    message = in_fork do
      Dir.mktmpdir do |dir|
        source = File.join(dir, "widget.rb")
        mutant = File.join(dir, "mutant.rb")
        File.write(source, "def widget_value; :original; end\n")
        File.write(mutant, "def widget_value; :mutant; end\n")
        error = nil
        with_rails do
          error = assert_raises(RuntimeError) { Mutineer::FullReload.reload!(source, mutant) }
        end
        error.message
      end
    end

    assert_includes message, "widget.rb"
    assert_includes message, "so the mutant did not run"
  end

  def test_a_target_the_eager_load_skipped_is_loaded_once
    rows = Array.new(3) do |index|
      in_fork do
        Dir.mktmpdir do |dir|
          source = File.join(dir, "widget.rb")
          mutant = File.join(dir, "mutant.rb")
          File.write(source, "def widget_value; :original; end\n")
          File.write(mutant, "def widget_value; :mutant; end\n")
          real = File.realpath(source)
          case index
          when 0 then load_file_row(source, mutant) { |path| require path if path == real }
          when 1 then load_file_row(source, mutant) { raise "missing constant" }
          else
            load_file_row(source, mutant) do |path|
              require path if path == real
              raise "after load"
            end
          end
        end
      end
    end

    assert_equal [:ok, 1, nil], rows[0]
    assert_equal :missing, rows[1][0]
    assert_includes rows[1][2], "RuntimeError"
    assert_includes rows[1][2], "missing constant"
    assert_equal :raised, rows[2][0]
    assert_equal "after load", rows[2][2]
    assert_equal 1, rows[2][1]
  end

  def test_reload_restores_verbose
    verbose = in_fork do
      Dir.mktmpdir do |dir|
        source = File.join(dir, "widget.rb")
        mutant = File.join(dir, "mutant.rb")
        File.write(source, "def widget_value; :original; end\n")
        File.write(mutant, "def widget_value; :mutant; end\n")
        $VERBOSE = true
        with_rails(reload: -> { raise "stop" }) do
          Mutineer::FullReload.reload!(source, mutant) rescue nil
        end
        $VERBOSE
      end
    end

    assert_equal true, verbose
  end

  def test_permanent_name_is_nil_for_a_temporary_name
    unnamed = Class.new
    nested = unnamed.const_set(:Result, Class.new)
    given = Class.new.set_temporary_name("Fake<x>")
    nested_given = given.const_set(:Result, Class.new)
    names = [unnamed, nested, given, nested_given, String, Mutineer::FullReload].map { |mod| Mutineer::FullReload.permanent_name(mod) }

    assert_equal [nil, nil, nil, nil, "String", "Mutineer::FullReload"], names
  end

  # A mutant fork records no coverage, so it does not pay for the snapshot.
  def test_a_mutant_reload_takes_no_snapshot
    held = in_fork do
      Dir.mktmpdir do |dir|
        source = File.join(dir, "widget.rb")
        File.write(source, "def widget_value; :original; end\n")
        old = Class.new
        with_rails(reload: -> { load source }) { Mutineer::FullReload.reload!(source, source) }
        Mutineer::FullReload.nameless_before_reload?(old)
      end
    end

    assert_equal false, held
  end

  def test_a_clean_reload_loads_an_autoload_only_source
    seen = in_fork do
      Dir.mktmpdir do |dir|
        kept = File.join(dir, "kept.rb")
        other = File.join(dir, "other.rb")
        File.write(kept, "KEPT = 1\n")
        File.write(other, "OTHER = 1\n")
        loaded = []
        with_rails(load_file: ->(path) { loaded << File.basename(path) },
                   cpath: ->(path) { File.basename(path) == "kept.rb" ? "Kept" : nil }) do
          Mutineer::FullReload.reload!(autoload_sources: [kept, other])
        end
        loaded
      end
    end

    assert_equal ["kept.rb"], seen
  end

  def test_a_clean_reload_raises_when_an_autoload_only_source_fails_to_load
    error = assert_raises(LoadError) do
      in_fork do
        Dir.mktmpdir do |dir|
          kept = File.join(dir, "kept.rb")
          File.write(kept, "KEPT = 1\n")
          with_rails(load_file: ->(_path) { raise LoadError, "cannot load kept" },
                     cpath: ->(_path) { "Kept" }) do
            Mutineer::FullReload.reload!(autoload_sources: [kept])
          end
        end
      end
    end

    assert_equal "cannot load kept", error.message
  end

  def test_a_clean_reload_skips_a_source_whose_autoload_probe_raises
    seen = in_fork do
      Dir.mktmpdir do |dir|
        kept = File.join(dir, "kept.rb")
        broken = File.join(dir, "broken.rb")
        File.write(kept, "KEPT = 1\n")
        File.write(broken, "BROKEN = 1\n")
        loaded = []
        with_rails(load_file: ->(path) { loaded << File.basename(path) },
                   cpath: lambda { |path|
                     raise "no" if File.basename(path) == "broken.rb"

                     "Kept"
                   }) do
          Mutineer::FullReload.reload!(autoload_sources: [broken, kept])
        end
        loaded
      end
    end

    assert_equal ["kept.rb"], seen
  end

  def test_reload_remembers_the_nameless_modules_from_before_it
    before, after = in_fork do
      old = Class.new
      # An app class can define `name`. The snapshot must not call it.
      custom = Class.new { def self.name = raise("the snapshot called an app method") }
      named = Object.const_set(:FullReloadNamedProbe, Class.new)
      temporary = old.const_set(:Result, Class.new)
      fresh = nil
      ask = ->(mod) { Mutineer::FullReload.nameless_before_reload?(mod) }
      first = ask.call(old)
      with_rails(reload: -> { fresh = Class.new }) { Mutineer::FullReload.reload! }
      [first, { old: ask.call(old), custom: ask.call(custom), named: ask.call(named), temporary: ask.call(temporary),
                singleton: ask.call(old.singleton_class), fresh: ask.call(fresh) }]
    end

    assert_equal false, before, "no reload ran yet"
    assert_equal({ old: true, custom: true, named: false, temporary: true, singleton: false, fresh: false }, after)
  end

  # A source file with an encoding comment gives its constants that encoding.
  def test_a_reload_accepts_a_constant_name_in_another_encoding
    encodings = [Encoding::ISO_8859_1, Encoding::IBM437, Encoding::UTF_8]
    kept = in_fork do
      encodings.map do |encoding|
        name = "FullReloadFactur\u00E9".encode(encoding)
        mod = Object.const_set(name, Class.new)
        with_rails { Mutineer::FullReload.reload! }
        [Mutineer::FullReload.permanent_name(mod) == name, Mutineer::FullReload.nameless_before_reload?(mod)]
      end
    end

    assert_equal [[true, false]] * encodings.size, kept
  end

  # An app can read `Class#subclasses` after the reload.
  def test_the_snapshot_keeps_no_old_class_alive
    left = in_fork do
      base = Class.new
      Array.new(200) { Class.new(base) }.clear
      with_rails { Mutineer::FullReload.reload! }
      GC.start
      base.subclasses.size
    end

    assert_operator left, :<, 100
  end

  def test_unmanaged_lists_a_file_the_main_loader_does_not_manage
    listed = in_fork do
      Dir.mktmpdir do |dir|
        managed = File.join(dir, "managed.rb")
        skipped = File.join(dir, "skipped.rb")
        broken = File.join(dir, "broken.rb")
        [managed, skipped, broken].each { |path| File.write(path, "module X; end\n") }
        with_rails(cpath: lambda { |path|
          raise "no" if File.basename(path) == "broken.rb"
          File.basename(path) == "managed.rb" ? "Managed" : nil
        }) do
          assert_equal [true, false],
                       [skipped, managed].map { |path| Mutineer::FullReload.leaves_alone?(path) }
          Mutineer::FullReload.unmanaged([skipped, managed, broken]).map { |path| File.basename(path) }
        end
      end
    end
    silent = in_fork do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "old.rb")
        File.write(path, "module X; end\n")
        with_rails(cpath: false) { Mutineer::FullReload.unmanaged([path]) }
      end
    end
    older = in_fork do
      Dir.mktmpdir do |dir|
        paths = %w[app lib].map do |root|
          Dir.mkdir(File.join(dir, root))
          File.join(dir, root, "old.rb").tap { |path| File.write(path, "module X; end\n") }
        end
        with_rails(cpath: false, dirs: [File.join(dir, "app")]) do
          paths.map { |path| Mutineer::FullReload.leaves_alone?(path) }
        end
      end
    end

    assert_equal %w[broken.rb skipped.rb], listed.sort
    assert_empty silent
    assert_equal [false, true], older, "an older Zeitwerk still knows its root directories"
  end

  def test_after_boot_refuses_when_reloading_is_off
    message = in_fork do
      with_rails(cache_classes: true) do
        assert_raises(RuntimeError) { Mutineer::FullReload.after_boot! }.message
      end
    end

    assert_includes message, "class reloading is off after the boot"
    assert_includes message, "config.enable_reloading"
    assert_includes message, "run without --strategy full_reload"
  end

  def test_after_boot_refuses_an_old_ruby
    message = in_fork do
      with_rails do
        Mutineer::FullReload.stub(:ruby_version, "3.1.6") do
          assert_raises(RuntimeError) { Mutineer::FullReload.after_boot! }.message
        end
      end
    end

    assert_includes message, "MRI Ruby 3.2 or later"
    assert_includes message, "attached_object"
  end

  def test_after_boot_refuses_an_app_with_no_rails
    message = in_fork do
      assert_raises(RuntimeError) { Mutineer::FullReload.after_boot! }.message
    end

    assert_includes message, "needs a Rails app"
    assert_includes message, "Rails.application.reloader"
  end

  def test_enable_reloading_ignores_a_missing_active_support
    assert_nil Mutineer::FullReload.enable_reloading!
  end

  def test_the_file_loads_without_prism
    lib = File.expand_path("../lib", __dir__)
    script = 'require "mutineer/daemon_server"; print defined?(Prism).inspect'
    out = IO.popen([RbConfig.ruby, "-I#{lib}", "-e", script], err: %i[child out], &:read)

    assert_predicate $CHILD_STATUS, :success?, out
    assert_equal "nil", out
  end

  private

  def with_source_pair
    Dir.mktmpdir do |dir|
      source = File.join(dir, "widget.rb")
      mutant = File.join(dir, "mutant.rb")
      File.write(source, "def widget_value; :original; end\n")
      File.write(mutant, "def widget_value; :mutant; end\n")
      yield source, mutant
    end
  end

  def arm(source, mutant)
    with_rails(reload: -> { yield }) do
      Mutineer::FullReload.reload!(source, mutant)
    end
  end

  def load_file_row(source, mutant)
    outcome = :ok
    detail = nil
    hits = nil
    with_rails(load_file: ->(path) { yield path }) do
      Mutineer::FullReload.reload!(source, mutant)
    rescue RuntimeError => e
      outcome = e.message.include?("did not load") ? :missing : :raised
      detail = e.message
    rescue StandardError => e
      outcome = :raised
      detail = e.message
    ensure
      hits = Mutineer::FullReload.hits
    end
    [outcome, hits, detail]
  end

  def with_rails(cache_classes: false, reload: nil, load_file: nil, cpath: nil, dirs: nil)
    loader = Object.new
    loader.define_singleton_method(:dirs) { dirs } if dirs
    loader.define_singleton_method(:load_file) { |path| load_file.call(path) } if load_file
    if cpath == false
      # An older Zeitwerk: no cpath_expected_at.
    elsif cpath || !load_file
      answer = cpath || ->(_path) { nil }
      loader.define_singleton_method(:cpath_expected_at) { |path| answer.call(path) }
    end
    loader.define_singleton_method(:reloading_enabled?) { cache_classes == false }
    autoloaders = Object.new
    autoloaders.define_singleton_method(:main) { loader }
    reloader = Object.new
    reloader.define_singleton_method(:reload!) { reload&.call }
    config = Struct.new(:cache_classes).new(cache_classes)
    app = Object.new
    app.define_singleton_method(:reloader) { reloader }
    app.define_singleton_method(:eager_load!) {}
    app.define_singleton_method(:config) { config }
    rails = Module.new
    rails.define_singleton_method(:application) { app }
    rails.define_singleton_method(:autoloaders) { autoloaders }
    Object.const_set(:Rails, rails)
    yield
  ensure
    Object.send(:remove_const, :Rails) if defined?(Rails)
  end

  def in_fork
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(Marshal.dump(yield))
    rescue Exception => e # rubocop:disable Lint/RescueException
      writer.write(Marshal.dump(e))
    ensure
      writer.close
      exit!(0)
    end
    writer.close
    status = wait_child(pid)
    payload = Marshal.load(reader)
    reader.close
    assert_predicate status, :success?
    raise payload if payload.is_a?(Exception)

    payload
  end
end
