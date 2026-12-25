module Awsm::Validation
  # :nodoc:
  # A structured control instruction whose body is being validated.
  class ControlFrame
    getter opcode : AST::Opcode
    getter params : Array(Types::ValueType)
    getter results : Array(Types::ValueType)
    # Number of operands that belong to enclosing frames.
    getter height : Int32
    # Number of locals initialized before the frame was entered.
    getter init_height : Int32
    # Whether the rest of the body cannot be reached.
    property? unreachable = false

    @position = 0

    def initialize(@opcode, @params, @results, @height, @init_height, @body : AST::Expression,
                   @else_body : AST::Expression? = nil)
    end

    # The types a branch to this frame's label carries.
    def label_types : Array(Types::ValueType)
      @opcode.loop? ? @params : @results
    end

    def next_instruction : AST::Instruction?
      @body[@position]?.tap { @position += 1 }
    end

    # The `else` branch still to be validated after this one.
    getter else_body
  end

  # :nodoc:
  # The operand and control stacks of the validation algorithm in the
  # specification's appendix. Operands of unreachable code that were never
  # pushed have the bottom type, which matches everything.
  class OperandStack
    getter frames = [] of ControlFrame
    @operands = [] of Types::ValueType

    # A *shared* function can only have operands that may be shared.
    def initialize(@types : Types::ResolvedTypes, @shared : Bool = false)
      @work = Work.current?
    end

    private def check_shareable(type : Types::ValueType) : Nil
      return if !@shared || @types.shareable?(type)
      raise Error::ValidationError.new("shared functions cannot use values of the unshared type #{type}")
    end

    # Accounts for lists of types, which can be much longer than what refers to them.
    private def spend(types : Array(Types::ValueType)) : Nil
      @work.try(&.spend(types.size // 4)) if types.size >= 4
    end

    def height : Int32
      @operands.size
    end

    # The types of the operands that the innermost frame has, from the bottom.
    def operands : Array(Types::ValueType)
      @operands[@frames.last.height..]
    end

    def push(type : Types::ValueType) : Nil
      check_shareable(type)
      @operands << type
    end

    def push(types : Array(Types::ValueType)) : Nil
      spend(types)
      types.each { |type| check_shareable(type) } if @shared
      @operands.concat(types)
    end

    # Removes and returns the topmost operand, whatever its type.
    def pop : Types::ValueType
      frame = @frames.last
      return @operands.pop if @operands.size > frame.height
      return Types::ValueType.bottom if frame.unreachable?
      raise Error::TypeMismatch.new("an operand", "an empty stack")
    end

    # Removes the topmost operand, which must match *expected*, and returns
    # its actual type.
    def pop(expected : Types::ValueType) : Types::ValueType
      check_shareable(expected)
      type = pop
      raise Error::TypeMismatch.new(expected.to_s, type.to_s) unless @types.matches?(type, expected)
      type
    end

    # Removes operands matching *expected*, the last of which is on top.
    def pop(expected : Array(Types::ValueType)) : Nil
      spend(expected)
      expected.reverse_each { |type| pop(type) }
    end

    # Requires operands matching *expected* without removing or generalizing
    # them.
    def check(expected : Array(Types::ValueType)) : Nil
      spend(expected)
      size = @operands.size
      height = @frames.last.height
      expected.reverse_each.with_index(1) do |type, depth|
        if size - depth >= height
          actual = @operands[size - depth]
          raise Error::TypeMismatch.new(type.to_s, actual.to_s) unless @types.matches?(actual, type)
        elsif !@frames.last.unreachable?
          raise Error::TypeMismatch.new(type.to_s, "an empty stack")
        end
      end
    end

    # Removes a reference and returns its type. Raises for other operands.
    def pop_reference : Types::RefType
      type = pop
      return Types::RefType.new(Types::HeapType.bottom, false) if type.bottom?
      type.ref_type || raise Error::TypeMismatch.new("a reference", type.to_s)
    end

    # Removes a reference to *expected* or a subtype, shared or not, and returns
    # its type.
    def pop_reference(expected : Types::AbstractHeapType) : Types::RefType
      reference = pop_reference
      supertype = Types::ValueType.ref(expected, sharedness: @types.sharedness(reference.heap_type))
      unless @types.matches?(Types::ValueType.ref(reference), supertype)
        raise Error::TypeMismatch.new(supertype.to_s, reference.to_s)
      end
      reference
    end

    # Marks the rest of the current frame as unreachable.
    def unreachable : Nil
      frame = @frames.last
      @operands.truncate(0, frame.height)
      frame.unreachable = true
    end

    # Enters *frame*, whose parameters must have been popped already.
    def enter(frame : ControlFrame) : Nil
      @frames << frame
      push(frame.params)
    end

    # Leaves the innermost frame, which must have produced exactly its
    # results, and returns it. The results are not pushed.
    def leave : ControlFrame
      frame = @frames.last
      pop(frame.results)
      raise Error::ValidationError.new("type mismatch: values remaining on stack at end of block") unless height == frame.height
      @frames.pop
    end

    # The frame *depth* levels out from the innermost one.
    def label(depth : UInt32) : ControlFrame
      raise Error::InvalidLabelDepth.new(depth) unless depth < @frames.size
      @frames[@frames.size - 1 - depth.to_i32]
    end
  end
end
