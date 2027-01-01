# frozen_string_literal: true

require "set" # loads on its own only from Ruby 3.2; the daemon runs on the app's Ruby

module Mutineer
  # Lets the reload strategy run a Rails class body a second time.
  #
  # Reload `load`s the mutant file over a class that is already defined, so the
  # class body runs again. Three Rails macros break on that:
  #
  # - `enum` raises because the enum's methods already exist (#378).
  # - `skip_callback` (and `skip_before_action`, which calls it) raises because
  #   the first run already removed the callback (#384). A conditional skip
  #   (`if:` or `unless:`, also `only:` and `except:`) does not raise: it adds
  #   its condition to the callback a second time (#543).
  # - `define_callbacks` (and `define_model_callbacks`, which calls it) gives
  #   the class and every subclass a new empty chain, so a callback that an
  #   included concern or a subclass in another file added is lost (#504).
  #
  # While {.during_load} runs, an `enum` the class had before the load skips
  # its conflict check, `skip_callback` does not raise for a callback the
  # first run already removed, and drops a conditional skip the first run
  # already applied (see {CallbackReskipping}), and
  # `define_callbacks` skips a chain the class defined before the load (see
  # {CallbackRedefinition}).
  # The original file ran the same macros once with the full checks, so the
  # second run repeats work Rails already accepted. Outside the load, for
  # example while the tests run, the macros run as usual.
  #
  # {.during_load} also loads the original file first when the app autoloads it
  # and nothing has loaded it yet (#383). Ruby would do that anyway when the
  # mutant reopens the constant, but inside the load, after
  # {ConcernBlocks.forget}, so the concern's original `included` block would
  # come back and the mutant's block would raise `MultipleIncludedBlocks`.
  #
  # A second run of the class body also adds each block callback, lambda
  # callback and validator again. Rails replaces a repeated callback only when
  # it names a method. So {.during_load} removes the original's copy of each
  # one the load added again (see {RepeatedCallbacks}, #390). Otherwise a
  # `validates` or a `before_save do ... end` would run twice in every mutant
  # of the file, and a test that counts errors or side effects would give a
  # false kill.
  #
  # Call it only in a forked child that loads the mutant: it prepends onto
  # Rails modules in that process. Without Rails it only runs the block.
  #
  # Stdlib-only, so the app-side daemon can load it.
  module ReloadGuards
    # Skips the conflict check for an enum the class defined before the mutant
    # load began, during that load only.
    module EnumRedeclaration
      private

      # @param enum_name [Symbol, String] the enum being declared.
      # @return [void]
      def detect_enum_conflict!(enum_name, *)
        return if ReloadGuards.loading? && ReloadGuards.enum_existed?(self, enum_name)

        super
      end
    end

    # Makes a repeated skip a no-op, during a mutant load only. The class body
    # outside methods is the original's, and the original's first run already
    # removed the callback from this class, so a skip there is a repeat. It
    # counts as one when each filter is a method the class has (a callback the
    # parent or an included concern installed) or a callback the parent still
    # has. A skip that names neither keeps Rails' check and still raises
    # (scored `error`), so a typo is not hidden.
    #
    # A conditional skip (`if:` or `unless:`, with no block) does not remove
    # the callback: Rails adds the condition to it. A repeat would add the
    # condition a second time, so the condition would run twice (#543). Such a
    # filter is dropped when the class, and each descendant that has the
    # callback, still has the callback object from before the load: the first
    # load's skip already made that entry what it is
    # ({ReloadGuards.fresh_conditional_skips}). When one of them has a new
    # entry, the load added the callback again, so Rails runs the skip.
    module CallbackReskipping
      # @param name [Symbol] the callback chain, such as `:save`.
      # @param filter_list [Array] the kind, the filters, and options.
      # @return [void]
      def skip_callback(name, *filter_list, &block)
        return super unless ReloadGuards.loading?

        options = filter_list.last.is_a?(Hash) ? filter_list.pop : {}
        if block.nil? && (options.key?(:if) || options.key?(:unless))
          filter_list = ReloadGuards.fresh_conditional_skips(self, name, filter_list)
          return if filter_list.nil?
        end
        options = { raise: false }.merge(options) if ReloadGuards.repeated_skip?(self, name, *filter_list)
        super(name, *filter_list, options, &block)
      end
    end

    # Skips a repeated `define_callbacks`, during a mutant load only (#504).
    # The class body outside methods is the original's, so a chain the class
    # itself defined before the load is a repeat. Rails would replace it, and
    # each subclass's chain, with a new empty one, and the callbacks that a
    # concern's `included` block or a subclass in another file added would be
    # lost. The class body's own callbacks are added again and pair with the
    # old copies through {RepeatedCallbacks}. A name that is new to the class
    # reaches Rails with the options. A skipped call drops the options too, so
    # a mutant in a def that calls `define_callbacks` would never reach Rails:
    # discovery marks such a def `unplaceable` under reload
    # ({Subject#calls_define_callbacks}).
    module CallbackRedefinition
      # @param names [Array<Symbol, String, Hash>] the chain names, then
      #   optional options.
      # @return [void]
      def define_callbacks(*names)
        return super unless ReloadGuards.loading?

        options = names.last.is_a?(Hash) ? names.pop : {}
        fresh = names.reject { |name| ReloadGuards.chain_existed?(self, name) }
        super(*fresh, options) unless fresh.empty?
      end
    end

    # The superclass a reloaded class statement reopens with (#492).
    #
    # `class X < Data.define(:a)` builds a new superclass each time Ruby runs
    # it, so a second load raises "superclass mismatch". The reload text wraps
    # such a superclass in a call to this method ({JobPlan.keep_live_superclasses}).
    # When `scope` already has a class `name`, this returns that class's
    # superclass, so the class reopens as the same object: its instances,
    # subclasses and callback chains stay valid. Otherwise it runs the block,
    # as the original text would.
    #
    # @param scope [Module, nil] the module the class statement defines in;
    #   nil at the top level.
    # @param name [Symbol] the class name.
    # @yieldreturn [Class] the superclass the original text builds.
    # @return [Class]
    def self.kept_superclass(scope, name)
      scope ||= Object
      if scope.const_defined?(name, false)
        klass = scope.const_get(name, false)
        return klass.superclass if klass.is_a?(Class)
      end
      yield
    end

    # The value a reloaded constant assignment keeps (#503, #528).
    #
    # `Point = Struct.new(:x)` builds a new class each time Ruby runs it, so a
    # class statement in the same file that inherits from `Point` raised
    # "superclass mismatch" on a second load, and a subclass or an instance in
    # another file kept the old class. The reload text wraps such a value in a
    # call to this method ({JobPlan.keep_live_superclasses}). When `scope`
    # already has a class or module `name` (`Module.new` builds a module,
    # #575), this returns it, so every class, subclass, includer and instance
    # keeps pointing at one object. Otherwise it runs the block, as the
    # original text would.
    #
    # @param scope [Module, nil] the module the constant is assigned in; nil
    #   at the top level.
    # @param name [Symbol] the constant name.
    # @yieldreturn [Object] the value the original text builds.
    # @return [Object]
    def self.kept_constant(scope, name)
      scope ||= Object
      if scope.const_defined?(name, false)
        value = scope.const_get(name, false)
        return value if value.is_a?(Module)
      end
      yield
    end

    # The class a reloaded builder constant keeps, with its builder block run
    # again on it (#528).
    #
    # The reload text turns `Point = Struct.new(:x) do ... end` into a call to
    # this method when the block is safe to run again
    # ({Project.rerunnable_block?}): `builder` is the builder call, and the
    # block stays where it was, so line numbers do not move. It takes the class
    # from {kept_constant}, runs the block on it with `class_exec`, and returns
    # it, so the mutated methods land on the class that other files hold.
    # `Struct.new`, `Data.define`, `Class.new` and `Module.new` also run their
    # block on the new class or module after they build it, so with no live
    # one this gives what the original text gives.
    #
    # Another file can change the live class (`class Point` with
    # `alias_method :raw_y, :y` and a new `def y`). A second run of the block
    # undoes that change, and a test that expects it would fail for every
    # mutant, a false kill (#585). So when the run replaces a method from
    # another file or an alias, or adds back a method another file removed
    # ({lost_changes}), in the class, a class or module statement in the
    # block, or the singleton class of either, this raises, and the mutant scores
    # `error`. A visibility the run changed is checked once the whole file
    # has loaded ({check_reruns!}), because a later line of the same file may
    # set it again (`class Point; private :y; end`).
    #
    # @param scope [Module, nil] the module the constant is assigned in; nil
    #   at the top level.
    # @param name [Symbol] the constant name.
    # @param builder [Proc] builds the class, as the original text would.
    # @yield the builder block, run on the class.
    # @raise [RuntimeError] naming each lost change.
    # @return [Module] the class, or the module of a `Module.new` (#575).
    def self.reopened_constant(scope, name, builder, &body)
      owner = scope || Object
      live = owner.const_get(name, false) if owner.const_defined?(name, false)
      klass = kept_constant(scope, name, &builder)
      # A new class has no method from another file; outside a load there is no source file to compare.
      return klass.tap { |k| k.class_exec(&body) } unless loading? && klass.equal?(live)

      before = [klass, klass.singleton_class].to_h { |mod| [mod, method_states(mod)] }
      # The first load ran this block, so each class statement in it opens a
      # module that exists. A file that the block autoloads is not traced.
      # `class << X` fires no event, so each module's singleton class is noted with it.
      opened = TracePoint.new(:class) do |trace|
        next unless trace.path && @load_files.include?(RepeatedCallbacks.real_path(trace.path))

        [trace.self, trace.self.singleton_class].each { |mod| before[mod] ||= method_states(mod) }
      end
      opened.enable { klass.class_exec(&body) }
      lost = []
      before.each do |mod, states|
        after = method_states(mod)
        lost.concat(lost_changes(mod, states, after))
        states.each do |method, (_, _, visibility)|
          @rerun_checks&.push([name, mod, method, visibility]) if after[method] && after[method][2] != visibility
        end
      end
      raise_lost(name, lost) unless lost.empty?
      klass
    end

    # Raises when a builder block that ran again during this load changed a
    # visibility that the rest of the file did not set back ({reopened_constant}),
    # now that the whole mutant file has loaded. Another file set it (#585).
    #
    # @raise [RuntimeError] naming each lost visibility, so the mutant scores `error`.
    # @return [void]
    def self.check_reruns!
      lost = @rerun_checks.to_a.select { |_, mod, method, visibility| (now = method_states(mod)[method]) && now[2] != visibility }
      return if lost.empty?

      raise_lost(lost.first.first, lost.map { |_, mod, method, visibility| "#{mod.inspect}##{method} (#{visibility})" })
    end

    # The way out that {.raise_lost} and {.raise_built} give. A Minitest daemon
    # turns redefine back into reload. It does not list what `--test-command`
    # refuses, because that list goes stale: the run names each refused flag.
    RELOAD_ADVICE = "Run this file with --no-daemon --strategy redefine, or with a --test-command " \
                    "that boots the app itself (the run names a flag it refuses; a .mutineer.yml " \
                    "key of the same name can also set it)."

    # @param name [Symbol] the kept constant.
    # @param lost [Array<String>] each lost change.
    # @raise [RuntimeError] always, so the mutant scores `error`.
    # @return [void]
    def self.raise_lost(name, lost)
      raise "[mutineer] reloading #{name} ran its block again over a change another file made: " \
            "#{lost.join(", ")}. That change would be lost, so this mutant cannot run under --strategy reload " \
            "(#585). #{RELOAD_ADVICE}"
    end

    # Whether `name` resolves to an autoload that has not run. The first of
    # `scopes` that has `name` decides, so a nearer constant shadows an outer
    # autoload. The #655 guard reads the constant only when this is false,
    # because a read runs the autoload, and a test may expect it to run
    # later (#714).
    #
    # @param scopes [Array<Object>] the modules the constant name may resolve
    #   in, nearest first; a value that is not a module is skipped.
    # @param name [Symbol]
    # @return [Boolean]
    def self.autoload_pending?(scopes, name)
      scopes = scopes.grep(Module)
      owner = scopes.find { |scope| scope.const_defined?(name, false) }
      owner ? !owner.autoload?(name, false).nil? : scopes.any? { |scope| scope.autoload?(name) }
    end

    # Raised by the guard that {JobPlan.reload_code} (reload) and
    # {JobPlan.guard_built_constant} (full_reload) put before a stored
    # lambda when the mutant is in the value of a constant `||=` inside it,
    # and the constant is already set to a truthy value or has an autoload
    # that has not run ({autoload_pending?}) (#655, #714). The
    # `||=` would not build the mutated class, so the mutant scores `error`
    # instead of a false survivor.
    #
    # @param name [String] the constant the `||=` writes, as written.
    # @param store [String] the constant that holds the lambda, as written.
    # @raise [RuntimeError] always.
    # @return [void]
    def self.raise_built(name, store)
      # The way out comes first: {ChildCause::LIMIT} cuts the end.
      raise "[mutineer] #{name} is already set, or has an autoload that has not run. #{RELOAD_ADVICE} " \
            "Most often other code called the lambda in #{store} first. The lambda does not build it again, " \
            "so this mutant cannot run under --strategy reload or full_reload (#655)."
    end

    # Each method of `mod` itself, by name: the real path of the file that
    # defines its code (nil for a method with no Ruby source, such as a
    # `Struct` member), its original name, which differs for an alias, and its
    # visibility.
    #
    # @param mod [Module]
    # @return [Hash{Symbol => Array(String, Symbol, Symbol)}]
    def self.method_states(mod)
      { public: mod.public_instance_methods(false), protected: mod.protected_instance_methods(false),
        private: mod.private_instance_methods(false) }.each_with_object({}) do |(visibility, names), states|
        names.each do |method|
          code = mod.instance_method(method)
          file = code.source_location&.first
          states[method] = [file && RepeatedCallbacks.real_path(file), code.original_name, visibility]
        end
      end
    end

    # The changes from another file that a second run of a builder block
    # undid on `mod` (#585). The block's own defs come from the source or
    # the mutant file and keep their names, and a mutant adds no method. So a
    # replaced method whose file is another file's or that was an alias, and
    # a method the run added again (another file removed it), each count.
    #
    # @param mod [Module]
    # @param before [Hash] {method_states} before the run.
    # @param after [Hash] {method_states} after the run.
    # @return [Array<String>] one description for each lost change.
    def self.lost_changes(mod, before, after)
      changed = before.filter_map do |method, (file, original, _)|
        now = after[method]
        next if now.nil? || now[0..1] == [file, original]

        if original != method
          "#{mod.inspect}##{method} (alias of #{original})"
        elsif foreign_file?(file)
          "#{mod.inspect}##{method} (#{file})"
        end
      end
      changed + (after.keys - before.keys).map { |method| "#{mod.inspect}##{method} (removed)" }
    end

    # Whether a method's file is neither the source file nor the mutant file
    # of the current load. A nil file (no Ruby source) is not foreign.
    #
    # @param file [String, nil] a real path from {method_states}.
    # @return [Boolean]
    def self.foreign_file?(file)
      !file.nil? && !@load_files.to_a.include?(file)
    end

    # Writes one mark to the placement record of a mutant (#712): "l" when the
    # reload text loads, "d" when its mutated `def` runs, in the load or in a
    # test ({JobPlan.def_probe}). A process writes a
    # repeated mark once.
    #
    # It uses `IO` and keeps no file open, so a test that replaces `File` or
    # counts open files sees no difference.
    #
    # When a mark cannot be written, the record goes away: a missing record is
    # no evidence, and an "l" alone would say that the `def` never ran. In a
    # Ractor other than the main one, setting the state raises after the
    # write, so the record goes away there too, and the verdict stays.
    #
    # Ignores every error, also an RSpec mock error (an `Exception`): the call
    # is in the app's file, and an error here would look like a kill. A signal
    # or an `exit` is not an error of the write, so it is raised again.
    #
    # @param path [String] the file of the placement record.
    # @param mark [String] "l" or "d".
    # @return [void]
    def self.mark_placement(path, mark)
      key = "#{mark}#{path}".freeze
      return if @placement == key

      ::IO.open(::IO.sysopen(path, ::IO::WRONLY | ::IO::APPEND)) { |io| io.syswrite(mark) }
      @placement = key
    rescue ::Exception => e # rubocop:disable Lint/RescueException
      begin
        ::File.unlink(path)
      rescue ::Exception # rubocop:disable Lint/RescueException
        nil
      end
      raise e if e.is_a?(::SignalException) || e.is_a?(::SystemExit)
    end

    # True while a mutant file loads.
    #
    # @return [Boolean]
    def self.loading?
      @loading == true
    end

    # Loads the original file if the app autoloads it, then runs the block that
    # loads the mutant with the guards on. After the block, removes the
    # original's copy of each callback and validator the load added again.
    #
    # @param source_file [String] the file the mutant replaces.
    # @param mutant_path [String, nil] the file the block loads.
    # @yield the mutant's load.
    # @return [Object] what the block returns.
    def self.during_load(source_file, mutant_path = nil)
      load_original(source_file)
      install!
      before = RepeatedCallbacks.snapshot
      sizes = callback_growth_log && growth_check { RepeatedCallbacks.sizes(before) }
      @enums_before_load = {}
      @chains_before_load = {}
      @callbacks_before_load = before
      @load_files = [source_file, mutant_path].compact.map { |path| RepeatedCallbacks.real_path(path) }
      @rerun_checks = []
      @loading = true
      result = yield
      check_reruns!
      RepeatedCallbacks.remove(before, [source_file, mutant_path].compact)
      growth_check { log_callback_growth(RepeatedCallbacks.grown_classes(sizes), source_file) } if sizes
      result
    ensure
      @loading = false
      @callbacks_before_load = nil
      @load_files = nil
      @rerun_checks = nil
    end

    # Runs one step of the callback-growth check (#479). The check only
    # reports, so an error in it must not fail the load or change the
    # verdict. It prints one line on stderr instead, so the check is not lost
    # without a word.
    #
    # @yield the step.
    # @return [Object, nil] what the step returns, or nil when it raised.
    def self.growth_check
      yield
    rescue StandardError => e
      warn "[mutineer] could not check callback counts after the reload: #{e.class}: #{e.message}"
      nil
    end

    class << self
      # The file each mutant load appends to, one `class name<TAB>source
      # file` line for each class whose own callback count grew (#479).
      # {Runner.execute} sets it in the parent for a reload run, so each
      # forked child has it. The daemon child gets it from the payload. Nil
      # turns the check off.
      #
      # @return [String, nil]
      attr_accessor :callback_growth_log
    end

    # Appends one line for each class to {callback_growth_log}. The name
    # comes from `Module#name` itself, so a class that defines its own `name`
    # cannot change it. A write that fails does not fail the load or change
    # the verdict. It prints one line on stderr instead.
    #
    # @param classes [Array<Class>] from {RepeatedCallbacks.grown_classes}.
    # @param source_file [String] the file the mutant replaces.
    # @return [void]
    def self.log_callback_growth(classes, source_file)
      return if classes.empty?

      # Dumped, so a newline or tab in the name or the path stays in its field.
      lines = classes.map do |klass|
        "#{(MODULE_NAME.bind_call(klass) || MODULE_TO_S.bind_call(klass)).dump}\t#{source_file.to_s.dump}\n"
      end
      File.write(callback_growth_log, lines.join, mode: "a")
    rescue SystemCallError => e
      warn "[mutineer] could not write the callback-growth log: #{e.message}"
    end

    # `Module#name`, unbound, for a class that defines its own `name`.
    MODULE_NAME = Module.instance_method(:name)

    # `Module#to_s`, unbound, the label of a class with no name.
    MODULE_TO_S = Module.instance_method(:to_s)

    # Puts back one copy of each callback and validator that a second run of a
    # class body added again (#390).
    #
    # Each class body the load runs again appends its block callbacks, lambda
    # callbacks and validators a second time. Rails drops the old copy only of
    # a callback that names a method, and appends the new one at the end. For
    # each class whose chains the load changed, {.replacements} pairs each
    # entry the load added to the class's own chain with the class's own entry
    # from before the load that it repeats. {.restore} then puts each new entry
    # where its old entry was and drops the old one, in every changed chain and
    # in `_validators`. So each macro runs once, in its original order.
    #
    # An included concern adds its entries to the class, and the reload does
    # not run its block again, so it adds no new copy of them. Its entries can
    # look like the class body's own, so entries pair first with old entries
    # that are the same ({.same?}): a validator with equivalent options, a
    # lambda that captured equivalent values, a block from the same place in
    # the code. They pair only when there are as many old ones as new ones
    # ({.exact_pairs}). An entry left over pairs by {.key}. The key is the
    # callback kind, the filter, and its `if:` / `unless:` conditions. A
    # `&:name` proc's filter is that symbol. A block's filter is its place
    # and its code, not a value it captured. A validator's filter is its
    # class, its attributes and its option names, not values a method the
    # mutant changed can return. A concern entry that differs on any of
    # those is not a candidate, so the class body's repeat can pair. One
    # that is the same on all of them still shares the key, and the pair is
    # kept only when the counts match, so a guess cannot drop the concern's
    # entry. Otherwise both copies stay (#413). Full reload (#389) builds
    # the class once, which is what can separate those identical entries.
    # Redefine does not run the class body again, so it never adds the copy.
    #
    # ActiveSupport gives a class a new chain object each time a callback is
    # added or skipped, so a class whose chain objects all stay the same was
    # not changed by the load and is skipped.
    module RepeatedCallbacks
      # Every loaded class with ActiveSupport callbacks, with its chain objects.
      #
      # @return [Hash{Class => Hash{Symbol => Object}}] empty without ActiveSupport.
      def self.snapshot
        return {} unless ReloadGuards.callbacks_loaded?

        # Asks the module: a class can define its own `<` (`extend Comparable`).
        classes = ObjectSpace.each_object(Class).select { |klass| ::ActiveSupport::Callbacks > klass }
        classes.to_h { |klass| [klass, klass.__callbacks.dup] }
      end

      # Each class's own entries in each chain, counted before the load: the
      # entries that are not the same objects as its parent's. A later restore
      # can change a chain object in place, so they are counted while they are
      # still the old ones.
      #
      # @param before [Hash{Class => Hash{Symbol => Object}}] a {.snapshot}.
      # @return [Hash{Class => Hash{Symbol => Integer}}]
      def self.sizes(before)
        before.to_h do |klass, chains|
          parent = before.fetch(klass.superclass, {})
          [klass, chains.to_h { |name, chain| [name, own_count(chain.to_a, parent[name].to_a)] }]
        end
      end

      # The classes that have more own entries in a chain after the load than
      # before, after {.remove} kept one copy of each entry it could pair
      # (#479). An entry a subclass shares with its parent is the parent's, so
      # a subclass that only inherited the growth is left out, and one that
      # skipped the parent's entry still shows its own. A class that did not
      # exist before the load is left out. The full fix is the full-reload
      # strategy (#389): use `--strategy full_reload`.
      #
      # @param sizes [Hash{Class => Hash{Symbol => Integer}}] from {.sizes}.
      # @return [Array<Class>]
      def self.grown_classes(sizes)
        sizes.keys.select do |klass|
          parent = klass.superclass
          parent_now = parent.respond_to?(:__callbacks) ? parent.__callbacks : {}
          klass.__callbacks.any? do |name, chain|
            own_count(chain.to_a, parent_now[name].to_a) > sizes[klass].fetch(name, 0)
          end
        end
      end

      # @param entries [Array] a class's chain entries.
      # @param parent_entries [Array] its parent's entries in the same chain.
      # @return [Integer] the entries that are not the same object as one of the parent's.
      def self.own_count(entries, parent_entries)
        shared = identity_set(parent_entries)
        entries.count { |entry| !shared.include?(entry) }
      end

      # Keeps one copy of each entry the load added again.
      #
      # @param before [Hash] the {.snapshot} from before the load.
      # @param files [Array<String>] the source file and the mutant file. A
      #   block from either one counts as a block from the same file.
      # @return [void]
      def self.remove(before, files)
        changed = before.keys.reject { |klass| same_chains?(klass.__callbacks, before[klass]) }
        return if changed.empty?

        reloaded = files.map { |file| real_path(file) }
        # Each class's entries before the load, copied only for the classes asked.
        old = Hash.new { |copies, klass| copies[klass] = before.fetch(klass, {}).transform_values(&:to_a) }
        by_chain = {}
        changed.each do |klass|
          replacements(klass, old, reloaded).each do |name, pairs|
            by_chain[[klass, name]] = pairs
          end
        end
        restore(changed, old, by_chain) unless by_chain.empty?
      end

      # @param now [Hash{Symbol => Object}] a class's chains after the load.
      # @param before [Hash{Symbol => Object}] its chains before the load.
      # @return [Boolean] true when every chain is the same object as before.
      def self.same_chains?(now, before)
        now.size == before.size && now.all? { |name, chain| before[name].equal?(chain) }
      end

      # Pairs each entry the load added to `klass`'s own chains with the old
      # entry it repeats: first with old entries that are the same
      # ({.exact_pairs}), then by key. A mutant can change a block's body, so
      # the code no longer matches. Leftovers that share a place and have
      # equal counts pair without the code ({.by_key} with `code: false`).
      # A concern that shares only that place still makes the counts differ.
      # Last, a callback that names a method pairs with the one it displaced
      # ({.displaced_pairs}), even when its conditions changed.
      #
      # @param klass [Class] a class whose chains the load changed.
      # @param old [Hash{Class => Hash{Symbol => Array}}] each class's entries before the load.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @return [Hash{Symbol => Array<Array(Object, Object)>}] for each chain
      #   name, each old entry and the new entry that replaces it.
      def self.replacements(klass, old, reloaded)
        parent = klass.superclass
        parent_now = parent.respond_to?(:__callbacks) ? parent.__callbacks : {}
        parent_old = old[parent]
        pairs = {}
        klass.__callbacks.each do |name, chain|
          before = old[klass].fetch(name, [])
          added = without(without(chain.to_a, before), parent_now[name].to_a)
          next if added.empty?

          pool = without(before, parent_old.fetch(name, []))
          exact = exact_pairs(added, pool, reloaded)
          rest = without(added, exact.map(&:last))
          keyed = by_key(rest, pool, reloaded)
          loose = by_key(without(rest, keyed.map(&:last)), without(pool, keyed.map(&:first)), reloaded, code: false)
          matched = exact + keyed + loose
          matched += displaced_pairs(without(added, matched.map(&:last)), without(pool, matched.map(&:first)), chain.to_a)
          pairs[name] = matched unless matched.empty?
        end
        pairs
      end

      # Pairs a new callback that names a method with the old one it
      # displaced. Rails keeps one callback per method name and kind in a
      # chain, whatever its `if:` and `unless:`, so the old one is gone from
      # the chain. A reload that changes a condition makes the {.key}
      # differ (#413), but the pair is still certain. {.restored} needs it to
      # rebuild a subclass skip from the reloaded callback (#440).
      #
      # @param added [Array] new entries nothing else paired.
      # @param pool [Array] old entries nothing else paired.
      # @param now [Array] the chain's entries after the load.
      # @return [Array<Array(Object, Object)>] each old entry and the new entry that replaces it.
      def self.displaced_pairs(added, pool, now)
        present = identity_set(now)
        gone = pool.reject { |entry| present.include?(entry) }
        added.filter_map do |new_entry|
          olds = gone.select { |entry| displaced?(entry, new_entry) }
          [olds.first, new_entry] if olds.size == 1
        end
      end

      # Pairs new entries with the old entries that are the same ({.same?}),
      # in order, but only when there are as many old ones as new ones. The
      # class body can add a callback once only (`@done ||= ...`), or a
      # concern can hold a look-alike, so a different count keeps both
      # copies, as before #390. Removes the paired old entries from `pool`.
      #
      # @param added [Array] the entries the load added.
      # @param pool [Array] the old entries that could be repeated.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @return [Array<Array(Object, Object)>] each old entry and the new entry that replaces it.
      def self.exact_pairs(added, pool, reloaded)
        seen = {}
        rest = added
        pairs = []
        until rest.empty?
          first = rest.first
          group, rest = rest.partition { |entry| same?(entry, first, reloaded, seen) }
          olds = pool.select { |entry| same?(entry, first, reloaded, seen) }
          next unless olds.size == group.size

          pool.replace(without(pool, olds))
          pairs.concat(olds.zip(group))
        end
        pairs
      end

      # Pairs the entries no exact match took, by {.key}, but only for a key
      # with as many old entries left as new ones. More old entries means an
      # included concern added some of them, and a guess could drop the
      # concern's entry. Those keep both copies, as before #390.
      #
      # @param added [Array] new entries with no exact match.
      # @param pool [Array] old entries no exact match took.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param code [Boolean] when false, a block's compiled body is left out
      #   of the key, so a mutant of that body still pairs.
      # @return [Array<Array(Object, Object)>] each old entry and the new entry that replaces it.
      def self.by_key(added, pool, reloaded, code: true)
        old_by_key = pool.group_by { |entry| key(entry, reloaded, code: code) }
        added.group_by { |entry| key(entry, reloaded, code: code) }.flat_map do |k, new_entries|
          old_entries = old_by_key.fetch(k, [])
          old_entries.size == new_entries.size ? old_entries.zip(new_entries) : []
        end
      end

      # Rebuilds each changed chain in its order from before the load, with
      # each old entry swapped for its new entry, and entries the load added
      # unpaired at the end. Swaps each validator in `_validators` the same way.
      #
      # @param changed [Array<Class>] the classes whose chains the load changed.
      # @param old [Hash{Class => Hash{Symbol => Array}}] each class's entries before the load.
      # @param by_chain [Hash{Array(Class, Symbol) => Array<Array(Object, Object)>}]
      #   each class and chain name, with the old and new entries paired there.
      # @return [void]
      def self.restore(changed, old, by_chain)
        seen = {}.compare_by_identity
        changed.each do |klass|
          klass.__callbacks.each do |name, chain|
            next if seen[chain]

            seen[chain] = true
            now = chain.to_a
            order = reorder(old[klass].fetch(name, []), now, swap_for(klass, name, by_chain))
            next if order.size == now.size && order.zip(now).all? { |a, b| a.equal?(b) }

            chain.clear
            chain.append(*order)
          end
        end
        # A validator is the filter of its `validate` callback. The same
        # validator object can sit on a subclass, so every pair counts here.
        validators = {}.compare_by_identity
        by_chain.each_value do |pairs|
          pairs.each { |old_entry, new_entry| validators[old_entry.filter] = new_entry.filter }
        end
        lists = changed.select { |klass| klass.respond_to?(:_validators) }.flat_map { |klass| klass._validators.values }
        lists.uniq(&:object_id).each do |list|
          list.map! { |validator| validators.fetch(validator, validator) }
          list.uniq!(&:object_id)
        end
      end

      # A paired new entry whose old entry this chain did not have came from an
      # ancestor's class body, for this same chain name. Rails appends a
      # parent's callback to every loaded subclass, so it also reached a
      # subclass that skipped it (#414). Such an entry is dropped. A
      # replacement on another chain name, or on a class that is not an
      # ancestor, is not such an entry: that chain keeps it. When Rails
      # dropped the subclass's own copy as a duplicate, such as the
      # conditional copy that a `skip_callback ... if:` leaves, that copy
      # comes back. A copy that still holds its ancestor's conditions from
      # before this load is rebuilt from the reloaded callback, so a mutant
      # of those conditions reaches the subclass (#440). Reload and the
      # daemon run this path. Redefine does not re-run the class body.
      #
      # @param old [Array] the chain's entries before the load.
      # @param now [Array] its entries after the load.
      # @param swap [Hash{Object => Object}] each old entry to its new entry.
      # @return [Array] `old` with each new entry swapped in, then the other new entries.
      def self.reorder(old, now, swap)
        present = identity_set(now)
        paired = identity_set(swap.values)
        kept = identity_set(old.filter_map { |entry| swap[entry] })
        stray = now.select { |entry| paired.include?(entry) && !kept.include?(entry) }
        order = old.filter_map do |entry|
          new_entry = swap[entry]
          next new_entry if new_entry && present.include?(new_entry)
          next entry if present.include?(entry)

          other = merge_stray(entry, stray, swap)
          if other
            restored(entry, other, swap)
          elsif stray.any? { |candidate| displaced?(entry, candidate) }
            entry
          end
        end
        order + without(now, order).reject { |entry| swap.key?(entry) || paired.include?(entry) }
      end

      # The callback to put back when Rails dropped `entry` as a duplicate of
      # `stray`. `skip_callback` with `if:` or `unless:` builds `entry` by
      # copying the parent's condition objects and appending the subclass's
      # own. Putting that object back would keep the parent's conditions from
      # before the reload (#440). When those objects are still the parent's
      # previous ones, this rebuilds `entry` from `stray` through
      # `merge_conditional_options`, the same merge `skip_callback` uses: a
      # subclass `if:` is stored on `unless`, and a subclass `unless:` on
      # `if`. A copy that does not hold those objects is the subclass's own
      # callback and stays. A parent that had no conditions has no objects to
      # match, so its copy stays too (#414): a subclass callback of the same
      # name is not rewritten. A list of only symbols, or other interned
      # objects, is not evidence either. An independent callback can name the
      # same symbol. A copied Proc is evidence, and that Proc is carried.
      # The old copy also stays when `stray` still has those same condition
      # objects.
      #
      # @param entry [Object] the subclass callback Rails dropped.
      # @param stray [Object] the ancestor callback appended in its place.
      # @param swap [Hash{Object => Object}] each old entry to its new entry.
      # @return [Object] `entry`, or the rebuilt callback.
      def self.restored(entry, stray, swap)
        parent = merge_source(entry, stray, swap)
        return entry unless parent
        return entry if same_conditions?(stray, parent)
        return entry unless stray.respond_to?(:merge_conditional_options)

        extra_if, extra_unless = extra_conditions(entry, parent)
        stray.merge_conditional_options(
          chain_view(stray), if_option: extra_unless, unless_option: extra_if
        )
      end

      # The nearest old callback that `swap` maps to `stray` and that {restored}
      # can show `entry` was merged from. Ancestors are inserted furthest
      # first, so the last match is the nearest class that reloaded `stray`.
      #
      # @param entry [Object] the subclass callback Rails dropped.
      # @param stray [Object] the ancestor callback appended in its place.
      # @param swap [Hash{Object => Object}] each old entry to its new entry.
      # @return [Object, nil] that old callback, or nil when `entry` is not its merge.
      def self.merge_source(entry, stray, swap)
        found = nil
        swap.each do |old_entry, new_entry|
          found = old_entry if new_entry.equal?(stray) && merged_from?(entry, old_entry)
        end
        found
      end

      # The reloaded callback `entry` was merged from, when several ancestors
      # appended a callback of the same name. The first of those is not always
      # the one. {displaced?} only compares the method name and the kind.
      #
      # @param entry [Object] the subclass callback Rails dropped.
      # @param stray [Array] new callbacks this chain did not have.
      # @param swap [Hash{Object => Object}] each old entry to its new entry.
      # @return [Object, nil] the stray to rebuild from, or nil.
      def self.merge_stray(entry, stray, swap)
        stray.find { |candidate| displaced?(entry, candidate) && merge_source(entry, candidate, swap) }
      end

      # @param entry [Object] a callback left by `skip_callback`.
      # @param parent [Object] the ancestor callback it was merged from.
      # @return [Boolean] true when `entry`'s conditions still start with
      #   `parent`'s condition objects, and one of those objects is not
      #   interned. `skip_callback` copies those objects. A parent with no
      #   conditions matches every copy, so that is not evidence. A symbol is
      #   the same object wherever it is written, so it is not evidence
      #   either. A symbol-only parent condition stays on the old copy.
      #   No issue tracks that limit yet.
      def self.merged_from?(entry, parent)
        entry_if, entry_unless = conditions(entry)
        parent_if, parent_unless = conditions(parent)
        return false if parent_if.empty? && parent_unless.empty?
        return false unless prefix?(entry_if, parent_if) && prefix?(entry_unless, parent_unless)

        (parent_if + parent_unless).any? { |item| !interned_condition?(item) }
      end

      # @param object [Object] one `if:` or `unless:` condition.
      # @return [Boolean] true for nil, true, false, a Symbol, or an Integer.
      #   Those are the same object wherever they are written. A Proc is not.
      def self.interned_condition?(object)
        object.nil? || same_object?(object, true) || same_object?(object, false) ||
          object.is_a?(Symbol) || object.is_a?(Integer)
      rescue StandardError
        false
      end

      # @param left [Object] a callback.
      # @param right [Object] another callback.
      # @return [Boolean] true when both condition lists hold the same objects,
      #   in order.
      def self.same_conditions?(left, right)
        left_if, left_unless = conditions(left)
        right_if, right_unless = conditions(right)
        same_list?(left_if, right_if) && same_list?(left_unless, right_unless)
      end

      # The conditions `skip_callback` appended after `parent`'s. {merged_from?}
      # has already required `parent`'s conditions to be a prefix.
      #
      # @param entry [Object] the merged subclass callback.
      # @param parent [Object] the ancestor callback it was merged from.
      # @return [Array(Array, Array)] the extra `if` conditions and the extra
      #   `unless` conditions.
      def self.extra_conditions(entry, parent)
        entry_if, entry_unless = conditions(entry)
        parent_if, parent_unless = conditions(parent)
        [entry_if.drop(parent_if.size), entry_unless.drop(parent_unless.size)]
      end

      # The `name` and `config` `ActiveSupport::Callbacks::Callback.build` reads
      # off a chain. {chain_view} builds one from a callback.
      ChainView = Struct.new(:name, :config)

      # @param callback [Object] an ActiveSupport callback.
      # @return [ChainView] that callback's chain name and config.
      def self.chain_view(callback)
        ChainView.new(callback.name, callback.chain_config)
      end

      # @param list [Array]
      # @param parent [Array]
      # @return [Boolean] true when `list` and `parent` are the same objects, in order.
      def self.same_list?(list, parent)
        list.size == parent.size && prefix?(list, parent)
      end

      # @param list [Array]
      # @param parent [Array] the objects `list` must start with.
      # @return [Boolean] true when each of `parent` is that object of `list`.
      #   A shorter `list` does not start with `parent`.
      def self.prefix?(list, parent)
        parent.each_with_index.all? { |item, index| same_object?(list[index], item) }
      end

      # `BasicObject#equal?`, so a proxy condition cannot answer for its target.
      # A condition that cannot be compared does not count as the parent's.
      #
      # @param left [Object]
      # @param right [Object]
      # @return [Boolean]
      def self.same_object?(left, right)
        SAME_OBJECT.bind_call(left, right)
      rescue StandardError
        false
      end

      # Pairs for `name` on `klass` and on each of its ancestors. Rails appends
      # one reloaded callback onto descendants of that class, and only onto
      # this chain name. A pair from any other chain must not drop an entry
      # here.
      #
      # @param klass [Class] the class whose chain is being rebuilt.
      # @param name [Symbol] the chain name, such as `:save`.
      # @param by_chain [Hash{Array(Class, Symbol) => Array<Array(Object, Object)>}]
      #   see {restore}.
      # @return [Hash{Object => Object}] each old entry to its new entry.
      def self.swap_for(klass, name, by_chain)
        swap = {}.compare_by_identity
        owners(klass).each do |owner|
          by_chain[[owner, name]]&.each { |old_entry, new_entry| swap[old_entry] = new_entry }
        end
        swap
      end

      # @param klass [Class]
      # @return [Array<Class>] `klass` and its ancestors, furthest first.
      def self.owners(klass)
        owners = []
        current = klass
        while current.is_a?(Class)
          owners << current
          current = current.superclass
        end
        owners.reverse
      end

      # @param entry [Object] an old ActiveSupport callback.
      # @param other [Object] a new one.
      # @return [Boolean] true when Rails drops `entry` on appending `other`:
      #   both name the same method, with the same kind.
      def self.displaced?(entry, other)
        entry.filter.is_a?(Symbol) && entry.kind == other.kind && entry.filter == other.filter
      end

      # True when two entries come from the same macro call with the same
      # arguments: the same kind, and filters and `if:`/`unless:` conditions
      # that are {.equivalent?}. A concern and the class body can add one
      # callback class under different conditions; those are different entries.
      #
      # @param old_entry [Object] an ActiveSupport callback from before the load.
      # @param new_entry [Object] one the load added.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param seen [Hash] answers already found ({.equivalent?}).
      # @return [Boolean]
      def self.same?(old_entry, new_entry, reloaded, seen = {})
        old_entry.kind == new_entry.kind && equivalent?(old_entry.filter, new_entry.filter, reloaded, 0, seen) &&
          equivalent?(conditions(old_entry), conditions(new_entry), reloaded, 0, seen)
      end

      # @param callback [Object] an ActiveSupport callback.
      # @return [Array] its `if:` and `unless:` conditions, as ActiveSupport
      #   keeps them (empty lists when it keeps none).
      def self.conditions(callback)
        %i[@if @unless].map { |name| callback.instance_variable_get(name) || [] }
      end

      # How deep {.equivalent?} looks into objects before it gives up.
      EQUIVALENT_DEPTH = 6

      # True when two values would make the same callback or validator. Each
      # run of a class body builds new blocks, so a block matches another
      # from the same place in the code ({.block_key}) that captured
      # equivalent values. Hashes and arrays match element by element. A class
      # or module matches only itself. Other objects, such as a validator or a
      # callback object, match when they are equal, or of one class with
      # equivalent instance variables. Past {EQUIVALENT_DEPTH} levels nothing
      # matches, so a deep object pairs only by key ({.by_key}).
      #
      # A pair already being compared, such as a lambda that captures itself
      # (Rails's `belongs_to touch:` lambda does), counts as a match: nothing
      # else in it differs. Each answer is kept in `seen`, so a value many
      # blocks capture is compared once. A value that cannot be compared, such
      # as the proxy `with_options` yields, matches nothing, so both copies stay.
      #
      # @param left [Object]
      # @param right [Object]
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param depth [Integer] levels already compared.
      # @param seen [Hash{Array => Boolean, Symbol}] each pair's answer, or
      #   `:open` while it is being compared, by object id.
      # @return [Boolean]
      def self.equivalent?(left, right, reloaded, depth = 0, seen = {})
        return true if SAME_OBJECT.bind_call(left, right)

        pair = [left.__id__, right.__id__]
        return seen[pair] != false if seen.key?(pair)
        return false if depth > EQUIVALENT_DEPTH || !INSTANCE_OF.bind_call(left, KERNEL_CLASS.bind_call(right))

        seen[pair] = :open
        same = ->(a, b) { equivalent?(a, b, reloaded, depth + 1, seen) }
        seen[pair] = case left
                     when Module then false
                     when Proc then same_block?(left, right, reloaded, same)
                     when Hash then left.keys == right.keys && left.all? { |k, v| same.(v, right[k]) }
                     when Array then left.size == right.size && left.zip(right).all? { |a, b| same.(a, b) }
                     else left == right || same_state?(left, right, same)
                     end
      rescue StandardError
        seen[pair] = false if pair
        false
      end

      # `BasicObject#equal?`, unbound, so a proxy cannot answer for its target.
      SAME_OBJECT = ::BasicObject.instance_method(:equal?)

      # `Kernel#instance_of?`, unbound, for the same reason.
      INSTANCE_OF = ::Kernel.instance_method(:instance_of?)

      # `Kernel#class`, unbound, for the same reason.
      KERNEL_CLASS = ::Kernel.instance_method(:class)

      # @param left [Object]
      # @param right [Object] an object of the same class.
      # @param same [Proc] compares two values one level deeper.
      # @return [Boolean] true when the instance variables both have are
      #   equivalent. One of them can hold a value the other has not cached
      #   yet, such as a Rails reflection's memoized lookups, so the others are
      #   skipped. No shared variables is not a match: a symbol or a number
      #   has none, and those compare by value.
      def self.same_state?(left, right, same)
        names = left.instance_variables & right.instance_variables
        return false if names.empty?

        names.all? { |name| same.(left.instance_variable_get(name), right.instance_variable_get(name)) }
      end

      # @param left [Proc]
      # @param right [Proc]
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param same [Proc] compares two values one level deeper.
      # @return [Boolean] true for blocks from the same place in the code that
      #   captured equivalent values. A `&:name` proc has no source and
      #   captures nothing; it matches another for the same symbol (#413).
      #   `method(:x).to_proc` still matches only through its source and the
      #   receiver it captured.
      def self.same_block?(left, right, reloaded, same)
        left_symbol = symbol_proc_text(left)
        right_symbol = symbol_proc_text(right)
        return left_symbol == right_symbol if left_symbol || right_symbol
        return false unless left.source_location && right.source_location

        block_key(left, reloaded) == block_key(right, reloaded) && same_captures?(left, right, same)
      end

      # @param left [Proc]
      # @param right [Proc] a block from the same place in the code.
      # @param same [Proc] compares two values one level deeper.
      # @return [Boolean] true when both captured equivalent values. The list
      #   itself is not a level, so blocks that capture each other in a loop
      #   reach the pair already being compared before the depth limit.
      def self.same_captures?(left, right, same)
        mine = captured(left)
        theirs = captured(right)
        return false unless mine && theirs && mine.size == theirs.size

        mine.zip(theirs).all? { |a, b| same.(a, b) }
      end

      # The block's receiver and the values it captured, or nil when Ruby
      # cannot show them. The receiver tells apart `method(:x).to_proc` of
      # two objects; a class body's blocks share the class as receiver.
      #
      # @param block [Proc]
      # @return [Array, nil]
      def self.captured(block)
        scope = block.binding
        [scope.receiver] + scope.local_variables.map { |name| scope.local_variable_get(name) }
      rescue ArgumentError
        nil
      end

      # Where a block sits in the code: the file and Ruby's label for it, such
      # as "block in <class:Parcel>", plus the line for a file the load did
      # not run, plus the block's code ({.block_code}). The source file and
      # the mutant file count as one file, and their lines are left out,
      # because a mutant can move lines. Two blocks that share a label and
      # differ in code are different callbacks (#413). A `&:name` proc is
      # the symbol Ruby prints for it, so `:normalize` does not share a key
      # with `:touch`.
      #
      # @param block [Proc]
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param code [Boolean] when false, the compiled body is left out. A
      #   mutant of that body then shares the key of the block it replaced.
      # @return [Array]
      def self.block_key(block, reloaded, code: true)
        symbol = symbol_proc_text(block)
        return [:symbol, symbol] if symbol

        file, line = block.source_location
        # CRuby only; elsewhere blocks match by file and line alone.
        label = RubyVM::InstructionSequence.of(block)&.label if defined?(::RubyVM::InstructionSequence)
        compiled = block_code(block, reloaded) if code
        reloaded.include?(file && real_path(file)) ? [:reloaded, label, compiled] : [file, line, label, compiled]
      end

      # CRuby prints `Symbol#to_proc` as `#<Proc:0xaddr(&:name) (lambda)>`.
      # The text after `&` is the symbol's own inspect. The cache holds 67
      # of these procs, so a later `&:other` can make the next `&:name` a
      # new object; the text still matches (#413).
      SYMBOL_PROC = /\A#<Proc:0x[0-9a-fA-F]+\(&(.+)\) \(lambda\)>\z/

      # @param block [Proc]
      # @return [String, nil] the symbol text, such as `":normalize"`, or nil
      #   when `block` is not a `Symbol#to_proc`.
      def self.symbol_proc_text(block)
        SYMBOL_PROC.match(block.to_s)&.[](1) if block.is_a?(::Proc)
      end

      # Magic `InstructionSequence#to_a` starts with. A different format has
      # no code identity, so the block matches by file and label only.
      ISEQ_FORMAT = "YARVInstructionSequence/SimpleDataFormat"

      # Fields of an instruction sequence that stay the same when the same
      # block is compiled again. Node ids and code locations change on every
      # load, so they are left out.
      ISEQ_MISC_KEYS = %i[arg_size local_size stack_max parser].freeze

      # The block's code, with locations removed, or nil when Ruby cannot
      # show it. A value the block captured is not part of the code, so a
      # new object, a time or a random value still pairs (#413). `__FILE__`
      # is the source path in one load and the mutant path in the other;
      # both become the same placeholder. A `rescue` or `ensure` keeps a
      # nested sequence in the catch table; that sequence is normalized
      # too, or the two copies would not pair.
      #
      # @param block [Proc]
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @return [Array, nil]
      def self.block_code(block, reloaded)
        return unless defined?(::RubyVM::InstructionSequence)

        iseq = ::RubyVM::InstructionSequence.of(block)
        return unless iseq

        data = iseq.to_a
        return unless data.is_a?(Array) && data[0] == ISEQ_FORMAT && data[4].is_a?(Hash)

        file, = block.source_location
        paths = [file, *reloaded].compact.flat_map { |path| [path, real_path(path)] }.uniq
        code_identity(data, paths)
      rescue StandardError
        nil
      end

      # @param data [Array] one `InstructionSequence#to_a` array.
      # @param paths [Array<String>] paths to treat as the reloaded file.
      # @return [Array]
      def self.code_identity(data, paths)
        misc = ISEQ_MISC_KEYS.to_h { |key| [key, data[4][key]] }
        [data[5], misc, data[9], data[10], data[11], strip_code(data[12], paths), strip_code(data[13], paths)]
      end

      # @param node [Object] one node of an instruction sequence.
      # @param paths [Array<String>] paths to treat as the reloaded file.
      # @return [Object] `node` with line numbers and those paths removed.
      #   A bare integer in an instruction list is a line number, including
      #   one in the middle of a `rescue` or `ensure` body. An integer that
      #   is an operand, such as `[:getlocal_WC_0, 3]`, stays.
      def self.strip_code(node, paths)
        case node
        when Array
          if iseq_node?(node)
            code_identity(node, paths)
          elsif instruction_body?(node)
            node.filter_map { |child| strip_code(child, paths) unless child.is_a?(Integer) }
          else
            node.map { |child| strip_code(child, paths) }
          end
        when String
          paths.include?(node) ? :reloaded_path : node
        when Hash
          node.to_h { |key, value| [strip_code(key, paths), strip_code(value, paths)] }
        else
          node
        end
      end

      # A real instruction sequence, not an array a callback happened to
      # build. The magic string alone is not enough: the node also has the
      # misc hash, a label, and a bytecode array. Anything else stays an
      # array, so it cannot blank the block's code identity.
      #
      # @param node [Array]
      # @return [Boolean]
      def self.iseq_node?(node)
        node[0] == ISEQ_FORMAT && node[4].is_a?(Hash) && node[5].is_a?(String) && node[13].is_a?(Array)
      end

      # @param node [Array] one array from an instruction sequence.
      # @return [Boolean] true when `node` is a list of instructions rather
      #   than one instruction's operands.
      def self.instruction_body?(node)
        node.any? { |child| child.is_a?(Symbol) && child.to_s.start_with?("RUBY_EVENT_") }
      end

      # What two entries share when they are copies of one macro call, apart
      # from values a mutant can change. A callback that names a method
      # matches the same name. A block or lambda matches by {.block_key}.
      # A validator matches by class, attributes and option names, not option
      # values. `if:` and `unless:` are part of the key, so the same filter
      # under a different condition is a different callback (#413).
      #
      # @param callback [Object] an ActiveSupport callback.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param code [Boolean] see {block_key}.
      # @return [Array]
      def self.key(callback, reloaded, code: true)
        filter = callback.filter
        filter_key = case filter
                     when Symbol, Module then filter
                     when Proc then block_key(filter, reloaded, code: code)
                     else object_key(filter)
                     end
        [callback.kind, filter_key, condition_key(callback, reloaded, code: code)]
      end

      # @param filter [Object] a callback filter that is not a symbol, module or proc.
      # @return [Array] its class, attributes and option names.
      def self.object_key(filter)
        attributes = filter.attributes if filter.respond_to?(:attributes)
        shape = option_shape(filter.options) if filter.respond_to?(:options)
        [filter.class, attributes, shape]
      end

      # Option names, nested, without the values. A method the mutant changed
      # can return a different value; the names in the class body stay.
      #
      # @param value [Object] a validator's options, or a nested value.
      # @return [Array, nil] nil when `value` is not a Hash.
      def self.option_shape(value)
        return unless value.is_a?(Hash)

        value.keys.sort_by(&:to_s).map { |key| [key, option_shape(value[key])] }
      end

      # @param callback [Object] an ActiveSupport callback.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param code [Boolean] see {block_key}.
      # @return [Array] its `if:` and `unless:` conditions, as keys. A proc
      #   condition uses {.block_key}, so a captured value that changes on
      #   each load does not hide the repeat.
      def self.condition_key(callback, reloaded, code: true)
        conditions(callback).map do |list|
          Array(list).map { |item| condition_item_key(item, reloaded, code: code) }
        end
      end

      # @param item [Object] one `if:` or `unless:` condition.
      # @param reloaded [Array<String>] real paths of the source and mutant files.
      # @param code [Boolean] see {block_key}.
      # @return [Object]
      def self.condition_item_key(item, reloaded, code: true)
        case item
        when Proc then block_key(item, reloaded, code: code)
        when Symbol, Module, Numeric, String, TrueClass, FalseClass, NilClass then item
        else item.class
        end
      end

      # @param list [Array]
      # @param others [Array]
      # @return [Array] the entries of `list` that are not in `others`, by identity.
      def self.without(list, others)
        others = identity_set(others)
        list.reject { |entry| others.include?(entry) }
      end

      # A set that compares by identity. Building it first keeps entries that
      # are equal by value but not the same object.
      #
      # @param list [Array]
      # @return [Set]
      def self.identity_set(list)
        Set.new.compare_by_identity.merge(list)
      end

      # @param file [String]
      # @return [String] the real path, so a symlinked path still matches.
      def self.real_path(file)
        (@real_paths ||= {})[file] ||= begin
          File.realpath(file)
        rescue SystemCallError
          File.expand_path(file)
        end
      end
    end

    # Whether `klass` had the enum before this load. Rails records a new enum
    # after its first conflict check, so the answer is read once, at the first
    # check of each enum, and kept for the rest of the load.
    #
    # @param klass [Class] the model declaring the enum.
    # @param enum_name [Symbol, String] the enum being declared.
    # @return [Boolean]
    def self.enum_existed?(klass, enum_name)
      key = [klass, enum_name.to_s]
      @enums_before_load.fetch(key) { @enums_before_load[key] = klass.defined_enums.key?(key.last) }
    end

    # Whether `klass` itself owns chain `name` before this load: Rails'
    # `define_callbacks` writes `_run_<name>_callbacks` on the calling class.
    # ActiveSupport 8.1 also writes it on a subclass when its inherited chain
    # gets a first callback. Either way the class body is the original text,
    # so a `define_callbacks` it runs during the load also ran in the first
    # load and is a repeat. A subclass that only inherited the chain and added
    # nothing to it does not own the method, so Rails runs. The answer is read
    # once for each class and name in a load and kept, so a chain that is new
    # in this load stays new for a second call. On a Rails that does not write
    # that method, the answer is false and Rails runs as before.
    #
    # @param klass [Class] the class calling `define_callbacks`.
    # @param name [Symbol, String] the chain name.
    # @return [Boolean]
    def self.chain_existed?(klass, name)
      key = [klass, name.to_sym]
      @chains_before_load.fetch(key) do
        @chains_before_load[key] = klass.method_defined?(:"_run_#{key.last}_callbacks", false)
      end
    end

    # The callback kinds `skip_callback` takes before its filters.
    CALLBACK_KINDS = %i[before after around].freeze

    # True when every filter of this skip is a method `klass` has, or a callback
    # of that kind on chain `name` that the superclass still has. The kind is
    # optional and defaults to `:before`, as in Rails. With no filters there is
    # nothing to compare, so false.
    #
    # @param klass [Class] the class calling `skip_callback`.
    # @param name [Symbol] the callback chain, such as `:save`.
    # @param args [Array] the optional kind, then the filters.
    # @return [Boolean]
    def self.repeated_skip?(klass, name, *args)
      kind = CALLBACK_KINDS.include?(args.first) ? args.shift : :before
      return false if args.empty?

      parent = klass.superclass
      chain = parent.respond_to?(:__callbacks) ? parent.__callbacks[name] : nil
      args.all? do |filter|
        (filter.is_a?(Symbol) && (klass.method_defined?(filter) || klass.private_method_defined?(filter))) ||
          chain&.any? { |callback| callback.kind == kind && callback.filter == filter }
      end
    end

    # The kind and filters of a conditional skip, less each filter that the
    # first load already applied (#543), or nil when no filter is left. A
    # filter is dropped when {skipped_before_load?} is true for the class and
    # is not false for any of its descendants. A filter with no such callback
    # in the class stays, so Rails still raises for a wrong name. A class that
    # did not exist before the load, a call with no filter, and a load with no
    # ActiveSupport snapshot give `args` back as it is.
    #
    # @param klass [Class] the class calling `skip_callback`.
    # @param name [Symbol, String] the callback chain, such as `:save`.
    # @param args [Array] the optional kind, then the filters.
    # @return [Array, nil] the kind and the filters left, or nil.
    def self.fresh_conditional_skips(klass, name, args)
      return args unless @callbacks_before_load && @callbacks_before_load[klass]

      kinded = CALLBACK_KINDS.include?(args.first)
      kind = kinded ? args.first : :before
      filters = kinded ? args.drop(1) : args
      targets = klass.respond_to?(:descendants) ? klass.descendants : []
      fresh = filters.reject do |filter|
        skipped_before_load?(klass, name.to_sym, kind, filter) == true &&
          targets.none? { |target| skipped_before_load?(target, name.to_sym, kind, filter) == false }
      end
      return args if fresh.size == filters.size
      return nil if fresh.empty?

      # The kind stays explicit: a first filter named `:after` would be read
      # as the kind if the default `:before` were left implicit.
      [kind, *fresh]
    end

    # Whether `target`'s callback of this kind and filter is the same object
    # as an entry of its chain from before the load: true when it is, false
    # when it is another object (the load added it again), and nil when the
    # target has no such callback.
    #
    # @param target [Class] the class or a descendant.
    # @param name [Symbol] the callback chain.
    # @param kind [Symbol] `:before`, `:after` or `:around`.
    # @param filter [Object] the callback's filter.
    # @return [Boolean, nil]
    def self.skipped_before_load?(target, name, kind, filter)
      chain = target.respond_to?(:__callbacks) ? target.__callbacks[name] : nil
      entry = chain&.find { |callback| callback.kind == kind && callback.filter == filter }
      return nil unless entry

      old = @callbacks_before_load[target] && @callbacks_before_load[target][name]
      !old.nil? && old.any? { |callback| callback.equal?(entry) }
    end

    # Prepends the guards once, onto the Rails modules this process has loaded.
    # A module Rails only set to autoload stays unloaded, so the mutant run
    # sees the same Ruby as the clean run.
    #
    # @return [void]
    def self.install!
      if defined?(::ActiveRecord::Enum) && !::ActiveRecord.autoload?(:Enum)
        prepend_once(::ActiveRecord::Enum, EnumRedeclaration)
      end
      return unless callbacks_loaded?

      prepend_once(::ActiveSupport::Callbacks::ClassMethods, CallbackReskipping)
      prepend_once(::ActiveSupport::Callbacks::ClassMethods, CallbackRedefinition)
    end

    # `defined?` does not load an autoloaded constant, but using it does.
    #
    # @return [Boolean] true when `ActiveSupport::Callbacks` is loaded, not
    #   only set to autoload.
    def self.callbacks_loaded?
      !!defined?(::ActiveSupport::Callbacks) && !::ActiveSupport.autoload?(:Callbacks)
    end

    # @param target [Module] the Rails module.
    # @param guard [Module] the guard to put in front of it.
    # @return [void]
    def self.prepend_once(target, guard)
      target.prepend(guard) unless target.ancestors.include?(guard)
    end

    # Asks each Rails autoloader for the constant `source_file` defines. A
    # loader that does not manage the file raises `Zeitwerk::Error`; the next
    # one is asked. A managed file that does not define the constant Zeitwerk
    # expects raises `Zeitwerk::NameError`, a `NameError`; the mutant load goes
    # on as before. A file already loaded only costs a constant lookup.
    # Autoload roots are real paths, so the loaders get the real path.
    #
    # @param source_file [String] the file the mutant replaces.
    # @return [void]
    def self.load_original(source_file)
      return unless defined?(::Rails) && ::Rails.respond_to?(:autoloaders) && defined?(::Zeitwerk::Error)
      # A library can load railties with no Rails app; `Rails.autoloaders` then raises.
      return unless ::Rails.respond_to?(:application) && ::Rails.application

      ::Rails.autoloaders.each do |loader|
        next unless loader.respond_to?(:load_file)

        begin
          loader.load_file(RepeatedCallbacks.real_path(source_file))
          return
        rescue ::Zeitwerk::Error, ::NameError
          next
        end
      end
    end
  end
end
