require "./expression_validator"

# Validation of core modules. See `Validation::Validator`.
module Awsm::Validation
  # Bulk memory and table operations and vector instructions.
  class ExpressionValidator
    private def visit_bulk(instruction : AST::Instruction) : Nil
      case instruction
      when AST::FcInstruction
        signature = Signatures.truncation(instruction.fc_opcode) ||
                    raise Error::ValidationError.new("Unexpected instruction #{instruction.name}")
        @stack.pop(signature.operand)
        @stack.push(signature.result)
      when AST::MemoryInitInstruction
        address = @context.memory(instruction.mem_idx).index_type
        @context.check_data(instruction.data_idx)
        @stack.pop([address, Type::I32, Type::I32])
      when AST::DataDropInstruction then @context.check_data(instruction.data_idx)
      when AST::MemoryCopyInstruction
        pop_copy(@context.memory(instruction.dest_mem).index_type, @context.memory(instruction.src_mem).index_type)
      when AST::MemoryFillInstruction
        address = @context.memory(instruction.mem_idx).index_type
        @stack.pop([address, Type::I32, address])
      when AST::ElemDropInstruction then @context.element(instruction.elem_idx)
      else                               visit_table_operation(instruction)
      end
    end

    private def visit_table_operation(instruction : AST::Instruction) : Nil
      case instruction
      when AST::TableInitInstruction
        table = @context.table(instruction.table_idx)
        check_element_type(@context.element(instruction.elem_idx), table)
        @stack.pop([table.index_type, Type::I32, Type::I32])
      when AST::TableCopyInstruction
        target = @context.table(instruction.dest_table)
        source = @context.table(instruction.src_table)
        check_element_type(source.elem_type, target)
        pop_copy(target.index_type, source.index_type)
      when AST::TableGrowInstruction
        table = @context.table(instruction.table_idx)
        @stack.pop([table.elem_type, table.index_type])
        @stack.push(table.index_type)
      when AST::TableSizeInstruction
        @stack.push(@context.table(instruction.table_idx).index_type)
      when AST::TableFillInstruction
        table = @context.table(instruction.table_idx)
        @stack.pop([table.index_type, table.elem_type, table.index_type])
      else
        raise Error::ValidationError.new("Unexpected instruction #{instruction.name}")
      end
    end

    # Pops the destination, source and length of a copy. The length has the
    # narrower of the two address types.
    private def pop_copy(target : Types::ValueType, source : Types::ValueType) : Nil
      length = target.i64? && source.i64? ? Type::I64 : Type::I32
      @stack.pop([target, source, length])
    end

    private def check_element_type(type : Types::ValueType, table : Types::TableType) : Nil
      raise Error::TypeMismatch.new(table.elem_type.to_s, type.to_s) unless @types.matches?(type, table.elem_type)
    end

    private def visit_vector(instruction : AST::Instruction) : Nil
      case instruction
      when AST::SimdInstruction
        operands, result = Signatures.vector(instruction.simd_opcode)
        @stack.pop(operands)
        @stack.push(result)
      when AST::SimdConstInstruction then @stack.push(Type::V128)
      when AST::SimdShuffleInstruction
        instruction.lanes.each { |lane| check_lane(lane, 32) }
        2.times { @stack.pop(Type::V128) }
        @stack.push(Type::V128)
      when AST::SimdLaneInstruction then visit_lane(instruction)
      when AST::SimdMemInstruction
        address = check_memarg(instruction.memarg, instruction.simd_opcode)
        store = instruction.simd_opcode.v128_store?
        @stack.pop(Type::V128) if store
        @stack.pop(address)
        @stack.push(Type::V128) unless store
      when AST::SimdMemLaneInstruction
        address = check_memarg(instruction.memarg, instruction.simd_opcode)
        check_lane(instruction.lane, 16 // access_size(instruction.simd_opcode))
        @stack.pop([address, Type::V128])
        @stack.push(Type::V128) if instruction.simd_opcode < AST::SimdOpcode::V128Store8Lane
      else
        raise Error::ValidationError.new("Unexpected instruction #{instruction.name}")
      end
    end

    private def visit_lane(instruction : AST::SimdLaneInstruction) : Nil
      count, type = Signatures.lanes(instruction.simd_opcode)
      check_lane(instruction.lane, count)
      if instruction.name.includes?("replace")
        @stack.pop([Type::V128, type])
        @stack.push(Type::V128)
      else
        @stack.pop(Type::V128)
        @stack.push(type)
      end
    end

    private def check_lane(lane : UInt8, count : Int32) : Nil
      raise Error::ValidationError.new("invalid lane index") unless lane < count
    end
  end
end
