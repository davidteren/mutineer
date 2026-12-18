# frozen_string_literal: true

require "prism"
require "set"
require_relative "parser"
require_relative "subject"

module Mutineer
  # Subject discovery: parse each path and walk its AST for method definitions,
  # tracking the enclosing class/module namespace.
  class Project
    # Discovers subjects from source paths.
    #
    # @param paths [Array<String>] source file paths.
    # @param only [String, nil] optional qualified-name filter.
    # @return [Array<Mutineer::Subject>] discovered subjects.
    def self.discover(paths, only: nil)
      subjects = Array(paths).flat_map do |path|
        result = Parser.parse_file(path)
        visitor = SubjectVisitor.new(path, plain_path_calls(result.value), unkept_constant_names(result.value),
                                     deferred_or_writes(result.value), guard_return_offset(result.value))
        visitor.visit(result.value)
        visitor.promote_module_functions!
        exclude_ambiguous_hook_defs!(visitor.subjects, result.value)
        mark_callback_definers!(visitor.subjects, result.value)
        visitor.subjects
      end
      only ? subjects.select { |s| s.qualified_name == only } : subjects
    end

    # The last names of the constants the file writes more than once, with
    # any kind of write ({CONSTANT_WRITES} or a multiple-assignment target).
    # Reload does not keep such a constant (#528): a kept first write would get
    # the value of the last write, which changes what a line between the two
    # sees. Part of {unkept_constant_names}.
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Set<Symbol>]
    def self.repeated_constant_names(program)
      counts = Hash.new(0)
      nodes = [program]
      while (node = nodes.pop)
        nodes.concat(node.compact_child_nodes)
        next if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

        name = defined_constant_name(node)
        counts[name] += 1 if name
      end
      counts.select { |_name, count| count > 1 }.keys.to_set
    end

    # The last names of the constants reload must not keep (#528): the names
    # the file writes more than once ({repeated_constant_names}), the names it
    # can change again ({reshaped_constant_names}), the names it writes in
    # code that can run again ({rerun_constant_names}, #614), and the names of
    # the builder constants whose constant argument names a constant the file
    # builds again (#575): `Base = make_base; Row = Class.new(Base)` would keep
    # a `Row` whose superclass is the first `Base`. That last part repeats
    # until it finds no new name, so a chain (`A = Class.new(Base)`,
    # `B = Class.new(A)`) is found too. A constant that `const_set` writes
    # gets a new value on each load, so it is not kept ({rebuilt_names}); a
    # `const_set` with a computed name may write any constant, so then no
    # builder constant that reads a constant is kept, other than a core
    # constant outside a class or module body ({rebuilt_constant?}), and none
    # when that `const_set` may write into `Object` ({top_level_set?}). A
    # builder that reload kept before #575 ({literal_builder?}) reads no
    # constant and is still kept, as before. Any other builder is not kept
    # when a computed `const_set` may write its own name
    # ({overwritten_builder_names}). A builder is also not kept when
    # its receiver may name a constant of the file ({shadowed_builder?}), or
    # when it is a `Class.new(Parent)` whose `inherited` hook the file can
    # change ({hooked_subclass?}). Discovery
    # ({SubjectVisitor}), {rebuilt_names} and the reload text
    # ({JobPlan.keep_live_superclasses}) all read this Set from the original
    # text, so a mutant cannot change which constants are kept.
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Set<Symbol>]
    def self.unkept_constant_names(program)
      reshaped = reshaped_constant_names(program)
      unkept = repeated_constant_names(program) | reshaped | rerun_constant_names(program)
      builder_writes = []
      set_names = Set.new
      scoped = Set.new
      opened = Set.new
      reset = Set.new
      named = named_builder_blocks(program)
      nodes = [[program, false, nil, nil, false]]
      while ((node, nested, lexical, receiver, in_class) = nodes.pop)
        nodes.concat(write_children(node, nested).map do |child, inner|
          [child, inner, *named_child_scopes(node, child, lexical, receiver, named), in_class_body?(node, child, in_class)]
        end)
        if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
          # A top-level `class Struct` reopens the core class and shadows nothing.
          opened << node.constant_path.name unless core_constant?(node.constant_path, nested)
          # A body with only defs (or none) resets nothing an `inherited` hook fills.
          # Any other body (a BeginNode for `rescue`) counts, fail closed.
          body = node.body
          reset << node.constant_path.name unless body.nil? || (body.is_a?(Prism::StatementsNode) && body.body.all?(Prism::DefNode))
        end
        if CONSTANT_WRITES.any? { |type| node.is_a?(type) } && builder_call?(node.value)
          builder_writes << [node, nested, in_class]
          # Matched below against the computed targets. A literal builder stays kept, as before #575.
          scoped << [node, write_scope(node, lexical, receiver)] unless literal_builder?(node.value)
        elsif node.is_a?(Prism::CallNode) && sent_name(node) == :const_set
          name = set_constant_name(node)
          name ? set_names << name : scoped << [nil, set_scope(node, receiver)]
        end
      end
      unkept |= set_names
      unkept |= overwritten_builder_names(scoped)
      defs = rebuilt_names(program, unkept, named).first
      unkept |= builder_writes.filter_map do |write, _, _|
        defined_constant_name(write) if hooked_subclass?(write.value, reset, defs)
      end
      loop do
        rebuilt = rebuilt_names(program, unkept, named).last
        stale = builder_writes.select do |write, nested, in_class|
          # A reshaped name counts for an argument (`FIELDS << :c` changes the fields), not the receiver.
          kept_constant_write?(write, unkept) &&
            (builder_reads?(write.value, rebuilt | reshaped, nested, in_class) || shadowed_builder?(write.value, rebuilt, opened))
        end
        break if stale.empty?

        unkept |= stale.map { |write, _, _| defined_constant_name(write) }
      end
      unkept
    end

    # The names of the builder constants that a `const_set` with a computed
    # name may write again (#575): a kept first write would get the value of
    # that later write. `pairs` holds a `[write, scope]` for each builder
    # write and a `[nil, scope]` for each such `const_set`, where a scope is
    # the last name of the namespace written into, `nil` for `Object` and
    # `:any` for one this check cannot name. Equal last names count as a
    # match, which can only leave out more constants. A write into the new
    # class of a builder block ({NEW_CLASS_SCOPE}) may name any namespace but
    # `Object`, as `X = Class.new do ... end` makes `X` that class, so it
    # matches every scope but `nil`. A write into `Object`
    # may also replace the builder (`Struct`) that any write calls, so it
    # leaves out every builder constant in `pairs`, which holds no
    # {literal_builder?}. The block of a class builder that a constant write
    # holds (`X = Class.new do ... end`) has the scope `X` instead
    # ({named_builder_blocks}), so a write there matches only builders
    # written into `X` (#734).
    #
    # @param pairs [Set<Array(Prism::Node, Symbol), Array(nil, Symbol)>]
    # @return [Array<Symbol>]
    def self.overwritten_builder_names(pairs)
      targets = pairs.filter_map { |write, scope| [scope] if write.nil? }.flatten.to_set
      return [] if targets.empty?

      pairs.filter_map do |write, scope|
        next unless write

        defined_constant_name(write) if targets.include?(:any) || targets.include?(nil) || targets.include?(scope) ||
                                        (targets.include?(NEW_CLASS_SCOPE) && !scope.nil?)
      end
    end
    private_class_method :overwritten_builder_names

    # Whether reload kept this builder before #575: a `Struct.new`,
    # `Data.define` or `Class.new` (never a `Module.new`) whose arguments
    # are all literals. Such a
    # builder stays kept when a computed `const_set` may write its name
    # ({overwritten_builder_names}), as it was before, so this change never
    # builds again a class that a subclass in another file holds (PR #711).
    #
    # @param call [Prism::CallNode] a {builder_call?}.
    # @return [Boolean]
    def self.literal_builder?(call)
      call.receiver.name != :Module && kept_builder?(call, literal_only: true)
    end
    private_class_method :literal_builder?

    # Whether a kept `Class.new(Parent)` would skip a `Parent.inherited`
    # hook that the file can change: the file defines an `inherited` method,
    # or it opens a class named like a constant argument with a body that
    # runs a statement other than a def, which may reset what the hook fills
    # (`@children = []`, #575). Reload keeps the child without calling the
    # hook again, so such a child is not kept.
    #
    # @param call [Prism::Node] the value of a builder constant write.
    # @param opened [Set<Symbol>] the last names of the classes and modules
    #   the file opens with such a body.
    # @param defs [Set<Symbol>] the def names of {rebuilt_names}.
    # @return [Boolean]
    def self.hooked_subclass?(call, opened, defs)
      return false unless call.receiver.name == :Class && call.arguments

      defs.include?(:inherited) || call.arguments.arguments.any? { |argument| constant_reference?(argument) && opened.include?(argument.name) }
    end
    private_class_method :hooked_subclass?

    # The children of `node` with whether each is inside a class or module
    # body ({nested_children}), where the block of an {object_eval?} call and
    # the parameters and body of an {object_eval?} def count as outside: they
    # run with that receiver as `self`. The receiver and the arguments of the
    # call run before, in the outer scope.
    #
    # @param node [Prism::Node]
    # @param nested [Boolean] whether `node` is inside such a body.
    # @return [Array<Array(Prism::Node, Boolean)>]
    def self.write_children(node, nested)
      children = nested_children(node, nested)
      return children unless object_eval?(node)

      children.map { |child, inner| [child, eval_part?(node, child) ? false : inner] }
    end
    private_class_method :write_children

    # Whether `child` of an {object_eval?} node runs with its receiver as
    # `self`: the block of the call, or any part of the def but its receiver.
    #
    # @param node [Prism::CallNode, Prism::DefNode]
    # @param child [Prism::Node]
    # @return [Boolean]
    def self.eval_part?(node, child)
      node.is_a?(Prism::DefNode) ? !child.equal?(node.receiver) : child.equal?(node.block)
    end
    private_class_method :eval_part?

    # The namespaces of `child` of `node`, for {overwritten_builder_names}:
    # the lexical one that a `X = v` writes into, and the `self` that a
    # receiverless `const_set` writes into. A class or module body sets both
    # to its last name (`nil` for `Object`); an {object_eval?} part sets
    # `self` to `nil` for `Object` and `:any` for another receiver, a
    # {named_eval?} part sets it to the receiver's last name, and the block
    # of a {builder_call?} sets it to {NEW_CLASS_SCOPE}.
    #
    # @param node [Prism::Node]
    # @param child [Prism::Node]
    # @param lexical [Symbol, nil] the lexical namespace of `node`.
    # @param receiver [Symbol, nil] the `self` namespace of `node`.
    # @return [Array(Symbol, Symbol)]
    def self.child_scopes(node, child, lexical, receiver)
      if (node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)) && !child.equal?(node.constant_path) &&
         !(node.is_a?(Prism::ClassNode) && child.equal?(node.superclass))
        name = object_body?(node) ? nil : node.constant_path.name
        [name, name]
      elsif object_eval?(node) && eval_part?(node, child)
        [lexical, object_path?(node.receiver) ? nil : :any]
      elsif named_eval?(node) && eval_part?(node, child)
        [lexical, node.receiver.name]
      elsif builder_call?(node) && child.equal?(node.block)
        [lexical, NEW_CLASS_SCOPE]
      else
        [lexical, receiver]
      end
    end
    private_class_method :child_scopes

    # The `self` namespace {child_scopes} gives the block of a
    # {builder_call?}: the new class. A class that no constant write names
    # here may get any name later, so {overwritten_builder_names} matches it
    # with any scope but `Object`. For `X = Class.new do ... end`,
    # {named_builder_blocks} names it `X` instead (#734). It is no valid
    # constant name.
    NEW_CLASS_SCOPE = :"#<Class>"

    # The scopes of `child` of `node` ({child_scopes}), but a block of
    # `named` ({named_builder_blocks}) gets its name as its `self` namespace,
    # not {NEW_CLASS_SCOPE} (#734).
    #
    # @param node [Prism::Node]
    # @param child [Prism::Node]
    # @param lexical [Symbol, nil] the lexical namespace of `node`.
    # @param receiver [Symbol, nil] the `self` namespace of `node`.
    # @param named [Hash{Prism::BlockNode => Symbol}] {named_builder_blocks} of the file.
    # @return [Array(Symbol, Symbol)]
    def self.named_child_scopes(node, child, lexical, receiver, named)
      lexical, self_scope = child_scopes(node, child, lexical, receiver)
      [lexical, named.fetch(child, self_scope)]
    end
    private_class_method :named_child_scopes

    # The blocks of the class builders that a constant write holds
    # (`X = Class.new do ... end`, also `Struct.new` and `Data.define`), by
    # identity, each with the name `X` (#734): a `const_set` there writes
    # into `X`. Only a write that is a statement whose value nothing reads
    # counts ({unread_statements}, {UNREAD_BODY_NODES}), as
    # `Holder = X = Class.new do ... end` gives the class a second name. A `Module.new` block is left out, as
    # `X` may be a module that another module includes. So is the block of
    # an `X` that the file reads in another way ({aliased_constant_names}),
    # as `Alias = X` or `k = X` lets a write name `X` by another name
    # (`Alias::Y = Module.new`), a block that is not a {plain_builder_block?},
    # and one with a {struct_name_argument?}.
    #
    # @param program [Prism::ProgramNode]
    # @return [Hash{Prism::BlockNode => Symbol}]
    def self.named_builder_blocks(program)
      aliased = aliased_constant_names(program)
      named = {}.compare_by_identity
      nodes = [[program, true]]
      while ((node, unread) = nodes.pop)
        unless node.is_a?(Prism::StatementsNode)
          open = unread && UNREAD_BODY_NODES.any? { |type| node.is_a?(type) }
          nodes.concat(node.compact_child_nodes.map do |child|
            [child, open && (child.is_a?(Prism::StatementsNode) || child.is_a?(Prism::ElseNode))]
          end)
          next
        end

        node.body.each_with_index { |statement, index| nodes << [statement, unread || index < node.body.size - 1] }
        unread_statements(node, unread).each do |write|
          next unless CONSTANT_WRITES.any? { |type| write.is_a?(type) } && builder_call?(write.value) &&
                      write.value.receiver.name != :Module && write.value.block.is_a?(Prism::BlockNode)

          name = defined_constant_name(write)
          next if aliased.include?(name) || struct_name_argument?(write.value) || !plain_builder_block?(write.value.block)

          named[write.value.block] = name
        end
      end
      named
    end
    private_class_method :named_builder_blocks

    # The statements whose body passes on that its value is not read
    # ({named_builder_blocks}): the last statement of an unread `class`,
    # `module`, `if` or `unless` (also the modifier form) is unread too.
    UNREAD_BODY_NODES = [Prism::ProgramNode, Prism::ClassNode, Prism::ModuleNode, Prism::IfNode,
                         Prism::UnlessNode, Prism::ElseNode].freeze

    # The calls whose block runs at once with the `self` around it, so a
    # `const_set` in it still writes into the builder's class ({plain_call?}).
    ITERATOR_CALLS = %i[each each_with_index each_pair each_key each_value map times upto downto].freeze

    # Whether every node of `block` is on a list of forms that cannot hand
    # out the builder's class (#734), so {named_builder_blocks} may name it.
    # Any other node fails closed, and the block keeps the rule for an
    # unnamed one. The forms: the {PLAIN_NODES} (literals, local reads,
    # parameters, constant reads), a {plain_call?}, a write to a local of
    # the block, a constant or instance variable write of a {data_literal?},
    # `self` only as the receiver of a {plain_call?}, and a `def` without a
    # receiver directly in the block. In the body of that `def`, `self` is
    # an instance, so `self` and an instance variable write may hold any
    # value there. Not caught: a hook in other code that gets the class,
    # such as an `inherited` of the superclass or an `included` of a module
    # that the block includes (issue #757).
    #
    # @param block [Prism::BlockNode]
    # @return [Boolean]
    def self.plain_builder_block?(block)
      # The builder passes the new class to its block: `|k|`, `_1` and `it` hold it.
      return false if block.parameters

      # Each entry: the node, its parent, how many blocks deep it is in its
      # local scope (a local write may reach that far), and whether it is in a def.
      nodes = [[block, nil, 0, false]]
      while ((node, parent, level, in_def) = nodes.pop)
        return false unless plain_block_node?(node, parent, level, in_def)

        node.compact_child_nodes.each do |child|
          if node.is_a?(Prism::DefNode)
            nodes << [child, node, 0, true]
          else
            nodes << [child, node, child.is_a?(Prism::BlockNode) ? level + 1 : level, in_def]
          end
        end
      end
      true
    end
    private_class_method :plain_builder_block?

    # Whether `node` is one of the forms {plain_builder_block?} allows.
    #
    # @param node [Prism::Node]
    # @param parent [Prism::Node, nil]
    # @param level [Integer] how many blocks deep `node` is in its local scope.
    # @param in_def [Boolean] whether `node` is in the body of a `def`.
    # @return [Boolean]
    def self.plain_block_node?(node, parent, level, in_def)
      case node
      when Prism::SelfNode
        in_def || (parent.is_a?(Prism::CallNode) && parent.receiver.equal?(node))
      when Prism::CallNode then plain_call?(node)
      when Prism::DefNode
        node.receiver.nil? && !in_def && level.zero? && !PLAIN_VALUE_CALLS.include?(node.name)
      when Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode then node.depth <= level
      when Prism::InstanceVariableWriteNode then in_def || data_literal?(node.value)
      when Prism::ConstantWriteNode then data_literal?(node.value)
      else PLAIN_NODES.any? { |type| node.is_a?(type) }
      end
    end
    private_class_method :plain_block_node?

    # Whether {plain_builder_block?} allows `call`: a {PLAIN_SELF_CALLS} call
    # with no receiver or `self`, a {PLAIN_VALUE_CALLS} call on a local or a
    # {data_literal?}, or a {builder_call?} with no block. Only an
    # {ITERATOR_CALLS} call may have a block.
    #
    # @param call [Prism::CallNode]
    # @return [Boolean]
    def self.plain_call?(call)
      return false unless call.block.nil? || (call.block.is_a?(Prism::BlockNode) && ITERATOR_CALLS.include?(call.name))
      return call.block.nil? if builder_call?(call)

      receiver = call.receiver
      return PLAIN_SELF_CALLS.include?(call.name) if receiver.nil? || receiver.is_a?(Prism::SelfNode)

      (receiver.is_a?(Prism::LocalVariableReadNode) || data_literal?(receiver)) && PLAIN_VALUE_CALLS.include?(call.name)
    end
    private_class_method :plain_call?

    # The calls on the builder's class that {plain_call?} allows. `include`
    # and `extend` hand the class to a hook of the module (issue #757).
    PLAIN_SELF_CALLS = %i[const_set new name attr_reader attr_writer attr_accessor include extend
                          private public protected private_constant].freeze
    private_constant :PLAIN_SELF_CALLS

    # The calls on a local or a data literal that {plain_call?} allows. A
    # `def` in the block may not take one of these names ({plain_block_node?}),
    # as a local may hold an instance of the class.
    PLAIN_VALUE_CALLS = (ITERATOR_CALLS + %i[freeze upcase downcase capitalize to_s to_sym split]).freeze
    private_constant :PLAIN_VALUE_CALLS

    # The node types {plain_builder_block?} allows with no further check.
    # Their children are checked in turn.
    PLAIN_NODES = [Prism::BlockNode, Prism::BlockParametersNode, Prism::ParametersNode, Prism::RequiredParameterNode,
                   Prism::OptionalParameterNode, Prism::NumberedParametersNode, Prism::ItParametersNode,
                   Prism::StatementsNode, Prism::ArgumentsNode, Prism::ParenthesesNode, Prism::LocalVariableReadNode,
                   Prism::ItLocalVariableReadNode, Prism::InstanceVariableReadNode, Prism::ConstantReadNode,
                   Prism::ConstantPathNode, Prism::MultiWriteNode, Prism::MultiTargetNode, Prism::SymbolNode,
                   Prism::StringNode, Prism::IntegerNode, Prism::FloatNode, Prism::TrueNode, Prism::FalseNode,
                   Prism::NilNode, Prism::ArrayNode, Prism::HashNode, Prism::AssocNode, Prism::KeywordHashNode,
                   Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode, Prism::EmbeddedStatementsNode].freeze
    private_constant :PLAIN_NODES

    # Whether `call` is a `Struct.new` whose first argument may be a string:
    # `Struct.new("Foo")` also names its class `Struct::Foo`, so
    # {named_builder_blocks} does not name its block. Only a symbol, or no
    # argument, is safe.
    #
    # @param call [Prism::CallNode] a {builder_call?} call.
    # @return [Boolean]
    def self.struct_name_argument?(call)
      first = call.arguments&.arguments&.first
      call.receiver.name == :Struct && !first.nil? && !first.is_a?(Prism::SymbolNode)
    end
    private_class_method :struct_name_argument?

    # The last names of the constants that `program` may give to another
    # name: each constant read other than the parent of a path (`X::Row`)
    # or the name of a `class` or `module` statement. That fails closed on
    # `Alias = X`, `Alias = (X)`, `k = X`, `X.itself` and any other way to
    # hold `X`. A path read as a value (`X::I.class`, `X::I ||= v`, not the
    # target of a plain write)
    # adds the names of its parents too, as the value under `X` may be an
    # instance of `X`, or `X` itself.
    #
    # @param program [Prism::ProgramNode]
    # @return [Set<Symbol>]
    def self.aliased_constant_names(program)
      names = Set.new
      nodes = [[program, nil]]
      while ((node, parent) = nodes.pop)
        nodes.concat(node.compact_child_nodes.map { |child| [child, node] })
        next unless node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
        next if (parent.respond_to?(:parent) && parent.parent.equal?(node)) ||
                ((parent.is_a?(Prism::ClassNode) || parent.is_a?(Prism::ModuleNode)) && parent.constant_path.equal?(node))

        names << node.name
        next if parent.is_a?(Prism::ConstantPathWriteNode) && parent.target.equal?(node)

        # `X::I.class` may reach `X` through a value that `X`'s block stored.
        while node.is_a?(Prism::ConstantPathNode) && (node = node.parent)
          names << node.name if node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
        end
      end
      names
    end
    private_class_method :aliased_constant_names

    # Whether `child` of `node` is inside a class or singleton class body,
    # given `in_class` for `node` (#734). A bare constant read there may find
    # a constant of any class through the ancestors of that class. In a
    # module body that no class body holds, it may not: a module has no class
    # among its ancestors. The superclass and the name of a class statement
    # are outside its body.
    #
    # @param node [Prism::Node]
    # @param child [Prism::Node]
    # @param in_class [Boolean] whether `node` is inside such a body.
    # @return [Boolean]
    def self.in_class_body?(node, child, in_class)
      return in_class unless node.is_a?(Prism::ClassNode) || node.is_a?(Prism::SingletonClassNode)
      return in_class if node.is_a?(Prism::ClassNode) && (child.equal?(node.constant_path) || child.equal?(node.superclass))

      in_class || !node.is_a?(Prism::SingletonClassNode) || !child.equal?(node.expression)
    end
    private_class_method :in_class_body?

    # The namespace a builder constant write writes into: `lexical` for
    # `X = v`, `receiver` for `self::X = v`, and the parent for `A::X = v`
    # (`nil` for `::X` or `Object::X`).
    #
    # @param write [Prism::Node] a {CONSTANT_WRITES} node.
    # @param lexical [Symbol, nil] the lexical namespace of the write.
    # @param receiver [Symbol, nil] the `self` namespace of the write.
    # @return [Symbol, nil]
    def self.write_scope(write, lexical, receiver)
      return lexical unless write.is_a?(Prism::ConstantPathWriteNode)

      parent = write.target.parent
      return nil if parent.nil?
      return receiver if parent.is_a?(Prism::SelfNode)
      return lexical unless constant_reference?(parent)

      object_path?(parent) ? nil : parent.name
    end
    private_class_method :write_scope

    # The namespace a `const_set` with a computed name writes into: `self`
    # for no receiver or `self`, the receiver's last name for a constant
    # (`nil` for `Object`), and `:any` for another value.
    #
    # @param call [Prism::CallNode] a call whose {sent_name} is `:const_set`.
    # @param receiver [Symbol, nil] the `self` namespace of the call.
    # @return [Symbol, nil]
    def self.set_scope(call, receiver)
      target = call.receiver
      return receiver if target.nil? || target.is_a?(Prism::SelfNode)
      return :any unless constant_reference?(target)

      object_path?(target) ? nil : target.name
    end
    private_class_method :set_scope

    # Whether the receiver of a builder call (`Struct` in `Struct.new`) may
    # name a constant of the file rather than the core class: a name the file
    # builds again or a class or module the file opens (PR #711). A top-level
    # `class Struct` reopens the core class, so it is not in `opened`. A computed
    # `const_set` that may write it is caught by {overwritten_builder_names}.
    #
    # @param call [Prism::CallNode] a {builder_call?}.
    # @param names [Set<Symbol, nil>] the constant names of {rebuilt_names}.
    # @param opened [Set<Symbol>] the last names of the classes and modules the file opens.
    # @return [Boolean]
    def self.shadowed_builder?(call, names, opened)
      opened.include?(call.receiver.name) || names.include?(call.receiver.name)
    end
    private_class_method :shadowed_builder?

    # The literal name a `const_set` call writes (`const_set(:X, v)`, also
    # through `send`), or nil for a computed or invalid name or a `method(:const_set)`,
    # whose arguments this call does not hold (#575).
    #
    # @param call [Prism::CallNode] a call whose {sent_name} is `:const_set`.
    # @return [Symbol, nil]
    def self.set_constant_name(call)
      return nil if METHOD_READS.include?(call.name)

      arguments = call.arguments&.arguments || []
      name = SEND_CALLS.include?(call.name) ? arguments[1] : arguments[0]
      return nil unless name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)

      # An invalid byte (`"\xff"`) has no Symbol; nil fails closed as a computed name.
      name.unescaped.valid_encoding? ? name.unescaped.to_sym : nil
    end
    private_class_method :set_constant_name

    # Whether an argument of a builder call, without its splat, is a constant
    # that {rebuilt_constant?} counts, on any part of its path (`NS::Error`
    # reads `NS` too, #575).
    #
    # @param call [Prism::CallNode] a {builder_call?}.
    # @param names [Set<Symbol, nil>] the constant names of {rebuilt_names}.
    # @param nested [Boolean] whether the call is inside a class or module body.
    # @param in_class [Boolean] whether the call is inside a class or
    #   singleton class body ({in_class_body?}).
    # @return [Boolean]
    def self.builder_reads?(call, names, nested, in_class)
      (call.arguments&.arguments || []).any? do |argument|
        argument = argument.expression if argument.is_a?(Prism::SplatNode) && argument.expression
        reads = false
        while !reads && constant_reference?(argument)
          reads = rebuilt_constant?(argument, names, nested, in_class)
          argument = argument.is_a?(Prism::ConstantPathNode) ? argument.parent : nil
        end
        reads
      end
    end
    private_class_method :builder_reads?

    # Whether a load of the file can build again the constant that `node`
    # reads: its name is in `names`, or `names` holds `nil` (a computed
    # `const_set`, which may write any constant) and the read is not of a
    # core constant. A core constant (`StandardError`, `Struct`) is one that
    # C code defines on `Object`, so its `const_source_location` is empty.
    # The read counts as one of it only as `::X`, `Object::X`,
    # `::Object::X` (another parent, as in `IO::EOFError`, reads its own
    # constant, which a `const_set` on it may write), or a bare `X` outside any class or
    # module body: inside one, `X` finds a constant that the body's own
    # `const_set` wrote first, and `self::X` may name one too (#575). When
    # `names` holds {ANY_TOP_LEVEL} (a computed `const_set` that may write
    # `Object`'s own constants), no read is of a core constant. When `names`
    # holds {ANY_IN_CLASS} (a computed `const_set` in the block of
    # `X = Class.new do ... end`, which writes only into `X`), a read may
    # find that constant when it is a path with a parent other than `Object`
    # (`X::Y`, `Alias::Y`, `self::Y`), or a bare `Y` inside a class body
    # (#734). A bare read at top level or in a module body does not.
    #
    # @param node [Prism::ConstantReadNode, Prism::ConstantPathNode]
    # @param names [Set<Symbol, nil>] the constant names of {rebuilt_names}.
    # @param nested [Boolean] whether `node` is inside a class or module body.
    # @param in_class [Boolean] whether `node` is inside a class or singleton
    #   class body ({in_class_body?}). A caller that does not track it
    #   passes `nested`, which fails closed.
    # @return [Boolean]
    def self.rebuilt_constant?(node, names, nested, in_class)
      return true if names.include?(node.name)
      return true if names.include?(ANY_IN_CLASS) && class_constant_read?(node, in_class)
      return false unless names.include?(nil)
      return true if names.include?(ANY_TOP_LEVEL)

      !core_constant?(node, nested)
    end

    # Whether a read may find a constant that a `const_set` wrote into a
    # class ({ANY_IN_CLASS}): a path whose parent is not `Object` (any
    # constant may name that class, also through a subclass or an alias), or
    # a bare read inside a class body (#734).
    #
    # @param node [Prism::ConstantReadNode, Prism::ConstantPathNode]
    # @param in_class [Boolean] whether `node` is inside a class or singleton class body.
    # @return [Boolean]
    def self.class_constant_read?(node, in_class)
      return in_class unless node.is_a?(Prism::ConstantPathNode)

      !node.parent.nil? && !object_path?(node.parent)
    end
    private_class_method :class_constant_read?

    # Whether `node` names a core constant of `Object` ({rebuilt_constant?}):
    # `::X`, `Object::X`, `::Object::X`, or a bare `X` outside any class or
    # module body, where C code defines `X`.
    #
    # @param node [Prism::ConstantReadNode, Prism::ConstantPathNode]
    # @param nested [Boolean] whether `node` is inside a class or module body.
    # @return [Boolean]
    def self.core_constant?(node, nested)
      top = node.is_a?(Prism::ConstantPathNode) ? node.parent.nil? || object_path?(node.parent) : !nested
      top && Object.const_defined?(node.name, false) && Object.const_source_location(node.name, false) == []
    end
    private_class_method :core_constant?

    # Whether `node` is `Object` or `::Object`, so `node::X` reads the
    # top-level `X`. Another parent (`IO::EOFError`) reads its own constant.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.object_path?(node)
      (node.is_a?(Prism::ConstantReadNode) || (node.is_a?(Prism::ConstantPathNode) && node.parent.nil?)) &&
        node.name == :Object
    end
    private_class_method :object_path?

    # The children of `node`, each with whether it is inside a class, module
    # or singleton class body, for {rebuilt_constant?}. The superclass of a
    # class statement is outside its body. A `class Object` body is outside
    # any body at top level, and a `class ::Object` body is outside at any
    # depth: it opens the real `Object` (#575).
    #
    # @param node [Prism::Node]
    # @param nested [Boolean] whether `node` is inside such a body.
    # @return [Array<Array(Prism::Node, Boolean)>]
    def self.nested_children(node, nested)
      inner = if object_body?(node)
                nested && node.constant_path.is_a?(Prism::ConstantReadNode)
              else
                nested || SCOPE_BODIES.any? { |type| node.is_a?(type) }
              end
      superclass = node.superclass if node.is_a?(Prism::ClassNode)
      node.compact_child_nodes.map { |child| [child, child.equal?(superclass) ? nested : inner] }
    end

    # The nodes whose body opens a new scope for a bare constant read.
    SCOPE_BODIES = [Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze

    # The mark {rebuilt_names} adds for a computed `const_set` that may write
    # a constant of `Object`, such as a core one. It is no valid constant name.
    ANY_TOP_LEVEL = :"::*"

    # The mark {rebuilt_names} adds for a computed `const_set` in the block of
    # `X = Class.new do ... end` (#734), in place of `nil`: it writes only
    # into the class `X` ({class_constant_read?}). It is no valid constant name.
    ANY_IN_CLASS = :"#<Class>::*"

    # Whether `node` is a `class Object` or `module Object` statement, whose
    # body reads and writes the top-level constants.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.object_body?(node)
      path = node.constant_path if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
      (path.is_a?(Prism::ConstantReadNode) || (path.is_a?(Prism::ConstantPathNode) && path.parent.nil?)) &&
        path.name == :Object
    end
    private_class_method :object_body?

    # Whether a `const_set` call with a computed name may write a constant of
    # `Object`. A call with no receiver, or with `self`, may when it is outside
    # any class or module body (a `class Object` body, and the block or body
    # of an {object_eval?} call or def, count as outside) and `self` is not
    # the new class of a {builder_call?} block ({NEW_CLASS_SCOPE}). A call on
    # `Object`, or on a value that is not a constant (`klass.const_set`, `self.class.const_set`), may
    # anywhere. A call on another constant (`Errs.const_set`) writes only into
    # that constant.
    #
    # @param call [Prism::CallNode] a call whose {sent_name} is `:const_set`.
    # @param nested [Boolean] whether the call is inside a class or module body.
    # @param self_scope [Symbol, nil] the `self` namespace of the call ({child_scopes}).
    # @return [Boolean]
    def self.top_level_set?(call, nested, self_scope)
      receiver = call.receiver
      return !nested && self_scope != NEW_CLASS_SCOPE if receiver.nil? || receiver.is_a?(Prism::SelfNode)

      !constant_reference?(receiver) || object_path?(receiver)
    end
    private_class_method :top_level_set?

    # The calls whose block runs with the receiver as `self`.
    SELF_EVALS = %i[class_eval module_eval class_exec module_exec instance_eval instance_exec].freeze

    # Whether `node` is a {SELF_EVALS} call, or a def with a receiver
    # (`def Object.make`), whose receiver may be `Object`: `Object` itself or
    # a value that is not a constant. A `const_set` with no receiver in its
    # block or body may write a constant of `Object`, also inside a class or
    # module body.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.object_eval?(node)
      return false unless node.is_a?(Prism::DefNode) ||
                          (node.is_a?(Prism::CallNode) && SELF_EVALS.include?(sent_name(node)))

      receiver = node.receiver
      !receiver.nil? && !receiver.is_a?(Prism::SelfNode) && (!constant_reference?(receiver) || object_path?(receiver))
    end
    private_class_method :object_eval?

    # Whether `node` is a {SELF_EVALS} call or a def whose receiver is a
    # constant other than `Object` (`def Foo.make`, `Foo.class_exec`): its
    # block or body runs with that constant as `self` ({child_scopes}).
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.named_eval?(node)
      return false unless node.is_a?(Prism::DefNode) ||
                          (node.is_a?(Prism::CallNode) && SELF_EVALS.include?(sent_name(node)))

      !node.receiver.nil? && constant_reference?(node.receiver) && !object_path?(node.receiver)
    end
    private_class_method :named_eval?

    # The last names of the constants the file writes in code that can run
    # again, at any depth (#614): inside a lambda, a block that is not the
    # block of a {builder_call?} or that a `redo` restarts ({redoes?}), the
    # condition or body of a `while` or `until` loop, the index or body of a
    # `for` loop, the body and rescue of a `begin` or a `rescue` modifier whose
    # own rescue has a `retry`, not its `else` or `ensure` ({rerun_children}),
    # or the parameters or body of a def, not its receiver (#664).
    # Such a write may run after the load, once on each call, or more than
    # once in one load, and builds a new class each time. A kept class would
    # make each run after the first return the first class, a silent false
    # kill. It fails closed: a block that runs once while the file loads
    # (`tap`) counts too, and its write keeps its text (#622). None of the
    # 858 kept constants of the gem corpus is in such code. A class
    # statement's superclass in such code is still kept (#620). Part of
    # {unkept_constant_names}.
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Set<Symbol>]
    def self.rerun_constant_names(program)
      names = Set.new
      nodes = [[program, false]]
      while (entry = nodes.pop)
        node, rerun = entry
        names << defined_constant_name(node) if rerun && CONSTANT_WRITES.any? { |type| node.is_a?(type) }
        again = rerun_children(node)
        node.compact_child_nodes.each do |child|
          later = rerun || again.any? { |part| part.equal?(child) } || child.is_a?(Prism::LambdaNode) ||
                  (child.is_a?(Prism::BlockNode) && (!builder_call?(node) || redoes?(child))) ||
                  (node.is_a?(Prism::DefNode) && !child.equal?(node.receiver))
          nodes << [child, later]
        end
      end
      names
    end

    # The children of `node` that can run more than once in one run of
    # `node`: a `while` or `until` loop's condition and body, a `for` loop's
    # index and body (its collection runs once), and the body and rescue of a `begin`
    # or a `rescue` modifier whose own rescue has a `retry` (an `else` or an
    # `ensure` runs once).
    #
    # @param node [Prism::Node]
    # @return [Array<Prism::Node>]
    def self.rerun_children(node)
      case node
      when Prism::WhileNode, Prism::UntilNode then node.compact_child_nodes
      when Prism::ForNode then [node.index, node.statements].compact
      when Prism::BeginNode
        node.rescue_clause && retries?(node.rescue_clause) ? [node.statements, node.rescue_clause].compact : []
      when Prism::RescueModifierNode then retries?(node.rescue_expression) ? node.compact_child_nodes : []
      else []
      end
    end

    # Whether `node` holds a `retry` that belongs to the rescue it is in: a
    # `retry` in the rescue of a nested `begin` or `rescue` modifier retries
    # that one, so it is not searched.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.retries?(node)
      return true if node.is_a?(Prism::RetryNode)

      own = if node.is_a?(Prism::BeginNode) then node.rescue_clause
            elsif node.is_a?(Prism::RescueModifierNode) then node.rescue_expression
            end
      node.compact_child_nodes.any? { |child| !child.equal?(own) && retries?(child) }
    end

    # Whether `node` holds a `redo` that restarts it (#643). A `redo` in the
    # body of a def, a block, a lambda, a `while` or `until` loop, or the
    # body of a `for` loop does not restart `node`, so those are not
    # searched. Their other parts run in `node`, so they are: a block's or a
    # lambda's parameter defaults, a def's receiver, a `for` loop's
    # collection and its index (a `redo` in a rescue inside an index
    # expression restarts the block around the `for`, not the `for`). A class
    # body is searched too: a `redo` there restarts the block around the class.
    #
    # @param node [Prism::Node] a block, or a node inside one.
    # @return [Boolean]
    def self.redoes?(node)
      return true if node.is_a?(Prism::RedoNode)

      node.compact_child_nodes.any? do |child|
        case child
        when Prism::BlockNode, Prism::LambdaNode then !child.parameters.nil? && redoes?(child.parameters)
        when Prism::DefNode then !child.receiver.nil? && redoes?(child.receiver)
        when Prism::ForNode then [child.index, child.collection].compact.any? { |part| redoes?(part) }
        when Prism::WhileNode, Prism::UntilNode then false
        else redoes?(child)
        end
      end
    end

    # The constant `||=` writes, at any depth, inside a `->` lambda that the
    # file stores in a constant, in a file that names none of its stored
    # lambdas anywhere else and whose other
    # code makes only {load_safe_call?} calls and no {DISPATCH_NODES} (#615).
    # The store must be a statement whose value nothing reads ({lambda_stores}),
    # and a read of the name counts in any body, a stored lambda's too. Then no
    # code of the file can reach the lambda while it loads: only its name or a
    # call that finds it by a computed name (`const_get`, `send`, `method`)
    # could, and the allow list leaves those calls out. So the
    # load runs none of these writes, a test runs them, and a second load does
    # not skip them. Fail closed: any other call outside a stored lambda, a
    # `lambda` or `proc` block, and a lambda in a variable keep the `||=`
    # {Subject#not_reloaded}. A call from another file, or from boot code
    # before the mutant load, is not seen here, so {JobPlan.reload_code}
    # checks at the mutant load that the constant is not set to a truthy
    # value yet, and the mutant scores `error` when it is ({ReloadGuards.raise_built}, #655).
    # So a write must have the scope of its store: one inside a `class`,
    # `module` or `class << x` statement in the lambda, or on a path whose
    # parent is not a {constant_scope?} (`m::X ||=`), is left out, and so is
    # a store under a `rescue` clause, a `rescue` modifier or an `ensure`,
    # which could swallow that check (#655). A store inside another stored
    # lambda is left out too: its `||=` counts only when the outer store
    # reaches it, not under a `class` statement in the outer lambda (#715).
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Array<Prism::Node>] the `||=` write nodes.
    def self.deferred_or_writes(program)
      deferred_or_write_stores(program).map(&:first)
    end

    # Each {deferred_or_writes} write with the constant write that stores
    # its lambda (#655).
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Array<Array(Prism::Node, Prism::Node)>] each `||=` write and its store.
    def self.deferred_or_write_stores(program)
      stores = []
      bodies = Set.new.compare_by_identity # the stored lambdas, whose calls run only when called
      named = Hash.new(0)
      nodes = [[program, false, false]]
      while (entry = nodes.pop)
        node, stored, rescued = entry
        # Names count everywhere: a read in any body can hand the lambda on.
        # `F ||= x`, `F &&= x` and `F += x` read `F` too, with no read node.
        named[node.name] += 1 if NAME_READ_NODES.any? { |type| node.is_a?(type) }
        unless stored
          return [] if DISPATCH_NODES.any? { |type| node.is_a?(type) }
          return [] if node.is_a?(Prism::CallNode) && !load_safe_call?(node)
        end
        # A `rescue` or any `ensure` (it can `break`, `return` or raise) around
        # the store could swallow the {JobPlan.guard_built_constant} raise (#655).
        rescued ||= (node.is_a?(Prism::BeginNode) && (node.rescue_clause || node.ensure_clause)) ||
                    node.is_a?(Prism::RescueModifierNode)
        if node.is_a?(Prism::StatementsNode)
          found = lambda_stores(node, node.equal?(program.statements))
          # A store in a stored body runs again on each call of the outer
          # lambda, so its guard would raise on the second call (a false
          # kill, #715). Its `||=` counts only through the outer store.
          no_guard = rescued || stored
          stores.concat(found.map { |store| [store, no_guard] })
          found.each { |store| bodies << store.value }
        end
        node.compact_child_nodes.each { |child| nodes << [child, stored || bodies.include?(child), rescued] }
      end
      # One named store fails the whole file: the walk skipped the calls in
      # every stored body, and a named one may run at load (`case 1 when G`).
      return [] if stores.any? { |store, _| named[defined_constant_name(store)] > (store.is_a?(Prism::ConstantPathWriteNode) ? 1 : 0) }

      stores.reject { |_, no_guard| no_guard }.flat_map { |store, _| or_writes(store.value).map { |write| [write, store] } }
    end

    # The nodes that read a constant by its name ({deferred_or_writes}).
    NAME_READ_NODES = [Prism::ConstantReadNode, Prism::ConstantPathNode, Prism::ConstantOrWriteNode,
                       Prism::ConstantAndWriteNode, Prism::ConstantOperatorWriteNode].freeze

    # The calls a file may make outside its stored lambdas and still have
    # their `||=` placed ({deferred_or_writes}). None of them calls a method
    # by a name it computes.
    LOAD_SAFE_CALLS = %i[require require_relative attr_reader attr_writer attr_accessor private public protected
                         module_function private_constant freeze].freeze

    # The nodes that call a method without a {Prism::CallNode} of their own
    # (`x.y ||= 1`, `h[k] += 1`, `a.b, c = 1, 2`, `super`), and `alias`,
    # which can make an allowed name call any method. A file with one
    # places no `||=` of a stored lambda ({deferred_or_writes}).
    DISPATCH_NODES = [Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode,
                      Prism::CallTargetNode, Prism::IndexOperatorWriteNode, Prism::IndexOrWriteNode,
                      Prism::IndexAndWriteNode, Prism::IndexTargetNode, Prism::SuperNode,
                      Prism::ForwardingSuperNode, Prism::AliasMethodNode].freeze

    # Whether `call` is a {LOAD_SAFE_CALLS} call or a {builder_call?}, with no
    # block argument (`Struct.new(:a, &F)` would run `F`).
    #
    # @param call [Prism::CallNode]
    # @return [Boolean]
    def self.load_safe_call?(call)
      (LOAD_SAFE_CALLS.include?(call.name) || builder_call?(call)) && !call.block.is_a?(Prism::BlockArgumentNode)
    end

    # The {unread_statements} of `statements` that store a `->` lambda in a
    # constant. A write inside an expression (`G = (F = -> { })`,
    # `when (F = -> { })`) hands the lambda on, which `case` can then call
    # through `===` with no call node ({deferred_or_writes}).
    #
    # @param statements [Prism::StatementsNode]
    # @param top [Boolean] whether these are the file's top-level statements.
    # @return [Array<Prism::ConstantWriteNode, Prism::ConstantPathWriteNode>]
    def self.lambda_stores(statements, top)
      unread_statements(statements, top).select do |statement|
        (statement.is_a?(Prism::ConstantWriteNode) || statement.is_a?(Prism::ConstantPathWriteNode)) &&
          statement.value.is_a?(Prism::LambdaNode)
      end
    end

    # The statements of `statements` whose value nothing reads: a statement
    # before the last one, or any statement of a body whose value nothing
    # reads, such as the file's own top level. The last statement of a body,
    # block, `begin` or `( )` is its value.
    #
    # @param statements [Prism::StatementsNode]
    # @param top [Boolean] whether nothing reads the value of the whole body.
    # @return [Array<Prism::Node>]
    def self.unread_statements(statements, top)
      top ? statements.body : statements.body[0...-1]
    end

    # The constant `||=` writes in `node`, at any depth, that have the
    # constant scope of `node`: not inside a `class`, `module` or `class << x`
    # statement, and not on a path whose parent is not a {constant_scope?}
    # (#655).
    #
    # @param node [Prism::Node]
    # @return [Array<Prism::Node>]
    def self.or_writes(node)
      return [] if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode) || node.is_a?(Prism::SingletonClassNode)

      own = node.is_a?(Prism::ConstantOrWriteNode) ||
            (node.is_a?(Prism::ConstantPathOrWriteNode) && constant_scope?(node.target.parent)) ? [node] : []
      own + node.compact_child_nodes.flat_map { |child| or_writes(child) }
    end

    # The calls on a constant that leave its class as it is, so a file may
    # make them and still have the constant kept.
    RESHAPE_SAFE_CALLS = %i[new []].freeze

    # The calls that can wrap or reopen a class reached without its name
    # (`ORIGIN.class.class_eval { alias_method ... }`). A file that makes one
    # with a receiver keeps none of its constants ({reshaped_constant_names}).
    # `include`, `prepend` and `extend` count, because Ruby runs a module's
    # hook again on each call, and a hook can wrap a method.
    INDIRECT_RESHAPE_CALLS = %i[alias_method class_eval class_exec module_eval module_exec instance_eval
                                instance_exec define_method const_get include prepend extend].freeze

    # The last names of the constants that the file may change in a way that
    # is not safe to run again on a kept class (#528). It fails closed: a
    # constant is in the Set when the file names it anywhere other than as
    # the receiver of a {RESHAPE_SAFE_CALLS} call (`X.new`), the parent of a
    # path (`X::ORIGIN`), the target of a path write, an argument of a class builder (`Class.new(X)`), a
    # superclass (`class Row < X`), or a `class X`, `module X` or `class << X`
    # statement whose body passes {rerunnable_body?}. So `X.freeze`,
    # `X.class_eval`, `Alias = X` and `[X].each` count, also inside a def,
    # which the file may call at load, as does such a statement with
    # `alias_method :raw_x, :x`, which would wrap the wrapper of the first load
    # so that `x` calls itself. Such a statement on a path (`class X::Q`) counts
    # each name of the path. Names match by their last part. A file that makes
    # an {INDIRECT_RESHAPE_CALLS} call with a receiver counts every constant it
    # writes, as does a file with a {STRING_EVALS} call with arguments, a
    # `send` with a computed name (anywhere, since it may run `eval`), or a
    # `class << expr` statement whose body is unsafe. A literal name in
    # `send(:alias_method)` or `method(:alias_method)` counts as that call
    # ({sent_name}). Such a constant is built again on each load, as before
    # #528. A change made in another file is not seen here:
    # {ReloadGuards.reopened_constant} raises when a rerun replaces it (#585).
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Set<Symbol>]
    def self.reshaped_constant_names(program)
      names = Set.new
      written = Set.new
      indirect = false
      allowed = Set.new.compare_by_identity
      nodes = [program]
      while (node = nodes.pop)
        nodes.concat(node.compact_child_nodes)
        written << defined_constant_name(node) if defined_constant_name(node)
        case node
        when Prism::ClassNode, Prism::ModuleNode
          allowed << node.constant_path
          if node.is_a?(Prism::ClassNode)
            superclass = node.superclass
            allowed << superclass
            # `class Row < (Base)` names Base as a superclass too.
            while sole_statement_parentheses?(superclass)
              superclass = superclass.body.body.first
              allowed << superclass
            end
          end
          path_names(node.constant_path).each { |name| names << name } unless rerunnable_body?(node.body)
        when Prism::SingletonClassNode
          allowed << node.expression
          unless rerunnable_body?(node.body) || node.expression.is_a?(Prism::SelfNode)
            # `class << ORIGIN.class` reaches a class without its name.
            constant_reference?(node.expression) ? names.merge(path_names(node.expression)) : indirect = true
          end
        when Prism::ConstantPathNode
          allowed << node.parent
        when Prism::ConstantPathWriteNode
          allowed << node.target # a path node, not a read
        when Prism::CallNode
          allowed << node.receiver if RESHAPE_SAFE_CALLS.include?(node.name)
          if builder_call?(node) && node.arguments
            # A splat or a double splat copies its value, so `Struct.new(*FIELDS)` cannot change `FIELDS`.
            node.arguments.arguments.each do |arg|
              allowed << (arg.is_a?(Prism::SplatNode) && arg.expression ? arg.expression : arg)
              next unless arg.is_a?(Prism::KeywordHashNode)

              arg.elements.each { |pair| allowed << pair.value if pair.is_a?(Prism::AssocSplatNode) && pair.value }
            end
          end
          sent = sent_name(node)
          # A computed name may be `eval`, which any object has, so it counts
          # with or without a receiver, in a def too.
          indirect = true if sent.nil? || (node.receiver && INDIRECT_RESHAPE_CALLS.include?(sent)) ||
                             (STRING_EVALS.include?(sent) && node.arguments)
        end
        names << node.name if constant_reference?(node) && !allowed.include?(node)
      end
      indirect ? names | written : names
    end

    # The calls whose string argument can name and change any class, with or
    # without a receiver (`instance_eval("Point.alias_method ...")`).
    STRING_EVALS = %i[eval instance_eval class_eval module_eval].freeze

    # The calls that run a method named by their first argument.
    SEND_CALLS = %i[send public_send __send__].freeze

    # The calls that return a method by name for a later `call`
    # (`k.method(:alias_method).call(...)`).
    METHOD_READS = %i[method public_method instance_method].freeze

    # The method a call runs: its own name, or the literal symbol or string
    # it passes to `send`, `public_send` or `__send__`
    # (`k.send(:alias_method, ...)`), or to a {METHOD_READS} call
    # (`k.method(:alias_method)`). A computed name, or a `send` of a `send`
    # or of a {METHOD_READS} call, gives nil, which may be any method, so the
    # caller fails closed.
    #
    # @param call [Prism::CallNode]
    # @return [Symbol, nil]
    def self.sent_name(call)
      return call.name unless METHOD_READS.include?(call.name) || SEND_CALLS.include?(call.name)
      # `request.method` with no argument is an HTTP verb, not a method lookup.
      return call.name if call.arguments.nil? && METHOD_READS.include?(call.name)

      first = call.arguments&.arguments&.first
      return nil unless first.is_a?(Prism::SymbolNode) || first.is_a?(Prism::StringNode)

      name = first.unescaped.to_sym
      SEND_CALLS.include?(name) || METHOD_READS.include?(name) ? nil : name
    end


    # @param path [Prism::Node] a class or module statement's constant path.
    # @return [Array<Symbol>] each constant name on it (`A::B` gives `A` and `B`).
    def self.path_names(path)
      names = []
      while constant_reference?(path)
        names << path.name
        path = path.is_a?(Prism::ConstantPathNode) ? path.parent : nil
      end
      names
    end

    # @param node [Prism::Node, nil]
    # @return [Boolean] whether `node` reads a constant (`X` or `A::X`).
    def self.constant_reference?(node)
      node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
    end

    # Whether `node` is one pair of parentheses around one statement. Discovery
    # ({guard_test}) and the reload text ({JobPlan.kept_target}) look
    # through such parentheses with this one test.
    #
    # @param node [Prism::Node, nil]
    # @return [Boolean]
    def self.sole_statement_parentheses?(node)
      node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
    end

    # Whether reload keeps the class of this constant write (#503, #528). It
    # fails closed: a write it does not keep keeps its text, and the file
    # builds the class again on each load (#575). All three must hold:
    #
    # - The write is a plain `=` of a bare name (`Point = ...`) or of a path
    #   (`Billing::Point = ...`) whose parent is absent (`::Point`), a constant
    #   path or `self`, so the scope the guard reads runs no code a second time.
    # - The name is not in `unkept` ({unkept_constant_names}): the file writes
    #   it only once (a kept first write would get the value of the last one),
    #   changes it at load only in ways that are safe to run again, and writes
    #   it in no code that can run again ({rerun_constant_names}, #614).
    # - The value is a {kept_builder?} call. With the name test above, it
    #   reads nothing the file can build again: a constant argument that names
    #   such a constant puts the name in `unkept` (#575). A builder method of the file (`Point = build_point`) would
    #   keep a class its mutant never reaches, a silent false survivor.
    #
    # No class statement has to name the constant: a subclass, an instance or a
    # constant in another file keeps the class too. {JobPlan.kept_constant_splice}
    # and discovery both ask here and {reopened_write?}, so discovery marks
    # every def in a kept value that does not run again {Subject#not_reloaded}.
    #
    # @param node [Prism::Node]
    # @param unkept [Set<Symbol>] {unkept_constant_names} of the file.
    # @return [Boolean]
    def self.kept_constant_write?(node, unkept)
      if node.is_a?(Prism::ConstantWriteNode)
        return false if unkept.include?(node.name)
      elsif node.is_a?(Prism::ConstantPathWriteNode)
        return false if unkept.include?(node.target.name) || !constant_scope?(node.target.parent)
      else
        return false
      end
      kept_builder?(node.value)
    end

    # Whether reload keeps this constant's class and runs its builder block
    # again on it (#528): a {kept_constant_write?} whose value has a block that
    # {rerunnable_block?} accepts. Discovery and {JobPlan.kept_constant_splice}
    # both ask here.
    #
    # @param node [Prism::Node]
    # @param unkept [Set<Symbol>] {unkept_constant_names} of the file.
    # @return [Boolean]
    def self.reopened_write?(node, unkept)
      kept_constant_write?(node, unkept) && !node.value.block.nil? && rerunnable_block?(node.value.block)
    end

    # The calls a builder block may make, beside its defs, and still run again
    # on the class it built: each sets the same thing on a second run.
    RERUN_SAFE_CALLS = %i[attr_reader attr_writer attr_accessor private public protected
                          private_class_method public_class_method].freeze

    # Whether a builder block can run a second time on the class it built and
    # give the same class (#528). It has no parameter of any kind (`|k|`, `_1`
    # or `it` would be the class, and `k.instance_method(:x)` reads its earlier
    # state), and its body passes {rerunnable_body?}.
    #
    # @param block [Prism::BlockNode]
    # @return [Boolean]
    def self.rerunnable_block?(block)
      block.parameters.nil? && rerunnable_body?(block.body)
    end

    # Whether each statement of a builder block's body is safe to run again on
    # the same class: a def on the class or `self` not named in {HOOK_DEFS}; a {RERUN_SAFE_CALLS}
    # call with no receiver, no block, and def or literal arguments; a
    # constant write whose value is a {kept_builder?}, or is
    # {class_state_free?} and not {makes_object?}; or a `class`, `module` or
    # `class << self` statement whose own body passes the same test. Anything
    # else can read the earlier state of the class (`alias_method`, `include`,
    # whose `included` hook Ruby runs again, `ORIG = instance_method(:x)`), so
    # it makes the answer false, as does a body with `rescue` or `ensure`.
    #
    # @param body [Prism::Node, nil]
    # @return [Boolean]
    def self.rerunnable_body?(body)
      return true if body.nil?
      return false unless body.is_a?(Prism::StatementsNode)

      body.body.all? do |statement|
        case statement
        # `def Other.m` and `class << Other` change another object, which the rerun check does not see (#585).
        when Prism::DefNode then !HOOK_DEFS.include?(statement.name) && self_or_none?(statement.receiver)
        when Prism::ClassNode, Prism::ModuleNode then rerunnable_body?(statement.body)
        when Prism::SingletonClassNode then self_or_none?(statement.expression) && rerunnable_body?(statement.body)
        when Prism::ConstantWriteNode, Prism::ConstantPathWriteNode
          # Literal arguments only: this test has no {unkept_constant_names}, so
          # `Inner = Class.new(Base)` may name a class the file builds again (#575).
          kept_builder?(statement.value, literal_only: true) ||
            (class_state_free?(statement.value) && !makes_object?(statement.value))
        when Prism::CallNode
          statement.receiver.nil? && statement.block.nil? && RERUN_SAFE_CALLS.include?(statement.name) &&
            (statement.arguments&.arguments || []).all? do |argument|
              argument.is_a?(Prism::DefNode) || literal_argument?(argument)
            end
        else false
        end
      end
    end

    # @param node [Prism::Node, nil] a def's receiver or a `class << expr` expression.
    # @return [Boolean] whether it is absent or `self`.
    def self.self_or_none?(node)
      node.nil? || node.is_a?(Prism::SelfNode)
    end

    # The hook methods Ruby calls while a class body runs. A second run of a
    # block that defines one would call it for defs that a fresh class ran
    # before the hook existed, so such a block does not run again.
    HOOK_DEFS = %i[method_added method_removed method_undefined singleton_method_added
                   singleton_method_removed singleton_method_undefined inherited included extended
                   prepended const_added].freeze

    # Whether a value calls `new` or a class builder outside a def, so a
    # second run would give a different object (`Inner = Class.new(Error)`),
    # and a class statement of the block that inherits from it would raise
    # "superclass mismatch".
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.makes_object?(node)
      return false if node.is_a?(Prism::DefNode)
      return true if node.is_a?(Prism::CallNode) && (node.name == :new || builder_call?(node))

      node.compact_child_nodes.any? { |child| makes_object?(child) }
    end

    # Whether a value reads nothing of the class a builder block runs on: it
    # has no `self`, no call without a receiver, and no instance or class
    # variable, outside a def. So `KEYS = OPTIONS.map(&:key).freeze` is free,
    # and `ZERO = new(0)` and `REGISTRY = (@registry = [])` are not: a second
    # run would reset state that other files filled.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.class_state_free?(node)
      return true if node.is_a?(Prism::DefNode)
      return false if node.is_a?(Prism::SelfNode) || (node.is_a?(Prism::CallNode) && node.receiver.nil?)
      return false if node.class.name.match?(/\APrism::(Instance|Class)Variable/)

      node.compact_child_nodes.all? { |child| class_state_free?(child) }
    end

    # The class and module builders a kept value may call, by receiver name
    # (`Module.new` since #575).
    KEPT_BUILDERS = { Struct: :new, Data: :define, Class: :new, Module: :new }.freeze

    # A {builder_call?} (`Struct.new`, `Data.define`, `Class.new` or
    # `Module.new`, also `::Struct`) whose arguments are each a
    # {stable_argument?}: a literal, a constant, or a splat of a constant
    # (#575). It may have a literal block. A variable, a call, or a splat of
    # one can name a class or value the file builds again (#533), so such a
    # value is not kept. A constant argument that names a constant the file
    # builds again is caught by {unkept_constant_names}, not here.
    #
    # @param node [Prism::Node]
    # @param literal_only [Boolean] accept only {literal_argument?} arguments,
    #   for a caller that has no {unkept_constant_names} to test a constant
    #   argument against ({rerunnable_body?}).
    # @return [Boolean]
    def self.kept_builder?(node, literal_only: false)
      return false unless builder_call?(node)
      return false unless node.block.nil? || node.block.is_a?(Prism::BlockNode)

      (node.arguments&.arguments || []).all? do |argument|
        literal_only ? literal_argument?(argument) : stable_argument?(argument)
      end
    end

    # Whether a builder argument is a literal, or a constant, or a splat of a
    # constant (#575). A constant path counts only when each part of it is a
    # constant ({constant_scope?}), so `x::Y` does not.
    #
    # @param node [Prism::Node] one argument of a builder call.
    # @return [Boolean]
    def self.stable_argument?(node)
      node = node.expression if node.is_a?(Prism::SplatNode) && node.expression
      literal_argument?(node) || node.is_a?(Prism::ConstantReadNode) ||
        (node.is_a?(Prism::ConstantPathNode) && constant_scope?(node.parent))
    end
    private_class_method :stable_argument?

    # Whether `node` calls `Struct.new`, `Data.define`, `Class.new` or
    # `Module.new` (also `::Struct.new`), with any arguments.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.builder_call?(node)
      return false unless node.is_a?(Prism::CallNode)

      receiver = node.receiver
      root = receiver.is_a?(Prism::ConstantReadNode) || (receiver.is_a?(Prism::ConstantPathNode) && receiver.parent.nil?)
      root && KEPT_BUILDERS[receiver.name] == node.name
    end

    # Whether a value holds data and no class: a {literal_argument?}, an array
    # of data literals, a hash whose keys and values are data literals, or one
    # of those with `.freeze`. A constant with such a value names the same data
    # on each load, so a superclass that reads it is not stale (#533): the
    # `i18n` gem has `class Tag < Struct.new(*SUBTAGS)` with `SUBTAGS = %i[...].freeze`.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.data_literal?(node)
      return true if literal_argument?(node)
      return node.elements.all? { |element| data_literal?(element) } if node.is_a?(Prism::ArrayNode)
      if node.is_a?(Prism::HashNode)
        return node.elements.all? { |pair| pair.is_a?(Prism::AssocNode) && data_literal?(pair.key) && data_literal?(pair.value) }
      end

      node.is_a?(Prism::CallNode) && node.name == :freeze && node.arguments.nil? && node.block.nil? &&
        !node.receiver.nil? && data_literal?(node.receiver)
    end

    # What a load of the file can build again (#533): the names of the file's
    # defs, and the last names of the constants it writes with a value that is
    # neither a {data_literal?} nor kept by reload ({kept_constant_write?}). A
    # multiple-assignment target and a literal `const_set` name always count.
    # A `const_set` with a computed name may write any constant, so it adds
    # `nil`, which stands for every constant name, and {ANY_TOP_LEVEL} when
    # it may write a core one ({top_level_set?}). One with no receiver in the
    # block of `X = Class.new do ... end` writes only into `X`, so it adds
    # {ANY_IN_CLASS} instead (#734).
    # {JobPlan.reads_rebuilt?} leaves a superclass that reads one of them as
    # written, and
    # {unkept_constant_names} does not keep a builder constant whose argument
    # names one of them (#575).
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @param unkept [Set<Symbol>] {unkept_constant_names} of the file.
    # @param named [Hash{Prism::BlockNode => Symbol}] {named_builder_blocks} of the file.
    # @return [Array(Set<Symbol>, Set<Symbol, nil>)] the def names and the
    #   constant names; `nil` among them stands for any constant, and
    #   {ANY_TOP_LEVEL} for any constant of `Object` ({rebuilt_constant?}).
    def self.rebuilt_names(program, unkept = unkept_constant_names(program), named = named_builder_blocks(program))
      defs = Set.new
      constants = Set.new
      nodes = [[program, false, nil, false]]
      while ((node, nested, receiver, in_named) = nodes.pop)
        nodes.concat(write_children(node, nested).map do |child, inner|
          self_scope = named_child_scopes(node, child, nil, receiver, named).last
          # Still in the block of a named class builder while `self` stays that class.
          [child, inner, self_scope, named.key?(child) || (in_named && self_scope.equal?(receiver))]
        end)
        if node.is_a?(Prism::DefNode)
          defs << node.name
        elsif node.is_a?(Prism::ConstantTargetNode) || node.is_a?(Prism::ConstantPathTargetNode)
          constants << node.name
        elsif node.is_a?(Prism::CallNode) && sent_name(node) == :const_set
          name = set_constant_name(node)
          on_self = node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)
          if name.nil? && in_named && on_self
            constants << ANY_IN_CLASS
          else
            constants << name
            constants << ANY_TOP_LEVEL if name.nil? && top_level_set?(node, nested, receiver)
          end
        elsif computed_send?(node)
          # `send(m, :Base, v)` may be `const_set(:Base, v)` (#699).
          constants << set_constant_name(node)
        elsif CONSTANT_WRITES.any? { |type| node.is_a?(type) } && !data_literal?(node.value) &&
              !kept_constant_write?(node, unkept)
          constants << defined_constant_name(node)
        end
      end
      [defs, constants]
    end

    # Whether `node` is a {SEND_CALLS} call whose method name is not a
    # literal symbol or string, with exactly three arguments and a literal
    # constant name second (`send(m, :Base, v)`), so it may be
    # `const_set(:Base, v)` (#699). A splat or a computed second argument
    # does not count: delegation such as `public_send(n, *a)` is common.
    #
    # @param node [Prism::Node]
    # @return [Boolean]
    def self.computed_send?(node)
      return false unless node.is_a?(Prism::CallNode) && SEND_CALLS.include?(node.name)

      args = node.arguments&.arguments || []
      return false unless args.size == 3 && args.none?(Prism::SplatNode)
      return false if args.first.is_a?(Prism::SymbolNode) || args.first.is_a?(Prism::StringNode)

      name = set_constant_name(node)
      !name.nil? && name.match?(/\A[A-Z]/)
    end
    private_class_method :computed_send?

    # The literal nodes {kept_builder?} accepts as an argument.
    LITERALS = [Prism::SymbolNode, Prism::StringNode, Prism::IntegerNode, Prism::FloatNode,
                Prism::TrueNode, Prism::FalseNode, Prism::NilNode].freeze

    # @param node [Prism::Node] one argument of a builder call.
    # @return [Boolean]
    def self.literal_argument?(node)
      return true if LITERALS.any? { |type| node.is_a?(type) }

      node.is_a?(Prism::KeywordHashNode) && node.elements.all? do |pair|
        pair.is_a?(Prism::AssocNode) && literal_argument?(pair.key) && literal_argument?(pair.value)
      end
    end

    # Whether a constant write's parent runs no code: none (`::X`), `self`, or
    # a chain of constants (`A::B`).
    #
    # @param node [Prism::Node, nil]
    # @return [Boolean]
    def self.constant_scope?(node)
      return true if node.nil? || node.is_a?(Prism::SelfNode) || node.is_a?(Prism::ConstantReadNode)

      node.is_a?(Prism::ConstantPathNode) && constant_scope?(node.parent)
    end

    # Every Prism node that writes a constant, by name or by path, with `=`,
    # `||=`, `&&=` or an operator.
    CONSTANT_WRITES = [Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
                       Prism::ConstantOperatorWriteNode, Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode,
                       Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode].freeze

    # What a guard predicate tests (#573): `[X, true]` when the predicate is
    # true once the constant `X` is defined, `[X, false]` when it is false
    # then, and nil for any other predicate. It knows `defined?(X)`, a
    # `const_defined?` call with any receiver whose first argument is a
    # literal name (the last part of `"A::X"`), `!test`, `not test`, and one
    # pair of parentheses around one statement. Names are last names, so
    # `defined?(A::X)` matches a write of `B::X`: that fails closed, to a
    # counted `unplaceable`.
    #
    # @param predicate [Prism::Node, nil]
    # @return [Array(Symbol, Boolean), nil]
    def self.guard_test(predicate)
      predicate = predicate.body.body.first while sole_statement_parentheses?(predicate)
      case predicate
      when Prism::DefinedNode
        [predicate.value.name, true] if constant_reference?(predicate.value)
      when Prism::CallNode
        if predicate.name == :! && predicate.receiver && predicate.arguments.nil?
          name, defined = guard_test(predicate.receiver)
          [name, !defined] if name
        elsif predicate.name == :const_defined?
          first = predicate.arguments&.arguments&.first
          if (first.is_a?(Prism::SymbolNode) || first.is_a?(Prism::StringNode)) && first.unescaped.valid_encoding?
            last = first.unescaped.split("::").last
            [last.to_sym, true] if last
          end
        end
      end
    end

    # The code `node` skips once the constant `X` is defined, when that code
    # defines `X` at any depth ({guard_defines?}), or nil (#529, #573). The
    # first load defined `X`, so a second load skips that code. For an `if`
    # or `unless` (a statement, a modifier or a ternary) whose predicate
    # passes {guard_test}, it is the branch that runs while `X` is not
    # defined: the statements of `unless defined?(X)` or
    # `if !Object.const_defined?(:X)`, or the `else` of `if defined?(X)`. For
    # `defined?(X) || ...` and `!defined?(X) && ...` it is the right side. A
    # guard whose skipped code does not define `X` (`if defined?(JRUBY_VERSION)`)
    # gives the same answer on each load, so it gives nil. The code names no
    # Prism field that differs between Prism 1 and Prism 2.
    #
    # @param node [Prism::Node]
    # @return [Prism::Node, nil] a direct child of `node`.
    def self.guard_skipped(node)
      name, defined = guard_test(node.left) if node.is_a?(Prism::OrNode) || node.is_a?(Prism::AndNode)
      if name
        branch = node.right if defined == node.is_a?(Prism::OrNode)
      elsif node.is_a?(Prism::IfNode) || node.is_a?(Prism::UnlessNode)
        name, defined = guard_test(node.predicate)
        return nil unless name

        branch = taken_branch(node, node.is_a?(Prism::IfNode) ? !defined : defined)
      end
      branch if branch && guard_defines_in?(branch, name)
    end

    # One branch of an `if` or `unless`: its statements when `then_runs`,
    # else its `else` or `elsif` node. Nil when it has none.
    #
    # @param node [Prism::IfNode, Prism::UnlessNode]
    # @param then_runs [Boolean] whether the statements are the branch.
    # @return [Prism::Node, nil]
    def self.taken_branch(node, then_runs)
      return node.statements if then_runs

      node.compact_child_nodes.find { |child| !child.equal?(node.predicate) && !child.equal?(node.statements) }
    end
    private_class_method :taken_branch

    # Whether `node` holds, at any depth, a node that {guard_defines?} accepts for `name`.
    # It looks into def bodies too: the file can call the def while it
    # loads, so the guard fails closed (a counted `unplaceable`).
    #
    # @param node [Prism::Node]
    # @param name [Symbol]
    # @return [Boolean]
    def self.guard_defines_in?(node, name)
      nodes = [node]
      while (inner = nodes.pop)
        return true if guard_defines?(inner, name)

        nodes.concat(inner.compact_child_nodes)
      end
      false
    end
    private_class_method :guard_defines_in?

    # Whether `node` defines the constant `name` for a guard: a node whose
    # {defined_constant_name} is `name`, or a `const_set` call whose literal
    # first argument is `name` (#573). Only the guard checks use it, so the
    # kept constants ({unkept_constant_names}) do not change.
    #
    # @param node [Prism::Node]
    # @param name [Symbol]
    # @return [Boolean]
    def self.guard_defines?(node, name)
      return true if defined_constant_name(node) == name

      node.is_a?(Prism::CallNode) && sent_name(node) == :const_set && set_constant_name(node) == name
    end
    private_class_method :guard_defines?

    # The start offset of the first top-level statement that returns from
    # the file once the constant `X` is defined, when that statement (its
    # other branch, #712) or a later top-level statement defines `X` at any
    # depth ({guard_defines?}), or nil (#573). The statement is an `if` or
    # `unless` (`return if defined?(X)`), or `defined?(X) and return` /
    # `!defined?(X) or return`. The first load defined `X`, so a second load
    # returns there and skips every def after it. The offset is the
    # statement's start, so a def in the other branch of
    # `if defined?(X) then return else ... end` is marked too.
    #
    # @param program [Prism::ProgramNode]
    # @return [Integer, nil]
    def self.guard_return_offset(program)
      statements = program.statements.body
      statements.each_with_index do |statement, index|
        name = guard_return_name(statement)
        next unless name
        own = guard_other_branch(statement)
        next unless (own && guard_defines_in?(own, name)) ||
                    statements[(index + 1)..].any? { |later| guard_defines_in?(later, name) }

        return statement.location.start_offset
      end
      nil
    end

    # The constant `X` when the top-level `statement` returns from the file
    # once `X` is defined ({guard_return_offset}), else nil (#573).
    #
    # @param statement [Prism::Node]
    # @return [Symbol, nil]
    def self.guard_return_name(statement)
      if statement.is_a?(Prism::AndNode) || statement.is_a?(Prism::OrNode)
        name, defined = guard_test(statement.left)
        # `and` runs the right side when the left is true, `or` when false.
        return name if name && defined == statement.is_a?(Prism::AndNode) && returns?(statement.right)
      elsif statement.is_a?(Prism::IfNode) || statement.is_a?(Prism::UnlessNode)
        name, defined = guard_test(statement.predicate)
        return nil unless name

        branch = taken_branch(statement, statement.is_a?(Prism::IfNode) ? defined : !defined)
        branch = branch.statements if branch.is_a?(Prism::ElseNode)
        return name if returns?(branch)
      end
      nil
    end
    private_class_method :guard_return_name

    # The branch of the `if` or `unless` guard `statement` that runs while
    # `X` is not defined ({guard_return_name}), or nil. The first load runs
    # it, so an `X` it defines makes a second load return (#712).
    #
    # @param statement [Prism::Node]
    # @return [Prism::Node, nil]
    def self.guard_other_branch(statement)
      return nil unless statement.is_a?(Prism::IfNode) || statement.is_a?(Prism::UnlessNode)

      _, defined = guard_test(statement.predicate)
      taken_branch(statement, statement.is_a?(Prism::IfNode) ? !defined : defined)
    end
    private_class_method :guard_other_branch

    # Whether the statement or statements `node` run a `return` at their own
    # level: a direct `return`, or one in a `begin ... end` or `( ... )`
    # group, which runs its statements in order too (#712). A `return` in a nested `if`
    # or block may not run, so it does not count.
    #
    # @param node [Prism::Node, nil]
    # @return [Boolean]
    def self.returns?(node)
      case node
      when Prism::ReturnNode then true
      when Prism::StatementsNode then node.body.any? { |statement| returns?(statement) }
      when Prism::BeginNode then returns?(node.statements)
      when Prism::ParenthesesNode then returns?(node.body)
      else false
      end
    end
    private_class_method :returns?

    # The last name of the constant `node` defines: a class or module
    # statement, a multiple-assignment target, or a {CONSTANT_WRITES} node.
    # Nil for any other node.
    #
    # @param node [Prism::Node]
    # @return [Symbol, nil]
    def self.defined_constant_name(node)
      case node
      when Prism::ClassNode, Prism::ModuleNode then node.constant_path.name
      when Prism::ConstantTargetNode, Prism::ConstantPathTargetNode then node.name
      else
        return nil unless CONSTANT_WRITES.any? { |type| node.is_a?(type) }

        node.respond_to?(:target) ? node.target.name : node.name
      end
    end

    # The calls that build an ActiveSupport callback chain: `define_callbacks`
    # and ActiveModel's `define_model_callbacks`, which calls it once per name.
    # During a reload {ReloadGuards::CallbackRedefinition} skips a chain the
    # class already has, with the options the call gives (#504).
    CALLBACK_DEFINERS = %i[define_callbacks define_model_callbacks].freeze

    # Marks each def that calls a {CALLBACK_DEFINERS} method
    # {Subject#calls_define_callbacks}, so it is `unplaceable` under reload.
    # When the class body calls such a def, the guard skips the chain it
    # defines, with the names and options a mutant changed, so the mutant
    # never reaches Rails. It would score `survived` unapplied (#504).
    #
    # It fails closed. A {CALLBACK_DEFINERS} call counts with any receiver.
    # A def that calls a marked def of the same file by name (any receiver),
    # or through `super` from a def of the same name, is marked too, so a
    # helper that calls another helper is covered. The match is by name, so a
    # same-named call in another class of the file is marked as well. The
    # whole def is marked, because any line of it can change the names or
    # options it passes. A def the class body never calls loses real verdicts
    # under reload. Still unmarked (#530): a def that only computes the names
    # or options (`define_callbacks :save, **opts`), a call through `send`,
    # `public_send`, `__send__` or `method`, and a caller in another file.
    #
    # It also marks the defs that feed a conditional skip the reload can drop
    # {Subject#makes_load_time_skip} (#543): every def that calls a
    # {CALLBACK_SKIPPERS} method (any receiver), or such a def of the file by
    # name or through `super`, when the file calls one of those defs outside
    # every def ({load_time_call?}); and every def of the file whose name a
    # load-time skip call has in its arguments ({load_time_skip_arguments}),
    # including a skip call inside such a load-time skipper def.
    # During a reload {ReloadGuards::CallbackReskipping} drops a conditional
    # skip that the first load already applied, so a mutant in such a def would
    # never reach Rails. A file that runs no such skip at load marks none, so a
    # concern's `allow_unauthenticated_access` keeps its verdicts. Still
    # unmarked (#578): a call through `send`, `public_send`, `__send__` or
    # `method`, and a caller in another file.
    #
    # @param subjects [Array<Mutineer::Subject>] subjects from one source file.
    # @param program [Prism::ProgramNode] the complete parsed file.
    # @return [void]
    def self.mark_callback_definers!(subjects, program)
      defs = []
      nodes = [program]
      while (node = nodes.pop)
        nodes.concat(node.compact_child_nodes)
        defs << node if node.is_a?(Prism::DefNode)
      end
      marked = defs_that_call(defs, CALLBACK_DEFINERS)
      subjects.each { |subject| subject.calls_define_callbacks = true if marked.include?(subject.def_node) }

      skippers = defs_that_call(defs, CALLBACK_SKIPPERS)
      helpers = skippers.map(&:name)
      suppliers = load_time_skip_arguments(program, CALLBACK_SKIPPERS + helpers)
      loaded = load_time_call?(program, helpers)
      # A skipper def the file calls at load runs its own skip calls at load too.
      if loaded
        skippers.each do |skipper|
          skipper.compact_child_nodes.each { |child| load_time_skip_arguments(child, CALLBACK_SKIPPERS + helpers, suppliers) }
        end
      end
      subjects.each do |subject|
        subject.makes_load_time_skip = true if (loaded && skippers.include?(subject.def_node)) ||
                                               suppliers.include?(subject.name)
      end
    end

    # The calls that skip an ActiveSupport callback. A conditional one is a
    # repeat on a mutant load (#543): {ReloadGuards::CallbackReskipping}.
    CALLBACK_SKIPPERS = %i[skip_callback skip_before_action skip_after_action skip_around_action].freeze

    # The defs that call one of `names`, or a def found so far by name or
    # through `super`, through any chain of such calls.
    #
    # @param defs [Array<Prism::DefNode>] every def of the file.
    # @param names [Array<Symbol>] {CALLBACK_DEFINERS} or {CALLBACK_SKIPPERS}.
    # @return [Set<Prism::DefNode>]
    def self.defs_that_call(defs, names)
      marked = Set.new
      helpers = Set.new
      loop do
        found = defs.select { |d| !marked.include?(d) && calls_callback_definer?(d, helpers, names) }
        break if found.empty?

        marked.merge(found)
        helpers.merge(found.map(&:name))
      end
      marked
    end
    private_class_method :defs_that_call

    # Whether a def calls one of `names` or one of `helpers` (any receiver),
    # or is one of `helpers` by name and calls `super`.
    #
    # @param def_node [Prism::DefNode]
    # @param helpers [Set<Symbol>] the names of the file's marked defs.
    # @param names [Array<Symbol>] the calls to look for.
    # @return [Boolean]
    def self.calls_callback_definer?(def_node, helpers, names = CALLBACK_DEFINERS)
      nodes = def_node.compact_child_nodes
      while (node = nodes.pop)
        nodes.concat(node.compact_child_nodes)
        return true if node.is_a?(Prism::CallNode) && (names.include?(node.name) || helpers.include?(node.name))
        return true if (node.is_a?(Prism::SuperNode) || node.is_a?(Prism::ForwardingSuperNode)) &&
                       helpers.include?(def_node.name)
      end
      false
    end

    # Whether the file calls one of `names` outside every def, so the call runs
    # when the file loads.
    #
    # @param node [Prism::Node]
    # @param names [Array<Symbol>]
    # @return [Boolean]
    def self.load_time_call?(node, names)
      return false if node.is_a?(Prism::DefNode)
      return true if node.is_a?(Prism::CallNode) && names.include?(node.name)

      node.compact_child_nodes.any? { |child| load_time_call?(child, names) }
    end

    # The names of the calls inside the arguments of a call of one of `names`
    # that runs when the file loads (outside every def), such as
    # `quiet_condition` in `skip_callback :save, :before, :stamp, if: quiet_condition`.
    # A block or a lambda in the arguments runs later, so it is not entered.
    # A call counts by name with any receiver, which fails closed:
    # `if: Proc.new { ... }` also marks a def of the file named `new`.
    #
    # @param node [Prism::Node]
    # @param names [Array<Symbol>] the skip calls and the file's skip defs.
    # @param found [Set<Symbol>] the names so far.
    # @return [Set<Symbol>]
    def self.load_time_skip_arguments(node, names, found = Set.new)
      return found if node.is_a?(Prism::DefNode)

      if node.is_a?(Prism::CallNode) && names.include?(node.name) && node.arguments
        stack = [node.arguments]
        while (inner = stack.pop)
          next if inner.is_a?(Prism::BlockNode) || inner.is_a?(Prism::LambdaNode)

          found << inner.name if inner.is_a?(Prism::CallNode)
          stack.concat(inner.compact_child_nodes)
        end
      end
      node.compact_child_nodes.each { |child| load_time_skip_arguments(child, names, found) }
      found
    end

    # Keeps hook defs unplaceable when the raw AST can define another method
    # with the same name and source line. Count all defs, including bodies that
    # SubjectVisitor does not select, and Ruby's explicit method creators (see
    # {.created_method_locations}). Indirect callable bodies may come from any
    # block or lambda in this file, including a stored hook block. An unknown
    # creator name blocks only those possible source lines. Instance and
    # singleton definitions can both reach singleton-class hosts, so their
    # shared name and line are ambiguous too. Run before `only` so selecting
    # one subject cannot hide a collision.
    #
    # @param subjects [Array<Mutineer::Subject>] subjects from one source file.
    # @param program [Prism::ProgramNode] the complete parsed file.
    # @return [void]
    def self.exclude_ambiguous_hook_defs!(subjects, program)
      return unless subjects.any?(&:reload_hook_call)

      counts = Hash.new(0)
      body_lines = Set.new
      indirect_names = Set.new
      nodes = [program]
      while (node = nodes.pop)
        nodes.concat(node.compact_child_nodes)
        if node.is_a?(Prism::LambdaNode) || node.is_a?(Prism::BlockNode)
          body_lines << node.location.start_line
        end
        location = if node.is_a?(Prism::DefNode)
                     [node.location.start_line, [node.name]]
                   elsif node.is_a?(Prism::CallNode)
                     created_method_locations(node)
                   end
        next unless location

        line, names = location
        if line
          names.each { |name| counts[[line, name]] += 1 }
        else
          names.each { |name| indirect_names << name }
        end
      end
      indirect_names.each { |name| body_lines.each { |line| counts[[line, name]] += 1 } }
      subjects.each do |subject|
        line = subject.def_node.location.start_line
        subject.reload_hook_call = nil if counts[[line, subject.name]] > 1 || counts[[line, nil]].positive?
      end
    end
    private_class_method :exclude_ambiguous_hook_defs!

    # The source line and names Ruby assigns to explicit method creators. A
    # block-defined method starts at the block opening and a literal lambda at
    # its arrow. A positional callable takes precedence over a supplied block.
    # Other positional bodies and block passes have an indirect source: the
    # caller checks possible block/lambda lines instead of the call line.
    # An attribute method starts at the message token, not its receiver line.
    # Literal symbol and string names are exact. A dynamic name, splat, or attr
    # writer flag may name any method on that line, represented by nil.
    #
    # @param node [Prism::CallNode] call to inspect.
    # @return [Array, nil] source line and names (a nil line means an indirect
    #   callable body), or nil for a call outside this built-in family.
    def self.created_method_locations(node)
      arguments = node.arguments&.arguments || []
      case node.name
      when :define_method, :define_singleton_method
        body = arguments[1] || node.block
        body = body.expression if body.is_a?(Prism::BlockArgumentNode)
        line = body.location.start_line if body.is_a?(Prism::BlockNode) || body.is_a?(Prism::LambdaNode)
        return [line, [literal_method_name(arguments.first)]]
      when :attr_reader, :attr_writer, :attr_accessor, :attr
        mode = { attr_reader: :reader, attr_writer: :writer, attr_accessor: :both, attr: :reader }.fetch(node.name)
        if node.name == :attr && arguments.size == 2 &&
           (arguments.last.is_a?(Prism::TrueNode) || arguments.last.is_a?(Prism::FalseNode))
          mode = arguments.last.is_a?(Prism::TrueNode) ? :both : :reader
          arguments = arguments.first(1)
        end
        names = arguments.flat_map do |argument|
          name = literal_method_name(argument)
          next [nil] unless name

          case mode
          when :reader then [name]
          when :writer then [:"#{name}="]
          else [name, :"#{name}="]
          end
        end
        [node.message_loc.start_line, names]
      end
    end
    private_class_method :created_method_locations

    # A literal method name, or nil when it depends on a runtime value.
    #
    # @param node [Prism::Node, nil] name argument.
    # @return [Symbol, nil]
    def self.literal_method_name(node)
      node.unescaped.to_sym if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
    end
    private_class_method :literal_method_name

    # The call statements that run each time the file loads, in order: each one
    # sits in the file's top-level statements or in a `module` or `class` body
    # reached only through such statements. A call under any `if`, `unless`,
    # `case`, `&&`, `rescue` or loop, an assignment, an argument, a def or a block
    # is not on this path. A file with a `return` outside any def or block may
    # stop before a call, so it has none (#297).
    #
    # @param program [Prism::ProgramNode] the parsed file.
    # @return [Set<Prism::CallNode>] compared by identity.
    def self.plain_path_calls(program)
      calls = Set.new.compare_by_identity
      return calls if top_level_return?(program)

      bodies = [program.statements]
      while (body = bodies.pop)
        body.body.each do |node|
          calls << node if node.is_a?(Prism::CallNode)
          bodies << node.body if (node.is_a?(Prism::ModuleNode) || node.is_a?(Prism::ClassNode)) &&
                                 node.body.is_a?(Prism::StatementsNode)
        end
      end
      calls
    end
    private_class_method :plain_path_calls

    # True when the node holds a `return` that is not inside a def, a block or a
    # lambda, so loading the file can stop early.
    #
    # @param node [Prism::Node] node to search.
    # @return [Boolean]
    def self.top_level_return?(node)
      return true if node.is_a?(Prism::ReturnNode)
      return false if node.is_a?(Prism::DefNode) || node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)

      node.compact_child_nodes.any? { |child| top_level_return?(child) }
    end
    private_class_method :top_level_return?

    # Walks an AST, maintaining a namespace stack, emitting Subjects.
    # Nested inside Project to signal its private role.
    class SubjectVisitor < Prism::Visitor
      # Calls whose block is the body of the class they build: receiver name => method.
      CLASS_BUILDERS = { "Data" => :define, "Struct" => :new, "Class" => :new, "Module" => :new }.freeze

      # ActiveSupport::Concern calls whose block another module or class runs (see {#concern_block}).
      CONCERN_BLOCKS = %i[class_methods included prepended].freeze

      # Calls whose first argument names a method they reach (see {#placeable_hook}).
      NAME_TAKERS = %i[method instance_method send public_send __send__].freeze

      # A constant name, or a path of them; Ruby allows Unicode in both.
      CONSTANT_PATH = /\A[[:upper:]][[:word:]]*(?:::[[:upper:]][[:word:]]*)*\z/

      # A name that reads like a constant name but may not be one (#216). It is
      # the singleton class name of a `class << self` opened inside a def or a
      # block that does not build a class, or built on a written path or
      # `#<anonymous>` (`#<Class:Foo::X>` from `class Foo::X` inside `class << self`);
      # or the `X` of `module self::X` or `self::X = ...` in a def or a block. The segment carries that mark (see
      # {#singleton_name}, {#with_namespace}, {#assigned_owner}), and `scope`, the
      # def or block whose `self` the name is under, or a new object when unknown.
      class WrittenName < String
        # @return [Object] the def or block node whose `self` the name is under.
        attr_reader :scope

        # @param name [String] the name as built.
        # @param scope [Object] the def or block node whose `self` the name is under.
        def initialize(name, scope = Object.new)
          super(name)
          @scope = scope
        end
      end

      attr_reader :subjects

      # Builds a subject visitor.
      #
      # @param file [String] source file path being visited.
      # @param plain_calls [Set<Prism::CallNode>] the file's call statements on a
      #   plain path (see {Project.plain_path_calls}); only these hook calls can be placed.
      # @param unkept [Set<Symbol>] the constants reload does not keep
      #   (see {Project.unkept_constant_names}); a def in a kept value that
      #   does not run again ({Project.kept_constant_write?} and not
      #   {Project.reopened_write?}) is {Subject#not_reloaded}.
      # @param after_load [Array<Prism::Node>] the constant `||=` writes the
      #   load does not run (see {Project.deferred_or_writes}); their values
      #   are not {Subject#not_reloaded} for being a `||=` (#615).
      # @param return_offset [Integer, nil] the start of a top-level
      #   `return if defined?(X)` ({Project.guard_return_offset}); each def
      #   from there on is {Subject#not_reloaded} (#573).
      def initialize(file, plain_calls = Set.new, unkept = Set.new, after_load = [], return_offset = nil)
        @file = file
        @return_offset = return_offset
        @plain_calls = plain_calls
        @unkept = unkept
        @after_load = Set.new.compare_by_identity.merge(after_load)
        @namespace_stack = []
        @lexical_stack = [] # class/module names as written, `::X` kept (#145)
        @subjects = []
        @singleton_depth = 0
        @module_function_active = false # bareword `module_function` seen in this module body
        @module_function_names = []     # [module key, name] from `module_function :a` / `module_function def` (#98)
        @subject_keys = []              # the module key of each subject, by index
        @body = Object.new              # identifies the class/module body or builder block being visited
        @block_owner = nil
        @block_namespace = nil
        @owner_unknown = false
        @assigned = nil
        @singleton_cref = nil # the singleton class name, in a builder block inside `class << self`
        @namespace_unknown = false # the namespace is under a singleton class (#208) or a block's `self` (#229)
        @anonymous_block = false   # inside a builder block not assigned to a constant
        @self_unknown = false      # inside a def or a block that is not a builder, so `self` is not the namespace
        @self_scope = nil          # the def or block whose `self` the code runs with
        @singleton_uncertain = false # the open `class << self` was inside a def or a non-builder block
        @concern_modules = Set.new   # the {#module_key} of each module that ran `extend ActiveSupport::Concern`
        @hook_block = false          # inside a concern's `included` or `prepended` block (see {#hook_block?})
        @enclosing_subject = nil     # the subject of the def being visited, for a nested def (#290)
        @hook_call = nil             # that block's call node, when reload can place its defs (see {#placeable_hook})
        @hook_uses = Set.new         # the names that block calls outside its def bodies
        @in_superclass_block = false # inside a class statement's superclass expression (#492)
        @not_reloaded = false        # inside code a second load does not run (#503, #529)
        super()
      end

      # Promote `module_function :name` / `module_function def name` subjects to
      # singleton after the full walk — the naming call may appear before or after
      # the def, so it can't be decided at visit_def_node time (#20). Only methods
      # of the module that made the call are promoted (#98), matched by {#module_key}.
      #
      # @return [void]
      def promote_module_functions!
        return if @module_function_names.empty?

        named = @module_function_names.to_set
        @subjects.each_with_index do |s, i|
          next unless named.include?([@subject_keys[i], s.name])

          s.singleton = true
          s.reload_hook_call = nil # a module function has a second, private copy no hook def placement makes
        end
      end

      # Visits class nodes and tracks namespace nesting. A def inside the
      # superclass expression (`class X < Struct.new(:a) do ... end`) is marked
      # {Subject#in_superclass_block}: a reload keeps the live superclass, so
      # that block does not run again (#492).
      #
      # @param node [Prism::ClassNode] class node.
      # @return [void]
      def visit_class_node(node)
        with_namespace(node.constant_path) do
          visit(node.constant_path)
          if node.superclass
            saved = @in_superclass_block
            @in_superclass_block = true
            begin
              visit(node.superclass)
            ensure
              @in_superclass_block = saved
            end
          end
          visit(node.body) if node.body
        end
      end

      # Visits module nodes and tracks namespace nesting.
      #
      # @param node [Prism::ModuleNode] module node.
      # @return [void]
      def visit_module_node(node)
        with_namespace(node.constant_path) { super }
      end

      # Track `module_function` so its methods are recorded as singletons (#20) —
      # the called form is the singleton method on the module object. Bareword
      # `module_function` flips all SUBSEQUENT defs in this body; the argument
      # forms (`:sym`, `def`) name methods promoted after the walk. A builder
      # block's defs belong to the class it builds; one not assigned to a
      # constant has no name, so its subjects are marked `owner_unknown`, and a
      # `module_function :name` in it promotes nothing. Elsewhere it promotes the
      # methods of the same module, matched by {#module_key}. A module that runs
      # `extend ActiveSupport::Concern` is a concern from then on in this file. A
      # `class_methods` block in its body (see {#concern_block}) is visited like a
      # builder block that builds the module's `ClassMethods`, so its defs belong to
      # that module (#252). The defs in any other such block have their owner unknown.
      #
      # @param node [Prism::CallNode] call node.
      # @return [void]
      def visit_call_node(node)
        if %i[public private protected].include?(node.name) && node.receiver.nil? && node.arguments.nil?
          @module_function_active = false # without arguments, Ruby goes back to instance methods
        end
        if node.name == :module_function && node.receiver.nil?
          args = node.arguments&.arguments || []
          if args.empty?
            @module_function_active = true
          elsif !@anonymous_block
            args.each do |arg|
              @module_function_names << [module_key, arg.value.to_sym] if arg.is_a?(Prism::SymbolNode)
              @module_function_names << [module_key, arg.name] if arg.is_a?(Prism::DefNode)
            end
          end
        end
        if node.name == :extend && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) &&
           !@self_unknown && @singleton_depth.zero?
          args = node.arguments&.arguments || []
          concern = args.any? { |arg| arg.slice.delete_prefix("::") == "ActiveSupport::Concern" }
          @concern_modules << module_key if concern
        end
        case concern_block(node)
        when :owner_unknown
          hook = hook_block?(node)
          return preserving_scope do
            @hook_block ||= hook
            @hook_call, @hook_uses = placeable_hook(node) if hook
            @owner_unknown = true
            super
          end
        when :class_methods
          owner = named_owner((@block_namespace || @namespace_stack) + ["ClassMethods"])
          anonymous = false
        else
          return super unless builds_class?(node)

          anonymous = !@assigned&.first.equal?(node)
          owner = anonymous ? [nil, @namespace_stack, true] : @assigned.last
        end
        with_block_owner(owner, anonymous) do
          @self_scope = node.block
          super
        end
      end

      # A block that does not build a class may run with any `self` (`class_eval`,
      # `instance_eval`, a callback), so a `class << self` in it names a singleton
      # class Mutineer cannot be sure of (#216). A lambda is treated the same.
      #
      # @param node [Prism::BlockNode, Prism::LambdaNode] block or lambda node.
      # @return [void]
      def visit_block_node(node)
        return super if node.equal?(@self_scope) # a builder block

        saved_self = [@self_unknown, @self_scope]
        @self_unknown = true
        @self_scope = node
        super
        @self_unknown, @self_scope = saved_self
      end
      alias visit_lambda_node visit_block_node

      # Names the class a builder block assigned to this constant builds (see {#builds_class?}).
      #
      # `=`, `||=` and `&&=` store the class, so each names it; `+=` stores what `+`
      # returns, so its builder is left unnamed. A kept builder constant that
      # reload keeps without running its block again marks each def in its value
      # {Subject#not_reloaded} (#503, #528); one whose block runs again
      # ({Project.reopened_write?}) does not. So does a constant `||=`: the first
      # load set the constant, so a second load skips the value (#529). A `||=`
      # the load does not run ({Project.deferred_or_writes}) marks nothing (#615).
      #
      # @param node [Prism::ConstantWriteNode, Prism::ConstantPathWriteNode, Prism::ConstantOrWriteNode,
      #   Prism::ConstantAndWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode]
      #   constant assignment.
      # @return [void]
      def visit_constant_write_node(node)
        saved_kept = @not_reloaded
        if (node.is_a?(Prism::ConstantOrWriteNode) || node.is_a?(Prism::ConstantPathOrWriteNode)) &&
           !@after_load.include?(node)
          @not_reloaded = true
        end
        if Project.kept_constant_write?(node, @unkept) && !Project.reopened_write?(node, @unkept)
          @not_reloaded = true
        end
        call = assigned_value(node.value)
        return super unless builds_class?(call)

        saved = @assigned
        @assigned = [call, assigned_owner(node)]
        begin
          super
        ensure
          @assigned = saved
        end
      ensure
        @not_reloaded = saved_kept
      end
      alias visit_constant_path_write_node visit_constant_write_node
      alias visit_constant_or_write_node visit_constant_write_node
      alias visit_constant_and_write_node visit_constant_write_node
      alias visit_constant_path_or_write_node visit_constant_write_node
      alias visit_constant_path_and_write_node visit_constant_write_node

      # Marks each def in the code a guard skips once `X` is defined
      # {Subject#not_reloaded} ({Project.guard_skipped}): the statements of
      # `unless defined?(X)`, the `else` of `if defined?(X)`, the right side
      # of `defined?(X) || ...`, when that code writes or opens `X` (#529,
      # #573). The first load defined `X`, so a second load skips that code.
      # The predicate and the other branch are visited as usual. The walk names
      # no Prism field that differs between Prism 1 and Prism 2.
      #
      # @param node [Prism::UnlessNode, Prism::IfNode, Prism::OrNode, Prism::AndNode] the guard.
      # @return [void]
      def visit_unless_node(node)
        skipped = Project.guard_skipped(node)
        return super unless skipped

        saved = @not_reloaded
        begin
          node.compact_child_nodes.each do |child|
            @not_reloaded = saved || child.equal?(skipped)
            visit(child)
          end
        ensure
          @not_reloaded = saved
        end
      end
      alias visit_if_node visit_unless_node
      alias visit_or_node visit_unless_node
      alias visit_and_node visit_unless_node

      # Marks each def in the value of an instance, class or global variable
      # `||=` {Subject#not_reloaded}, at any depth, inside a def body too
      # (#573): the variable can live across the load, and reload cannot know
      # whether code set it before the mutant load, so a second load may skip
      # the value. `H[:k] ||=`, `x.y ||=` and a local variable are not marked.
      #
      # @param node [Prism::InstanceVariableOrWriteNode, Prism::ClassVariableOrWriteNode,
      #   Prism::GlobalVariableOrWriteNode] the write.
      # @return [void]
      def visit_instance_variable_or_write_node(node)
        saved = @not_reloaded
        @not_reloaded = true
        begin
          super
        ensure
          @not_reloaded = saved
        end
      end
      alias visit_class_variable_or_write_node visit_instance_variable_or_write_node
      alias visit_global_variable_or_write_node visit_instance_variable_or_write_node

      # Methods inside `class << self` are class methods of the enclosing
      # namespace, but their def nodes have no receiver — track the singleton
      # context so they're recorded as singleton (so redefine targets the
      # singleton_class, not instances). `class << some_other_obj` can't be
      # represented against the namespace, so its defs are skipped (not recursed).
      #
      # @param node [Prism::SingletonClassNode] singleton-class node.
      # @return [void]
      def visit_singleton_class_node(node)
        return unless node.expression.is_a?(Prism::SelfNode)

        @singleton_depth += 1
        saved_active = @module_function_active
        saved_uncertain = @singleton_uncertain
        @singleton_uncertain ||= @self_unknown # `self` here may be another object (#216)
        super
        @module_function_active = saved_active # a visibility call in here is not the module body's
        @singleton_uncertain = saved_uncertain
        @singleton_depth -= 1
      end

      # Records a discovered method definition.
      #
      # @param node [Prism::DefNode] method definition node.
      # @return [void]
      def visit_def_node(node)
        subject = Subject.new(
          file: @file,
          namespace: (@block_namespace || @namespace_stack).dup,
          lexical: @lexical_stack.dup,
          block_owner: @block_owner,
          owner_unknown: @owner_unknown,
          hook_block: @hook_block,
          reload_hook_call: reload_hook_call_for(node),
          in_superclass_block: @in_superclass_block,
          not_reloaded: @not_reloaded || (!@return_offset.nil? && node.location.start_offset >= @return_offset),
          calls_define_callbacks: false, # set by Project.mark_callback_definers!
          makes_load_time_skip: false,   # set by Project.mark_callback_definers!
          name: node.name,
          singleton: !node.receiver.nil? || @singleton_depth.positive? || @module_function_active,
          def_node: node,
          enclosing_subject: @enclosing_subject
        )
        @subjects << subject
        @subject_keys << module_key
        saved_active = @module_function_active
        saved_self = [@self_unknown, @self_scope, @enclosing_subject]
        @self_unknown = true # `self` in a method body is the receiver it is called on
        @self_scope = node
        @enclosing_subject = subject
        super
        @module_function_active = saved_active # a visibility call in a method body runs only when it is called
        @self_unknown, @self_scope, @enclosing_subject = saved_self
      end

      private

      # The module a `module_function` call and a def are matched by: its joined
      # namespace, so a module reopened later in the file matches (#216), and
      # `module A::B` matches nested `module A; module B`. An unknown owner that an
      # anonymous builder block owns, or whose name has no {WrittenName} segment
      # and is not built only from constant names (see {#named_segment?}), may be
      # shared by another module, so it is matched only within this body (#208).
      # Otherwise a name with a {WrittenName}
      # segment is matched by that segment's scope and text, so openings under one
      # `self` match each other, but not those under another, whether the owner is
      # known or not (#229).
      #
      # @return [String, Object]
      def module_key
        namespace = @block_namespace || @namespace_stack
        written = written?(namespace)
        return @body if @owner_unknown && (@anonymous_block || !written && !namespace.all? { |s| named_segment?(s) })
        return namespace.join("::") unless written

        namespace.map { |s| s.is_a?(WrittenName) ? "#{s.scope.object_id}:#{s}" : s }.join("::")
      end

      # True when any segment of the namespace is a {WrittenName}.
      #
      # @param namespace [Array<String>] namespace segments.
      # @return [Boolean]
      def written?(namespace)
        namespace.any?(WrittenName)
      end

      # True when a namespace segment is a constant name, or a singleton class
      # (`#<Class:App::M>`) of constant names. A written path or `#<anonymous>` is
      # not, nor is a singleton class name built on one ({WrittenName}).
      #
      # @param segment [String] namespace segment.
      # @return [Boolean]
      def named_segment?(segment)
        !segment.is_a?(WrittenName) && segment.gsub(/#<Class:|>/, "").match?(CONSTANT_PATH) &&
          (segment.start_with?("#<Class:") || !segment.include?("::"))
      end

      # Runs the block with `path` pushed as the current namespace. A
      # root-anchored path (`module ::X` / `class ::X`) names the top-level X,
      # not X nested in the enclosing scope, so the namespace restarts there.
      # Bareword `module_function` state does not cross a class or module
      # boundary: each body starts without it, and the outer state returns after.
      # A class or module `X` opened inside `class << self`, even within a builder
      # block there, is a constant of the singleton class, which has no constant
      # path. It and everything nested in it is named under `#<Class:...>` with
      # its owner unknown (#208), and its body defines instance methods again.
      # A compact `Foo::X` or a top-level `::X` there is named as written, and
      # its owner is unknown too: redefine reopens the lexical chain without the
      # singleton class, so constants the body looks up through it would not resolve.
      # A `self::X` in any block is under the block's `self`, not the namespace
      # around the block (#229). In a builder block that is the built class, so
      # it is named under the builder's constant; in any other block (`class_eval`,
      # a callback) `self` may be any object, so it is named under the innermost
      # enclosing builder's constant, or else the enclosing namespace. Either way
      # the last segment is a {WrittenName}, and it and everything nested in it
      # has its owner unknown. Redefine reopens the lexical chain (`module Outer;
      # module X`), which never reaches the block's `self`; reopening X through
      # its constant with `class_eval`, as for `self::X = ...` in a builder block,
      # would drop X from `Module.nesting`, so constants its body looks up would not resolve.
      #
      # @param path [Prism::Node] the class/module constant path.
      # @yield the class or module body visit.
      # @return [void]
      def with_namespace(path)
        preserving_scope do
          name = extract_constant_name(path)
          root = root_anchored?(path)
          in_singleton = !@singleton_cref.nil? || @singleton_depth.positive?
          self_in_block = !in_singleton && !root && self_rooted?(path) && (!@block_namespace.nil? || @self_unknown)
          @namespace_stack =
            if root then [name]
            elsif in_singleton then path.is_a?(Prism::ConstantPathNode) ? [path.slice] : [singleton_name, name]
            elsif self_in_block then (@block_namespace || @namespace_stack) + [WrittenName.new(name, @self_scope)]
            else @namespace_stack + [name]
            end
          @lexical_stack += [root ? "::#{name}" : name]
          @module_function_active = false
          @block_owner = @block_namespace = @hook_call = nil
          # redefine reopens the lexical chain, which does not pass through the block's `self`
          @namespace_unknown = @owner_unknown = in_singleton || self_in_block || @namespace_unknown
          @singleton_depth = 0
          @singleton_cref = nil
          @anonymous_block = @self_unknown = @singleton_uncertain = false
          @body = Object.new
          yield
        end
      end

      # Visitor state a class/module body or builder block sets for what it contains.
      SCOPE_STATE = %i[@namespace_stack @lexical_stack @module_function_active @block_owner @block_namespace
                       @owner_unknown @singleton_depth @singleton_cref @namespace_unknown @anonymous_block @body
                       @self_unknown @self_scope @singleton_uncertain @hook_block @hook_call @hook_uses].freeze

      # Runs the block and then restores every {SCOPE_STATE} variable, so a
      # nested body's state never leaks out of it.
      #
      # @yield the nested visit.
      # @return [void]
      def preserving_scope
        saved = SCOPE_STATE.map { |name| instance_variable_get(name) }
        yield
      ensure
        SCOPE_STATE.zip(saved) { |name, value| instance_variable_set(name, value) }
      end

      # Resolves the constant an assignment writes the way Ruby does. `X` is in the
      # current namespace, `::X` and a path at the top level start from Object, and
      # `self::X` is under the current class (the built class inside a builder
      # block). In a block that does not build a class, `self` may be any object,
      # so `self::X` there has its owner unknown (#229). Any other path is
      # looked up at run time, so its owner is unknown
      # and the subject is named as written. Lexically inside `class << self`,
      # even within a builder block there, the constant belongs to the singleton
      # class, which has no constant path, so its owner is unknown too, as is
      # `X` or `self::X` in a class or module opened there (#208). A `::X` there
      # is named `X`, still unknown (see {#with_namespace}).
      #
      # @param node [Prism::Node] constant assignment.
      # @return [Array(String, Array<String>, Boolean)] owner, namespace, unknown.
      def assigned_owner(node)
        if @singleton_cref || @singleton_depth.positive?
          written = node.respond_to?(:target) ? node.target.slice : node.name.to_s
          return [nil, written.start_with?("::") ? [written.delete_prefix("::")] : [singleton_name, written], true]
        end
        unless node.respond_to?(:target)
          namespace = @namespace_stack + [node.name.to_s]
          return @namespace_unknown ? [nil, namespace, true] : named_owner(namespace)
        end

        names = []
        path = node.target
        while path.is_a?(Prism::ConstantPathNode)
          names.unshift(path.name.to_s)
          path = path.parent
        end
        # see {#with_namespace}; in a builder block too, so a later `module self::X` there matches it
        if path.is_a?(Prism::SelfNode) && (@self_unknown || @block_namespace)
          names[0] = WrittenName.new(names[0], @self_scope)
        end
        if path.is_a?(Prism::SelfNode) && (@self_unknown || @namespace_unknown && !@anonymous_block)
          return [nil, (@block_namespace || @namespace_stack) + names, true]
        end

        base =
          case path
          when nil then []
          when Prism::SelfNode then @block_namespace || @namespace_stack unless @owner_unknown
          when Prism::ConstantReadNode then [path.name.to_s] if @namespace_stack.empty?
          end
        return [nil, [node.target.slice], true] unless base

        @namespace_unknown ? [nil, base + names, true] : named_owner(base + names)
      end

      # Names the singleton class that owns the constants written here: `class << self`
      # opens that of the current class (the built class inside a builder block),
      # and a builder block inside `class << self` keeps the enclosing one. A block
      # not assigned to a constant builds a class with no name, written `#<anonymous>`.
      # Each nested `class << self` opens the singleton class of the one around it.
      # A name built on a written path or `#<anonymous>`, or opened where `self` may
      # be another object (in a def or a non-builder block), is a {WrittenName} (see {#module_key}).
      #
      # @return [String] e.g. `#<Class:App>`, or `#<Class:#<Class:App>>` two deep.
      def singleton_name
        return @singleton_cref unless @singleton_depth.positive?

        base = @anonymous_block ? @namespace_stack + ["#<anonymous>"] : @block_namespace || @namespace_stack
        name = @singleton_depth.times.reduce(base.join("::")) { |inner, _| "#<Class:#{inner}>" }
        named = !@singleton_uncertain && (@owner_unknown ? base.all? { |s| named_segment?(s) } : !written?(base))
        named ? name : WrittenName.new(name)
      end

      # The owner for a resolved namespace, root-anchored so the redefine
      # wrapper loads onto that constant from any nesting.
      #
      # @param namespace [Array<String>] resolved namespace.
      # @return [Array(String, Array<String>, Boolean)]
      def named_owner(namespace)
        ["::#{namespace.join("::")}", namespace, false]
      end

      # The value an assignment stores: the last statement inside parentheses or a
      # `begin` without `rescue`, which Ruby returns from them.
      #
      # @param node [Prism::Node] assigned expression.
      # @return [Prism::Node, nil]
      def assigned_value(node)
        loop do
          body =
            case node
            when Prism::ParenthesesNode then node.body
            when Prism::BeginNode then node.statements unless node.rescue_clause
            end
          return node unless body

          node = body.is_a?(Prism::StatementsNode) ? body.body.last : body
        end
      end

      # True when the node is `Data.define`, `Struct.new`, `Class.new` or `Module.new` with a block.
      #
      # @param node [Prism::Node, nil] node.
      # @return [Boolean]
      def builds_class?(node)
        node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode) &&
          CLASS_BUILDERS[node.receiver&.slice&.delete_prefix("::")] == node.name
      end

      # Sorts an ActiveSupport::Concern block by where redefine can load its defs.
      # ActiveSupport evaluates a `class_methods` block in the module's `ClassMethods`,
      # which it extends onto every includer, so the test calls `Includer.name` on
      # that module's method, not on the concern (#252). In a class or module body,
      # or a builder block, with a known owner, that module is `<namespace>::ClassMethods`.
      # The block keeps the lexical scope, so redefine reopens the concern's chain and
      # loads the mutant with `::Concern::ClassMethods.class_eval`. In a def, a block
      # that does not build a class (Rails' `concerning :Name do`), `class << self`, or
      # under an owner no constant names (an unassigned `Module.new`), no constant here
      # names that `ClassMethods`. ActiveSupport evaluates an `included` or `prepended`
      # block in each includer, which no constant names either. The call has no
      # receiver or `self`, no arguments, and a block.
      #
      # Another library can define methods with these names and run the block in
      # the module itself. So a `class_methods` block counts only in a module that ran
      # `extend ActiveSupport::Concern` earlier in this file, in this body or an earlier
      # one ({#module_key}). Any other block with these names is unplaceable: guessing
      # its owner would load a mutant where the tests never call it.
      #
      # @param node [Prism::CallNode] call node.
      # @return [Symbol, nil] `:class_methods` when redefine can name the module,
      #   `:owner_unknown` for any other Concern block, or nil for any other call.
      def concern_block(node)
        return unless CONCERN_BLOCKS.include?(node.name) && node.arguments.nil? && node.block.is_a?(Prism::BlockNode)
        return unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)
        placeable = node.name == :class_methods && !@self_unknown && @singleton_depth.zero? && !@owner_unknown &&
                    @concern_modules.include?(module_key)
        placeable ? :class_methods : :owner_unknown
      end

      # True for an `included` or `prepended` block of a module that ran `extend
      # ActiveSupport::Concern` earlier in this file (see {#concern_block}).
      # ActiveSupport runs the block only when a class first includes or prepends
      # the concern, so loading the file again stores the new block but never
      # runs it in a class that already has the concern (#256). Reload can still
      # place a def that sits directly in such a block (see {#placeable_hook} and
      # {#reload_hook_call_for}, #297); anything else the block defines, a nested
      # class or a builder block included, stays as the original wrote it.
      #
      # @param node [Prism::CallNode] a call {#concern_block} sorted as a concern block.
      # @return [Boolean]
      def hook_block?(node)
        %i[included prepended].include?(node.name) && @concern_modules.include?(module_key)
      end

      # The hook call and the names its block calls outside its def bodies, when
      # reload can place the block's defs (#297), else nil and an empty set. The
      # call must be on a plain path ({Project.plain_path_calls}), so the statement
      # the mutant file adds before it runs exactly when the call runs. An alias in
      # the block keeps the original body, so a block with any `alias` or
      # `alias_method` places nothing. The names come from bare calls, `self.`
      # calls and the name given to `method`, `instance_method`, `send`,
      # `public_send` or `__send__`, in every nested block and lambda too:
      # discovery cannot tell a block that runs at once from one that runs
      # later. A name such a call computes at runtime places nothing.
      #
      # @param node [Prism::CallNode] the hook call.
      # @return [Array(Prism::CallNode, Set<Symbol>), Array(nil, Set<Symbol>)]
      def placeable_hook(node)
        uses = Set.new
        return [nil, uses] unless @plain_calls.include?(node)

        nodes = [node.block.body].compact
        while (current = nodes.pop)
          next if current.is_a?(Prism::DefNode)
          return [nil, Set.new] if current.is_a?(Prism::AliasMethodNode)

          if current.is_a?(Prism::CallNode) && (current.receiver.nil? || current.receiver.is_a?(Prism::SelfNode))
            return [nil, Set.new] if current.name == :alias_method

            uses << current.name
            if NAME_TAKERS.include?(current.name) && (name_arg = current.arguments&.arguments&.first)
              # A runtime name may be any def in the block.
              return [nil, Set.new] unless name_arg.is_a?(Prism::SymbolNode) || name_arg.is_a?(Prism::StringNode)

              uses << name_arg.unescaped.to_sym
            end
          end
          nodes.concat(current.compact_child_nodes)
        end
        [node, uses]
      end

      # The hook call of the block this def sits in directly, when reload can
      # place the def (#297), else nil. The def must be in the block itself, or
      # in its `class << self` without a receiver: not in a def, a nested class
      # or module, or another block. `module_function` gives the def a second,
      # private copy, and a name the block itself uses kept the original's
      # result, so neither is placeable. An explicit receiver other than `self`
      # can be bound only inside the hook, which the extracted def does not keep.
      #
      # @param node [Prism::DefNode] the def being recorded.
      # @return [Prism::CallNode, nil]
      def reload_hook_call_for(node)
        return unless @hook_call && @self_scope.equal?(@hook_call.block) && !@module_function_active
        return if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
        return if @singleton_depth > 1 || (@singleton_depth == 1 && node.receiver)
        return if @hook_uses.include?(node.name)

        @hook_call
      end

      # Runs the block with the defs it visits owned by the class a builder block builds.
      # The block body defines instance methods of that class, even inside `class << self`,
      # but its constants still land where the enclosing `class << self` puts them.
      #
      # @param owner [Array(String, Array<String>, Boolean)] the owner as written, its namespace,
      #   and whether that name is unknown.
      # @param anonymous [Boolean] true when the block is not assigned to a constant.
      # @yield the builder call visit.
      # @return [void]
      def with_block_owner(owner, anonymous)
        preserving_scope do
          @singleton_cref = singleton_name if @singleton_depth.positive?
          @block_owner, @block_namespace, @owner_unknown = owner
          @anonymous_block = anonymous
          @self_unknown = @singleton_uncertain = false
          @module_function_active = false
          @singleton_depth = 0
          @body = Object.new
          yield
        end
      end

      # True when a constant path starts with `self` (e.g. `self::X`).
      #
      # @param node [Prism::Node] constant path node.
      # @return [Boolean]
      def self_rooted?(node)
        node = node.parent while node.is_a?(Prism::ConstantPathNode)
        node.is_a?(Prism::SelfNode)
      end

      # True when a constant path starts with `::` (e.g. `::X` or `::A::B`).
      #
      # @param node [Prism::Node] constant path node.
      # @return [Boolean]
      def root_anchored?(node)
        node = node.parent while node.is_a?(Prism::ConstantPathNode) && node.parent
        node.is_a?(Prism::ConstantPathNode)
      end

      # Extracts a constant name from a Prism constant node.
      #
      # @api private
      # @param node [Prism::Node] constant node.
      # @return [String, nil] constant name.
      def extract_constant_name(node)
        case node
        when Prism::ConstantReadNode
          node.name.to_s
        when Prism::ConstantPathNode
          [extract_constant_name(node.parent), node.name.to_s].compact.join("::")
        end
      end
    end
  end
end
