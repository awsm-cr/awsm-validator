# WebAssembly module and instruction validation support.
#
# Provides the validation `Context`, `TypeStack`, `ControlFrame`,
# `ControlStack`, and `Validator` entry points for type-checking WebAssembly
# modules according to the WebAssembly specification.
#
# ```
# mod = Awsm::AST::Module.new
# Awsm::Validation::Validator.validate(mod)
# ```
module Awsm::Validation
  # Validation context for type-checking WebAssembly functions and expressions.
  #
  # Tracks the module being validated, the active operand `TypeStack`, the
  # nested `ControlStack`, local variable types, and the expected function
  # return type.
  #
  # ```
  # mod = Awsm::AST::Module.new
  # ctx = Awsm::Validation::Context.new(
  #   mod,
  #   [Awsm::Types::ValueType::I32],
  #   Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32])
  # )
  # ctx.push_type(Awsm::Types::ValueType::I32)
  # ctx.pop_type(Awsm::Types::ValueType::I32)
  # ```
  # :nodoc:
  class Context
    # The module being validated.
    getter module : AST::Module

    # Type stack for tracking operand value types.
    getter type_stack : TypeStack

    # Control frame stack for tracking nested structured control flow.
    getter control_stack : ControlStack

    # Local variable types (function parameters followed by declared locals).
    getter locals : Array(Types::ValueType)

    # Expected return type of the current function.
    getter return_type : Types::ResultType

    # Creates a new validation context for a function or expression within `module`.
    #
    # Parameters:
    # - `module`: the `AST::Module` providing type, function, and global definitions.
    # - `locals`: ordered value types for parameters and local variables.
    # - `return_type`: expected `Types::ResultType` returned by the function.
    def initialize(@module, @locals, @return_type)
      @type_stack = TypeStack.new
      @control_stack = ControlStack.new
    end

    # Pushes a new control frame onto the control stack for a structured instruction.
    #
    # Resolves `block_type` into input and output `Types::ResultType`s. For
    # non-function frames, pops the input types from the operand stack before
    # recording the frame height and pushing the block's input types.
    #
    # Parameters:
    # - `kind`: the `ControlFrame::Kind` (`Block`, `Loop`, `If`, or `Function`).
    # - `block_type`: the `AST::BlockType` describing the block's signature.
    #
    # Returns `Nil`.
    def push_control(kind : ControlFrame::Kind, block_type : AST::BlockType) : Nil
      # Determine input and output types from block type
      inputs, outputs = resolve_block_type(block_type)

      # For nested blocks (not function), pop input types from stack
      # For function frames, the stack starts empty
      unless kind.function?
        pop_types(inputs)
      end

      # Create control frame
      frame = ControlFrame.new(
        kind: kind,
        start_types: inputs,
        end_types: outputs,
        height: @type_stack.size,
        unreachable: false
      )

      @control_stack.push(frame)

      # Push input types (they're available in the block)
      inputs.types.each { |t| @type_stack.push(t) }
    end

    # Pops the current control frame and verifies its expected result types.
    #
    # Validates that the top of the operand stack matches the frame's
    # `end_types`, truncates the operand stack back to the frame's entry height,
    # and pushes the frame's result types for the enclosing scope.
    #
    # Returns the popped `ControlFrame`.
    # Raises `Error::ValidationError` if the control stack is empty or
    # `Error::TypeMismatch` if the operand stack does not match `end_types`.
    def pop_control : ControlFrame
      raise Error::ValidationError.new("Control stack underflow") if @control_stack.empty?

      frame = @control_stack.pop

      # Check that stack has the right types
      pop_types(frame.end_types)

      # Reset stack to frame height
      @type_stack.truncate(frame.height)

      # Push result types
      frame.end_types.types.each { |t| @type_stack.push(t) }

      frame
    end

    # Marks the current control frame as unreachable and resets the type stack
    # to the frame's entry height.
    #
    # Used after unconditional control-flow transfers such as `unreachable`,
    # `br`, `br_table`, and `return` to enable polymorphic stack typing.
    #
    # Returns `Nil`.
    def mark_unreachable : Nil
      frame = @control_stack.peek
      frame.unreachable = true
      @type_stack.truncate(frame.height)
    end

    # Pushes a single operand `type` onto the operand type stack.
    #
    # Parameters:
    # - `type`: the `Types::ValueType` to push.
    #
    # Returns `Nil`.
    def push_type(type : Types::ValueType) : Nil
      @type_stack.push(type)
    end

    # Pops and returns the top operand type from the type stack.
    #
    # When the current control frame is marked unreachable and the stack is at
    # the frame's entry height, returns a placeholder `Types::ValueType::I32`
    # to satisfy polymorphic stack rules.
    #
    # Returns the popped `Types::ValueType`.
    # Raises `Error::ValidationError` on stack underflow in reachable code.
    def pop_type : Types::ValueType
      # Check if we're in unreachable code
      if !@control_stack.empty?
        frame = @control_stack.peek
        if frame.unreachable && @type_stack.size == frame.height
          # In unreachable code, we can pop any type
          return Types::ValueType::I32 # Arbitrary
        end
      end

      raise Error::ValidationError.new("Type stack underflow") if @type_stack.empty?
      @type_stack.pop
    end

    # Pops the top operand type and asserts that it matches `expected`.
    #
    # Parameters:
    # - `expected`: the required `Types::ValueType`.
    #
    # Returns `Nil`.
    # Raises `Error::TypeMismatch` if the popped type does not equal `expected`.
    def pop_type(expected : Types::ValueType) : Nil
      actual = pop_type
      unless actual == expected
        raise Error::TypeMismatch.new(expected.to_s, actual.to_s)
      end
    end

    # Pops and checks each value type in `types` in reverse stack order.
    #
    # Parameters:
    # - `types`: the `Types::ResultType` whose constituent types are verified.
    #
    # Returns `Nil`.
    # Raises `Error::TypeMismatch` or `Error::ValidationError` on mismatch or underflow.
    def pop_types(types : Types::ResultType) : Nil
      # Pop in reverse order
      types.types.reverse_each { |t| pop_type(t) }
    end

    # Pushes each value type in `types` onto the operand type stack in order.
    #
    # Parameters:
    # - `types`: the `Types::ResultType` whose types are pushed.
    #
    # Returns `Nil`.
    def push_types(types : Types::ResultType) : Nil
      types.types.each { |t| push_type(t) }
    end

    # Pops and returns any value type from the operand type stack without
    # checking against a specific expected type.
    #
    # Returns the popped `Types::ValueType`.
    def pop_any_type : Types::ValueType
      pop_type
    end

    # Looks up the function signature at type index `idx`.
    #
    # Alias for `#func_type`.
    #
    # Parameters:
    # - `idx`: zero-based index into the module's type section.
    #
    # Returns the `Types::FuncType` at `idx`.
    # Raises `Error::InvalidIndex` if `idx` is out of bounds.
    def type_at(idx : UInt32) : Types::FuncType
      func_type(idx)
    end

    # Looks up the function signature at type index `idx` in the module's type section.
    #
    # Parameters:
    # - `idx`: zero-based type index.
    #
    # Returns the `Types::FuncType` at `idx`.
    # Raises `Error::InvalidIndex` if `idx` exceeds the number of defined types.
    def func_type(idx : UInt32) : Types::FuncType
      raise Error::InvalidIndex.new("type", idx) if idx >= @module.types.size
      @module.types[idx]
    end

    # Looks up the function signature for function index `idx` (covering both
    # imported and locally defined functions).
    #
    # Parameters:
    # - `idx`: zero-based function index in the module's function index space.
    #
    # Returns the `Types::FuncType` of the referenced function.
    # Raises `Error::InvalidFunctionIndex` if `idx` is out of bounds.
    def function_type(idx : UInt32) : Types::FuncType
      import_count = @module.import_func_count

      if idx < import_count
        # It's an import
        import = @module.imports.select(&.kind.function?)[idx]
        # Find the import descriptor - we need to track this differently
        # For now, assume imports are in order
        type_idx = 0_u32 # This needs to be fixed to get actual type index
        func_type(type_idx)
      else
        # It's a defined function
        func_idx = idx - import_count
        raise Error::InvalidFunctionIndex.new(idx) if func_idx >= @module.functions.size
        type_idx = @module.function_types[func_idx]
        func_type(type_idx)
      end
    end

    # Looks up the value type of the local variable at index `idx`.
    #
    # Parameters:
    # - `idx`: zero-based local index (parameters first, then declared locals).
    #
    # Returns the `Types::ValueType` of the local.
    # Raises `Error::InvalidLocalIndex` if `idx` is out of bounds.
    def local_type(idx : UInt32) : Types::ValueType
      raise Error::InvalidLocalIndex.new(idx) if idx >= @locals.size
      @locals[idx]
    end

    # Looks up the global type for global index `idx` (covering both imported
    # and locally defined globals).
    #
    # Parameters:
    # - `idx`: zero-based global index in the module's global index space.
    #
    # Returns the `Types::GlobalType` of the referenced global.
    # Raises `Error::InvalidGlobalIndex` if `idx` is out of bounds.
    def global_type(idx : UInt32) : Types::GlobalType
      import_count = @module.import_global_count
      total = import_count + @module.globals.size.to_u32

      raise Error::InvalidGlobalIndex.new(idx) if idx >= total

      if idx < import_count
        # It's an import - need to extract global type
        # For now return a placeholder
        Types::GlobalType.new(Types::ValueType::I32, false)
      else
        @module.globals[idx - import_count].global_type
      end
    end

    # Resolve block type to input/output types
    private def resolve_block_type(block_type : AST::BlockType) : Tuple(Types::ResultType, Types::ResultType)
      case block_type.kind
      when .empty?
        {Types::ResultType.empty, Types::ResultType.empty}
      when .value_type?
        vt = block_type.value_type.not_nil!
        {Types::ResultType.empty, Types::ResultType.new([vt])}
      when .type_index?
        type_idx = block_type.type_index.not_nil!
        ft = func_type(type_idx)
        {ft.params, ft.results}
      else
        raise "Invalid block type kind"
      end
    end
  end

  # Operand type stack used during WebAssembly validation to track the types of
  # values currently on the abstract value stack.
  #
  # ```
  # stack = Awsm::Validation::TypeStack.new
  # stack.push(Awsm::Types::ValueType::I32)
  # stack.peek # => Awsm::Types::ValueType::I32
  # stack.pop  # => Awsm::Types::ValueType::I32
  # ```
  # :nodoc:
  class TypeStack
    @stack : Array(Types::ValueType)

    # Creates an empty `TypeStack`.
    def initialize
      @stack = [] of Types::ValueType
    end

    # Pushes `type` onto the top of the operand type stack.
    #
    # Parameters:
    # - `type`: the `Types::ValueType` to push.
    #
    # Returns `Nil`.
    def push(type : Types::ValueType) : Nil
      @stack << type
    end

    # Pops and returns the top `Types::ValueType` from the stack.
    #
    # Returns the popped `Types::ValueType`.
    # Raises `Error::ValidationError` if the stack is empty.
    def pop : Types::ValueType
      raise Error::ValidationError.new("Type stack underflow") if @stack.empty?
      @stack.pop
    end

    # Returns the top `Types::ValueType` without removing it from the stack.
    #
    # Returns the top `Types::ValueType`.
    # Raises `Error::ValidationError` if the stack is empty.
    def peek : Types::ValueType
      raise Error::ValidationError.new("Type stack underflow") if @stack.empty?
      @stack.last
    end

    # Returns the number of value types currently on the stack.
    def size : Int32
      @stack.size
    end

    # Returns `true` if the type stack contains no elements, `false` otherwise.
    def empty? : Bool
      @stack.empty?
    end

    # Truncates the type stack to at most `size` elements.
    #
    # Parameters:
    # - `size`: the target stack depth to retain from the bottom of the stack.
    #
    # Returns `Nil`.
    def truncate(size : Int32) : Nil
      @stack = @stack[0, size]
    end
  end

  # Control frame representing an active structured control construct (`block`,
  # `loop`, `if`, or `function`) during validation.
  #
  # ```
  # frame = Awsm::Validation::ControlFrame.new(
  #   kind: Awsm::Validation::ControlFrame::Kind::Block,
  #   start_types: Awsm::Types::ResultType.empty,
  #   end_types: Awsm::Types::ResultType.new([Awsm::Types::ValueType::I32]),
  #   height: 0
  # )
  # frame.kind # => Awsm::Validation::ControlFrame::Kind::Block
  # ```
  # :nodoc:
  class ControlFrame
    # Discriminant identifying the kind of structured control construct for a
    # `ControlFrame`.
    #
    # ```
    # kind = Awsm::Validation::ControlFrame::Kind::Loop
    # kind.loop? # => true
    # ```
    enum Kind
      Block
      Loop
      If
      Function
    end

    getter kind : Kind
    getter start_types : Types::ResultType
    getter end_types : Types::ResultType
    getter height : Int32
    property unreachable : Bool

    # Creates a new `ControlFrame`.
    #
    # Parameters:
    # - `kind`: the `Kind` of control construct.
    # - `start_types`: operand types expected upon entering (or branching to a loop).
    # - `end_types`: operand types produced upon exiting the frame.
    # - `height`: operand stack height when the frame was entered.
    # - `unreachable`: whether subsequent instructions in this frame are unreachable.
    def initialize(@kind, @start_types, @end_types, @height, @unreachable = false)
    end
  end

  # Stack of active `ControlFrame`s tracking nested WebAssembly structured
  # control constructs and label depths.
  #
  # ```
  # control_stack = Awsm::Validation::ControlStack.new
  # frame = Awsm::Validation::ControlFrame.new(
  #   Awsm::Validation::ControlFrame::Kind::Function,
  #   Awsm::Types::ResultType.empty,
  #   Awsm::Types::ResultType.empty,
  #   0
  # )
  # control_stack.push(frame)
  # control_stack.label(0_u32) # => frame
  # ```
  # :nodoc:
  class ControlStack
    @stack : Array(ControlFrame)

    # Creates an empty `ControlStack`.
    def initialize
      @stack = [] of ControlFrame
    end

    # Pushes a `ControlFrame` onto the top of the control stack.
    #
    # Parameters:
    # - `frame`: the `ControlFrame` to push.
    #
    # Returns `Nil`.
    def push(frame : ControlFrame) : Nil
      @stack << frame
    end

    # Pops and returns the top `ControlFrame` from the control stack.
    #
    # Returns the popped `ControlFrame`.
    # Raises `Error::ValidationError` if the control stack is empty.
    def pop : ControlFrame
      raise Error::ValidationError.new("Control stack underflow") if @stack.empty?
      @stack.pop
    end

    # Returns the top `ControlFrame` without removing it from the stack.
    #
    # Returns the top `ControlFrame`.
    # Raises `Error::ValidationError` if the control stack is empty.
    def peek : ControlFrame
      raise Error::ValidationError.new("Control stack underflow") if @stack.empty?
      @stack.last
    end

    # Returns the `ControlFrame` at relative label depth `depth` (where `0` is
    # the innermost active frame).
    #
    # Parameters:
    # - `depth`: zero-based relative label depth from the top of the stack.
    #
    # Returns the `ControlFrame` at `depth`.
    # Raises `Error::InvalidLabelDepth` if `depth` exceeds the current nesting depth.
    def label(depth : UInt32) : ControlFrame
      idx = @stack.size - 1 - depth.to_i
      raise Error::InvalidLabelDepth.new(depth) if idx < 0
      @stack[idx]
    end

    # Returns the number of active control frames on the stack.
    def size : Int32
      @stack.size
    end

    # Returns `true` if there are no active control frames, `false` otherwise.
    def empty? : Bool
      @stack.empty?
    end
  end
end
