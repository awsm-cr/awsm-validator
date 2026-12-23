module Awsm::Validation
  # Validation context for type checking WASM code
  class Context
    # The module being validated
    getter module : AST::Module

    # Type stack for operand types
    getter type_stack : TypeStack

    # Control frame stack
    getter control_stack : ControlStack

    # Local variable types (parameters + locals)
    getter locals : Array(Types::ValueType)

    # Current function return type
    getter return_type : Types::ResultType

    def initialize(@module, @locals, @return_type)
      @type_stack = TypeStack.new
      @control_stack = ControlStack.new
    end

    # Push a control frame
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

    # Pop a control frame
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

    # Mark current frame as unreachable (after br, return, unreachable, etc.)
    def mark_unreachable : Nil
      frame = @control_stack.peek
      frame.unreachable = true
      @type_stack.truncate(frame.height)
    end

    # Push a type onto the stack
    def push_type(type : Types::ValueType) : Nil
      @type_stack.push(type)
    end

    # Pop a type from the stack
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

    # Pop and check a specific type
    def pop_type(expected : Types::ValueType) : Nil
      actual = pop_type
      unless actual == expected
        raise Error::TypeMismatch.new(expected.to_s, actual.to_s)
      end
    end

    # Pop multiple types
    def pop_types(types : Types::ResultType) : Nil
      # Pop in reverse order
      types.types.reverse_each { |t| pop_type(t) }
    end

    # Push multiple types
    def push_types(types : Types::ResultType) : Nil
      types.types.each { |t| push_type(t) }
    end

    # Pop any type from the stack (returns the popped type)
    def pop_any_type : Types::ValueType
      pop_type
    end

    # Get function type by index
    def type_at(idx : UInt32) : Types::FuncType
      func_type(idx)
    end

    # Get function type by index
    def func_type(idx : UInt32) : Types::FuncType
      raise Error::InvalidIndex.new("type", idx) if idx >= @module.types.size
      @module.types[idx]
    end

    # Get function type for a function (import or defined)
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

    # Get local type
    def local_type(idx : UInt32) : Types::ValueType
      raise Error::InvalidLocalIndex.new(idx) if idx >= @locals.size
      @locals[idx]
    end

    # Get global type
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

  # Type stack for tracking operand types
  class TypeStack
    @stack : Array(Types::ValueType)

    def initialize
      @stack = [] of Types::ValueType
    end

    def push(type : Types::ValueType) : Nil
      @stack << type
    end

    def pop : Types::ValueType
      raise Error::ValidationError.new("Type stack underflow") if @stack.empty?
      @stack.pop
    end

    def peek : Types::ValueType
      raise Error::ValidationError.new("Type stack underflow") if @stack.empty?
      @stack.last
    end

    def size : Int32
      @stack.size
    end

    def empty? : Bool
      @stack.empty?
    end

    def truncate(size : Int32) : Nil
      @stack = @stack[0, size]
    end
  end

  # Control frame for tracking block/loop/if nesting
  class ControlFrame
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

    def initialize(@kind, @start_types, @end_types, @height, @unreachable = false)
    end
  end

  # Control stack for tracking nested control structures
  class ControlStack
    @stack : Array(ControlFrame)

    def initialize
      @stack = [] of ControlFrame
    end

    def push(frame : ControlFrame) : Nil
      @stack << frame
    end

    def pop : ControlFrame
      raise Error::ValidationError.new("Control stack underflow") if @stack.empty?
      @stack.pop
    end

    def peek : ControlFrame
      raise Error::ValidationError.new("Control stack underflow") if @stack.empty?
      @stack.last
    end

    def label(depth : UInt32) : ControlFrame
      idx = @stack.size - 1 - depth.to_i
      raise Error::InvalidLabelDepth.new(depth) if idx < 0
      @stack[idx]
    end

    def size : Int32
      @stack.size
    end

    def empty? : Bool
      @stack.empty?
    end
  end
end
