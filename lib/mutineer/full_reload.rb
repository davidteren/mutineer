# frozen_string_literal: true

module Mutineer
  # The full-reload strategy, app side. Stdlib only.
  #
  # A mutant fork gives Ruby the mutant's text when Rails loads the source
  # file again, then reloads and eager loads the app, so each class body runs
  # once on a new class.
  #
  # @see https://github.com/davidteren/mutineer/issues/389
  # @see https://github.com/davidteren/mutineer/issues/479
  module FullReload
    # Gives the compiled mutant in place of the source file. Ruby asks
    # `load_iseq` for each file it loads; nil means "compile it yourself".
    module Substitute
      # @param path [String] the file Ruby is about to load.
      # @return [RubyVM::InstructionSequence, nil]
      def load_iseq(path)
        target = Mutineer::FullReload.target
        if target && Mutineer::FullReload.same_file?(path, target[0])
          Mutineer::FullReload.hits += 1
          return target[1]
        end
        defined?(super) ? super : nil
      end
    end

    class << self
      # @return [Array(String, RubyVM::InstructionSequence), nil] the source's
      #   real path and the compiled mutant.
      attr_accessor :target

      # @return [Integer] how many times the mutant was given to Ruby.
      attr_accessor :hits

      # The Ruby version of this process, which is the app's Ruby when the
      # daemon has booted.
      #
      # @return [String]
      def ruby_version
        RUBY_VERSION
      end

      # Before the app boots: turn class reloading on, whatever the test
      # environment file says. `before_initialize` runs after that file and
      # before Rails sets up its main autoloader. An app with no ActiveSupport
      # is refused later by {after_boot!}.
      #
      # @return [void]
      def enable_reloading!
        require "active_support/lazy_load_hooks"
        ActiveSupport.on_load(:before_initialize) { |app| app.config.cache_classes = false }
      rescue LoadError
        nil
      end

      # After the boot: refuse an app that cannot reload, then load every class.
      #
      # @return [void]
      # @raise [RuntimeError] when the app is not Rails, the Ruby is too old,
      #   or class reloading is off.
      def after_boot!
        unless rails_app?
          raise "full_reload needs a Rails app (it reloads through Rails.application.reloader). " \
                "Run without --strategy full_reload."
        end
        unless ruby_supported?
          raise "full_reload needs MRI Ruby 3.2 or later in the app " \
                "(it uses RubyVM::InstructionSequence.compile_file and Class#attached_object). " \
                "Run without --strategy full_reload."
        end
        unless Rails.application.config.cache_classes == false &&
               Rails.autoloaders.main.reloading_enabled?
          raise "full_reload: class reloading is off after the boot. " \
                "Something set config.cache_classes or config.enable_reloading after the environment file loaded, " \
                "for example an initializer. Remove that setting for the test environment, " \
                "or run without --strategy full_reload."
        end

        Rails.application.eager_load!
      end

      # Sources the main reloading autoloader does not manage. A reload does
      # not load them again. Only the main loader is asked: Rails turns
      # reloading on for that loader. A loader that cannot say (no
      # `cpath_expected_at`) leaves the list empty, and the fork then reports
      # the file as an error.
      #
      # @param sources [Array<String>] absolute source paths.
      # @return [Array<String>] real paths.
      def unmanaged(sources)
        loader = Rails.autoloaders.main
        sources.map { |path| File.realpath(path) }.reject do |real|
          # No method: an older Zeitwerk cannot say. Leave the file off the
          # list. The fork's hit counter then reports it.
          next true unless loader.respond_to?(:cpath_expected_at)

          loader.cpath_expected_at(real)
        rescue StandardError
          false
        end
      end

      # True when the app's reload does not load `path` again ({.unmanaged}).
      # An older Zeitwerk, which cannot say, is asked for its root directories:
      # a file outside them is not loaded again.
      #
      # @param path [String] an absolute source path.
      # @return [Boolean]
      def leaves_alone?(path)
        return false unless rails_app?

        loader = Rails.autoloaders.main
        return unmanaged([path]).any? if loader.respond_to?(:cpath_expected_at)

        real = File.realpath(path)
        loader.dirs.none? { |dir| real.start_with?("#{File.realpath(dir)}/") }
      end

      # Reload and eager load the app. With a mutant, Ruby gets its compiled
      # text for the source file, and a reload that never loaded it raises.
      # The mutant is compiled before the reload, so a syntax error shows
      # first and the file can be gone when Rails loads the source.
      #
      # @param source_file [String, nil] the file the mutant replaces.
      # @param mutant_path [String, nil] the file that holds the mutant.
      # @param autoload_sources [Array<String>, nil] sources the clean capture
      #   must load when eager load skipped them. The mutant fork loads its
      #   own file through {#load_skipped_target}.
      # @return [void]
      # @raise [SyntaxError] when the mutant does not compile.
      # @raise [RuntimeError] when the reload never loaded the mutant.
      # @raise [StandardError] when a clean reload cannot load an autoload-only source.
      def reload!(source_file = nil, mutant_path = nil, autoload_sources: nil)
        # Only a coverage capture reads it. A mutant fork skips the walk.
        @nameless_before = (nameless_modules unless source_file)
        self.hits = 0
        self.target = if source_file
                        [File.realpath(source_file),
                         RubyVM::InstructionSequence.compile_file(mutant_path)]
                      end
        iseq = RubyVM::InstructionSequence.singleton_class
        iseq.prepend(Substitute) unless iseq.ancestors.include?(Substitute)
        verbose = $VERBOSE
        $VERBOSE = nil
        begin
          Rails.application.reloader.reload!
          Rails.application.eager_load!
          # No mutant: load the same autoload-only sources the mutant fork
          # loads before tests. A class body then sees the same state in both.
          load_autoload_only!(autoload_sources) unless source_file
        ensure
          $VERBOSE = verbose
        end
        return unless source_file && hits.zero?

        load_skipped_target(source_file)
      end

      # True when `mod` existed with no name when the last {#reload!} began.
      # False for every module that had a name then, and false when no reload
      # ran or when it loaded a mutant. Also false for a singleton class: ask about its attached object.
      #
      # @param mod [Module]
      # @return [Boolean]
      def nameless_before_reload?(mod)
        @nameless_before ? @nameless_before.key?(mod) : false
      end

      # The name of `mod`, or nil when it has no permanent one: a class in a
      # constant of a class with no name is `#<Class:0x...>::Result`, and
      # `Module#set_temporary_name` gives any text that is not a constant path.
      # The method is unbound, because an app class can define its own `name`.
      # The pattern has no `\p{...}`: that fixes it to UTF-8, and it then raises
      # for a name from a source file in another encoding.
      #
      # @param mod [Module]
      # @return [String, nil]
      def permanent_name(mod)
        name = Module.instance_method(:name).bind_call(mod)
        name if name&.match?(/\A[[:upper:]][[:word:][:^ascii:]]*(::[[:upper:]][[:word:][:^ascii:]]*)*\z/)
      end

      # True when `path` is the source `real` names. Equal strings match
      # without a stat. The same base name is checked by real path, so a
      # symlink to the source matches and every other file does not.
      #
      # @param path [String]
      # @param real [String]
      # @return [Boolean]
      def same_file?(path, real)
        path == real || (File.basename(path) == File.basename(real) && File.realpath(path) == real)
      rescue SystemCallError
        false
      end

      private

      # Every module with no {.permanent_name} that exists now. A singleton class
      # is left out. The map is weak: a snapshot that kept an old class alive
      # would change what `Class#subclasses` gives the app.
      #
      # @return [ObjectSpace::WeakMap{Module => true}]
      def nameless_modules
        singleton = Module.instance_method(:singleton_class?)
        ObjectSpace.each_object(Module).with_object(ObjectSpace::WeakMap.new) do |mod, found|
          found[mod] = true unless singleton.bind_call(mod) || permanent_name(mod)
        end
      end

      # True when this process has a Rails application.
      #
      # @return [Boolean]
      def rails_app?
        defined?(Rails) && Rails.respond_to?(:application) && !Rails.application.nil?
      end

      # True on MRI 3.2 or later, where `compile_file` and `attached_object` exist.
      #
      # @return [Boolean]
      def ruby_supported?
        return false unless defined?(RubyVM::InstructionSequence)
        return false unless RubyVM::InstructionSequence.respond_to?(:compile_file)
        return false unless Class.method_defined?(:attached_object)

        major, minor, = ruby_version.split(".").map(&:to_i)
        major > 3 || (major == 3 && minor >= 2)
      end

      # Load run sources the eager load skipped and the main autoloader can
      # name. A file already loaded, or one the autoloader does not expect,
      # stays as it is. A path or autoload probe that raises is skipped. A
      # load error propagates, so the clean capture fails instead of scoring
      # a source that did not load.
      #
      # @param sources [Array<String>, nil] absolute source paths.
      # @return [void]
      # @raise [StandardError] when such a source fails to load.
      def load_autoload_only!(sources)
        return if sources.nil? || sources.empty?

        loader = Rails.autoloaders.main
        return unless loader.respond_to?(:load_file) && loader.respond_to?(:cpath_expected_at)

        Array(sources).each do |path|
          begin
            real = File.realpath(path)
            next if loaded_feature?(real)
            next unless loader.cpath_expected_at(real)
          rescue StandardError
            next
          end
          loader.load_file(real)
        end
      end

      # True when Ruby already loaded `real`.
      #
      # @param real [String] a real path.
      # @return [Boolean]
      def loaded_feature?(real)
        $LOADED_FEATURES.any? { |feature| same_file?(feature, real) }
      end

      # Load a source the eager load skipped. A raise after the mutant loaded
      # is the mutant's own error. A raise before it loaded, or no load at
      # all, is the "did not load" error.
      #
      # @param source_file [String]
      # @return [void]
      # @raise [StandardError] the load error when the mutant did load.
      # @raise [RuntimeError] when the mutant never loaded.
      def load_skipped_target(source_file)
        loader = Rails.autoloaders.main
        error = nil
        if loader.respond_to?(:load_file)
          begin
            loader.load_file(target[0])
          rescue StandardError => e
            error = e
          end
        end
        raise error if error && hits.positive?
        return if hits.positive?

        message = "full_reload: the reload did not load #{source_file}, so the mutant did not run"
        message = "#{message} (#{error.class}: #{error.message})" if error
        raise message
      end
    end
  end
end
