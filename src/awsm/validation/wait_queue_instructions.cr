require "./expression_validator"

module Awsm::Validation
  # Managed wait queues.
  class ExpressionValidator
    private QUEUE = Type.ref(Types::AbstractHeapType::WaitQueue, sharedness: :shared)

    private def visit_wait_queue(instruction : AST::WaitQueueInstruction) : Nil
      @context.require_proposal("wait queues")
      opcode = instruction.wait_opcode
      if place = opcode.place
        @stack.pop(wait_operands(place, instruction) << Type::I64)
        @stack.push(Type::I32)
      elsif opcode.waitqueue_new?
        @stack.push(Type.ref(Types::AbstractHeapType::WaitQueue, false, :shared))
      else
        @stack.pop([QUEUE, Type::I32])
        @stack.push(Type::I32)
      end
    end

    # What an instruction that waits needs except for the timeout. Struct and array
    # come before the queue, everything else after it.
    private def wait_operands(place : AST::WaitPlace, instruction : AST::WaitQueueInstruction) : Array(Types::ValueType)
      index = instruction.index
      case place
      in .global? then [QUEUE, expected_type(global(index).value_type)]
      in .table?
        table = table(index)
        [QUEUE, table.index_type, expected_type(table.elem_type)]
      in .memory?
        [QUEUE, memory(index).index_type, instruction.wait_opcode.memory_wait32? ? Type::I32 : Type::I64]
      in .struct?
        field = @context.section.struct_type(index).fields[instruction.field_idx]? ||
                raise Error::InvalidIndex.new("field", instruction.field_idx)
        [Type.ref(index), QUEUE, expected_type(field)]
      in .array? then [Type.ref(index), QUEUE, Type::I32, expected_type(array(index))]
      end
    end

    private def expected_type(field : Types::FieldType) : Types::ValueType
      raise Error::ValidationError.new("invalid type: cannot wait for a change of #{field}") if field.packed?
      expected_type(field.unpacked)
    end

    # What is compared with a value of *type* before waiting. The proposal only has
    # references to shared objects here, V8 and Binaryen also others.
    private def expected_type(type : Types::ValueType) : Types::ValueType
      return compared_type(type) if type.i32? || type.i64? || reference_to?(type, :eq)
      raise Error::ValidationError.new("invalid type: cannot wait for a change of #{type}")
    end
  end
end
