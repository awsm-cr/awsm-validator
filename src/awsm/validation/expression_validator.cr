require "./module_context"
require "./operand_stack"
require "./signatures"

module Awsm::Validation
  # :nodoc:
  # Type-checks a function body or constant expression.
  #
  # Blocks are kept on an explicit stack rather than recursed into, so nesting
  # depth is not limited by the native stack.
  class ExpressionValidator
    private alias Type = Types::ValueType
    private NONE = [] of Types::ValueType

    @stack : OperandStack
    @types : Types::ResolvedTypes
    @initialized : Array(Bool)
    # Locals set since the function started, innermost frame last.
    @newly_initialized = [] of UInt32

    # *locals* includes the parameters, of which there are *param_count*. Code
    # that is *shared* may be run by several threads at once, so it can only use
    # what is shared too.
    def initialize(@context : ModuleContext, @locals : Array(Types::ValueType) = NONE, param_count = 0, @shared : Bool = false)
      @types = @context.types
      @work = Work.current?
      @stack = OperandStack.new(@types, @shared)
      @initialized = @locals.map_with_index { |type, index| index < param_count || type.defaultable? }
    end

    # The types of the operands that the current block has, for the block given to
    # `#validate`.
    def operands : Array(Types::ValueType)
      @stack.operands
    end

    # Checks that *body* produces *results*. The block sees every instruction
    # before it is checked.
    def validate(body : AST::Expression, results : Array(Types::ValueType), & : AST::Instruction ->) : Nil
      @stack.enter(ControlFrame.new(AST::Opcode::Block, NONE, results, 0, 0, body))
      while frame = @stack.frames.last?
        @work.try(&.spend(1))
        if instruction = frame.next_instruction
          yield instruction
          visit(instruction)
        else
          leave_frame
        end
      end
    end

    # :ditto:
    def validate(body : AST::Expression, results : Array(Types::ValueType)) : Nil
      validate(body, results) { }
    end

    private def leave_frame : Nil
      frame = @stack.leave
      while @newly_initialized.size > frame.init_height
        @initialized[@newly_initialized.pop] = false
      end
      if else_body = frame.else_body
        enter(AST::Opcode::Else, frame.params, frame.results, else_body)
      else
        @stack.push(frame.results)
      end
    end

    private def enter(opcode, params, results, body, else_body = nil) : Nil
      @stack.enter(ControlFrame.new(opcode, params, results, @stack.height, @newly_initialized.size, body, else_body))
    end

    private def check_access(shared : Bool, what : String, index : UInt32) : Nil
      raise Error::ValidationError.new("shared functions cannot use the unshared #{what} #{index}") if @shared && !shared
    end

    private def global(index : UInt32) : Types::GlobalType
      @context.global(index).tap { |type| check_access(type.shared? || type.thread_local?, "global", index) }
    end

    private def table(index : UInt32) : Types::TableType
      @context.table(index).tap { |type| check_access(type.shared?, "table", index) }
    end

    private def memory(index : UInt32) : Types::MemType
      @context.memory(index).tap { |type| check_access(type.shared?, "memory", index) }
    end

    # Signature of the function at *index*.
    private def function_type(index : UInt32) : Types::FuncType
      type = @context.function(index)
      check_access(@context.section[type].shared?, "function", index)
      @context.section.func_type(type)
    end

    # Reference type of the element segment at *index*.
    private def element(index : UInt32) : Types::ValueType
      segment = @context.element(index)
      check_access(segment.shared?, "element segment", index)
      segment.elem_type
    end

    private def check_data(index : UInt32) : Nil
      check_access(@context.data(index).shared?, "data segment", index)
    end

    private def visit(instruction : AST::Instruction) : Nil
      case instruction
      when AST::SimpleInstruction   then visit_simple(instruction.opcode)
      when AST::VarInstruction      then visit_variable(instruction)
      when AST::I32ConstInstruction then @stack.push(Type::I32)
      when AST::I64ConstInstruction then @stack.push(Type::I64)
      when AST::F32ConstInstruction then @stack.push(Type::F32)
      when AST::F64ConstInstruction then @stack.push(Type::F64)
      else
        case instruction.opcode
        when .fc_prefix?     then visit_bulk(instruction)
        when .gc_prefix?     then visit_gc(instruction)
        when .simd_prefix?   then visit_vector(instruction)
        when .atomic_prefix? then visit_atomic(instruction)
        else                      visit_control(instruction) || visit_other(instruction)
        end
      end
    end

    private def visit_simple(opcode : AST::Opcode) : Nil
      if signature = Signatures.numeric(opcode)
        signature.count.times { @stack.pop(signature.operand) }
        return @stack.push(signature.result)
      end
      case opcode
      when .nop?         then nil
      when .unreachable? then @stack.unreachable
      when .return?      then branch_always(@stack.frames.first.results)
      when .drop?        then @stack.pop
      when .select?      then visit_select
      when .ref_is_null?
        @stack.pop_reference
        @stack.push(Type::I32)
      when .ref_as_non_null?
        @stack.push(Type.ref(@stack.pop_reference.with_nullable(false)))
      when .ref_eq?
        visit_ref_eq
      when .throw_ref?
        @stack.pop_reference(:exn)
        @stack.unreachable
      else raise Error::ValidationError.new("Unexpected instruction #{opcode.to_name}")
      end
    end

    # Both operands have to be shared, or neither.
    private def visit_ref_eq : Nil
      first, second = {@stack.pop_reference(:eq), @stack.pop_reference(:eq)}.map { |type| @types.sharedness(type.heap_type) }
      unless first.matches?(second) || second.matches?(first)
        raise Error::ValidationError.new("type mismatch: ref.eq compares a shared reference with an unshared one")
      end
      @stack.push(Type::I32)
    end

    # `select` without a type only works on numbers and vectors, so that its
    # result type does not depend on subtyping.
    private def visit_select : Nil
      @stack.pop(Type::I32)
      first = @stack.pop
      second = @stack.pop
      {first, second}.each do |type|
        raise Error::TypeMismatch.new("a number or vector", type.to_s) if type.reference?
      end
      type = first.bottom? ? second : first
      raise Error::TypeMismatch.new(type.to_s, second.to_s) unless second.bottom? || second == type
      @stack.push(type)
    end

    private def visit_variable(instruction : AST::VarInstruction) : Nil
      index = instruction.index
      case instruction.opcode
      when .global_get?
        @stack.push(global(index).value_type)
      when .global_set?
        global = global(index)
        raise Error::ValidationError.new("global #{index} is immutable") unless global.mutable
        @stack.pop(global.value_type)
      else
        type = @locals[index]? || raise Error::InvalidLocalIndex.new(index)
        if instruction.opcode.local_get?
          raise Error::ValidationError.new("uninitialized local #{index}") unless @initialized[index]
          @stack.push(type)
        else
          @stack.pop(type)
          initialize_local(index)
          @stack.push(type) if instruction.opcode.local_tee?
        end
      end
    end

    private def initialize_local(index : UInt32) : Nil
      return if @initialized[index]
      @initialized[index] = true
      @newly_initialized << index
    end

    private def visit_other(instruction : AST::Instruction) : Nil
      case instruction
      when AST::SelectTypedInstruction
        raise Error::ValidationError.new("invalid result arity") unless instruction.types.size == 1
        type = instruction.types.first
        @context.check(type)
        @stack.pop(Type::I32)
        2.times { @stack.pop(type) }
        @stack.push(type)
      when AST::TableInstruction
        table = table(instruction.table_idx)
        if instruction.opcode.table_get?
          @stack.pop(table.index_type)
          @stack.push(table.elem_type)
        else
          @stack.pop(table.elem_type)
          @stack.pop(table.index_type)
        end
      when AST::MemoryInstruction then visit_memory_access(instruction)
      when AST::MemorySizeGrowInstruction
        type = memory(instruction.mem_idx).index_type
        @stack.pop(type) if instruction.opcode.memory_grow?
        @stack.push(type)
      when AST::RefNullInstruction
        @context.check(instruction.heap_type)
        @stack.push(Type.ref(instruction.heap_type))
      when AST::RefFuncInstruction
        type = @context.function(instruction.func_idx)
        @context.check_reference(instruction.func_idx)
        @stack.push(Type.ref(type, nullable: false))
      else
        raise Error::ValidationError.new("Unexpected instruction #{instruction.name}")
      end
    end

    private def visit_memory_access(instruction : AST::MemoryInstruction) : Nil
      type = Signatures.accessed(instruction.opcode)
      address = check_memarg(instruction.memarg, instruction.opcode)
      if instruction.opcode < AST::Opcode::I32Store
        @stack.pop(address)
        @stack.push(type)
      else
        @stack.pop(type)
        @stack.pop(address)
      end
    end

    private def visit_atomic(instruction : AST::Instruction) : Nil
      case instruction
      when AST::AtomicMemInstruction    then visit_atomic_memory(instruction)
      when AST::AtomicObjectInstruction then visit_atomic_object(instruction)
      when AST::WaitQueueInstruction    then visit_wait_queue(instruction)
      when AST::AtomicPauseInstruction  then @context.require_proposal("pause instructions")
      when AST::AtomicFenceInstruction  then @context.require_proposal("orderings") unless instruction.ordering.seq_cst?
      when AST::PublishInstruction
        @context.require_proposal("publish instructions")
        @stack.push(Type.ref(@stack.pop_reference))
      else raise Error::ValidationError.new("Unexpected instruction #{instruction.name}")
      end
    end

    private def visit_atomic_memory(instruction : AST::AtomicMemInstruction) : Nil
      @context.require_proposal("orderings") if instruction.ordering
      opcode, memarg = instruction.atomic_opcode, instruction.memarg
      address = check_memarg(memarg, opcode)
      unless memarg.align == access_size(opcode).trailing_zeros_count
        raise Error::ValidationError.new("atomic alignment must be natural")
      end
      operands, result = Signatures.atomic(opcode)
      operands.reverse_each { |type| @stack.pop(type) }
      @stack.pop(address)
      @stack.push(result) if result
    end

    # Returns the address type of the memory accessed.
    private def check_memarg(memarg : AST::MemArg, opcode : AST::Opcode | AST::SimdOpcode | AST::AtomicOpcode) : Types::ValueType
      memory = memory(memarg.mem_idx)
      if memarg.align > access_size(opcode).trailing_zeros_count
        raise Error::ValidationError.new("alignment must not be larger than natural")
      end
      raise Error::ValidationError.new("offset out of range") if memarg.offset > UInt32::MAX && !memory.memory64?
      memory.index_type
    end

    private def access_size(opcode : AST::Opcode | AST::SimdOpcode | AST::AtomicOpcode) : Int32
      opcode.access_size || raise Error::ValidationError.new("#{opcode.to_name} does not access memory")
    end
  end
end
