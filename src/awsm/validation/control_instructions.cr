require "./expression_validator"

module Awsm::Validation
  # Blocks, branches, calls and exceptions.
  class ExpressionValidator
    # Returns `false` if *instruction* is not a control instruction.
    private def visit_control(instruction : AST::Instruction) : Bool
      case instruction
      when AST::BlockInstruction
        params, results = enter_block(instruction.block_type)
        enter(instruction.opcode, params, results, instruction.body)
      when AST::IfInstruction
        @stack.pop(Type::I32)
        params, results = enter_block(instruction.block_type)
        enter(AST::Opcode::If, params, results, instruction.then_body, instruction.else_body)
      when AST::TryTableInstruction
        params, results = enter_block(instruction.block_type)
        instruction.catches.each { |clause| check_catch(clause) }
        enter(AST::Opcode::TryTable, params, results, instruction.body)
      when AST::BrInstruction      then visit_branch(instruction)
      when AST::BrTableInstruction then visit_branch_table(instruction)
      when AST::CallInstruction    then call(function_type(instruction.func_idx))
      when AST::CallRefInstruction then call(pop_callee(instruction.type_idx))
      when AST::CallIndirectInstruction
        call(pop_table_callee(instruction.table_idx, instruction.type_idx))
      when AST::ReturnCallInstruction    then return_call(function_type(instruction.func_idx))
      when AST::ReturnCallRefInstruction then return_call(pop_callee(instruction.type_idx))
      when AST::ReturnCallIndirectInstruction
        return_call(pop_table_callee(instruction.table_idx, instruction.type_idx))
      when AST::ThrowInstruction then branch_always(tag(instruction.tag_idx)[0])
      else                            return false
      end
      true
    end

    # Resolves a block type and pops its parameters.
    private def enter_block(type : AST::BlockType) : {Array(Types::ValueType), Array(Types::ValueType)}
      case type.kind
      in .empty? then {NONE, NONE}
      in .value_type?
        result = type.value_type.not_nil!
        @context.check(result)
        {NONE, [result]}
      in .type_index?
        signature = @context.section.func_type(type.type_index.not_nil!)
        @stack.pop(signature.params.types)
        {signature.params.types, signature.results.types}
      end
    end

    private def check_catch(clause : AST::CatchClause) : Nil
      # Everything that a shared function can catch is shared. The proposal has not
      # decided yet what an unshared one gets when it catches everything.
      types, shared = clause.tag_idx.try { |tag| tag(tag) } || {NONE, @shared}
      @work.try(&.spend(1 + types.size // 4))
      types += [Type.ref(Types::AbstractHeapType::Exn, false, shared ? Types::Sharedness::Shared : Types::Sharedness::Unshared)] if clause.kind.ref?
      label = @stack.label(clause.label_idx).label_types
      unless @types.matches?(Types::ResultType.new(types), Types::ResultType.new(label))
        raise Error::TypeMismatch.new(label.to_s, types.to_s)
      end
    end

    # Payload types of the tag at *index*, and whether it is shared.
    private def tag(index : UInt32) : {Array(Types::ValueType), Bool}
      type = @context.tag(index)
      shared = @context.section[type].shared?
      check_access(shared, "tag", index)
      {@context.section.func_type(type).params.types, shared}
    end

    private def visit_branch(instruction : AST::BrInstruction) : Nil
      types = @stack.label(instruction.label_idx).label_types
      case instruction.opcode
      when .br? then branch_always(types)
      when .br_if?
        @stack.pop(Type::I32)
        branch_or_continue(types)
      when .br_on_null?
        reference = @stack.pop_reference
        branch_or_continue(types)
        @stack.push(Type.ref(reference.with_nullable(false)))
      when .br_on_non_null?
        reference = last_reference(types)
        @stack.pop(Type.ref(reference.with_nullable(true)))
        branch_or_continue(types[0...-1])
      end
    end

    # Pops the operands of a branch that may not be taken and pushes them
    # back. They continue with the label's types, even where the actual types
    # were more specific.
    private def branch_or_continue(types : Array(Types::ValueType)) : Nil
      @stack.pop(types)
      @stack.push(types)
    end

    # Pops the operands of an instruction that does not continue.
    private def branch_always(types : Array(Types::ValueType)) : Nil
      @stack.pop(types)
      @stack.unreachable
    end

    private def visit_branch_table(instruction : AST::BrTableInstruction) : Nil
      @stack.pop(Type::I32)
      default = @stack.label(instruction.default_label).label_types
      @work.try(&.spend(instruction.labels.size))
      # Large tables repeat few labels; checking each once keeps this linear.
      checked = Set(UInt32).new
      instruction.labels.each do |label|
        next unless checked.add?(label)
        types = @stack.label(label).label_types
        raise Error::ValidationError.new("type mismatch: br_table labels differ in arity") unless types.size == default.size
        @stack.check(types)
      end
      branch_always(default)
    end

    # The reference type that ends a label's types.
    private def last_reference(types : Array(Types::ValueType)) : Types::RefType
      types.last?.try(&.ref_type) || raise Error::ValidationError.new("type mismatch: label does not accept a reference")
    end

    private def visit_br_on_cast(instruction : AST::GcBrOnCastInstruction) : Nil
      source = Type.ref(instruction.source_type)
      target = Type.ref(instruction.target_type)
      @context.check(source)
      @context.check(target)
      raise Error::TypeMismatch.new(source.to_s, target.to_s) unless @types.matches?(target, source)

      # A null operand passes a cast to a nullable type, so what fails it is
      # not null.
      rest = Type.ref(instruction.source_type.with_nullable(
        instruction.source_type.nullable? && !instruction.target_type.nullable?))
      taken, continued = instruction.gc_opcode.br_on_cast? ? {target, rest} : {rest, target}

      types = @stack.label(instruction.label_idx).label_types
      expected = Type.ref(last_reference(types))
      raise Error::TypeMismatch.new(expected.to_s, taken.to_s) unless @types.matches?(taken, expected)
      @stack.pop(source)
      branch_or_continue(types[0...-1])
      @stack.push(continued)
    end

    private def pop_callee(type_index : UInt32) : Types::FuncType
      type = @context.section.func_type(type_index)
      @stack.pop(Type.ref(type_index))
      type
    end

    private def pop_table_callee(table_index : UInt32, type_index : UInt32) : Types::FuncType
      table = table(table_index)
      sharedness = @types.sharedness(table.elem_type.ref_type!.heap_type)
      unless @types.matches?(table.elem_type, Type.ref(Types::AbstractHeapType::Func, sharedness: sharedness))
        raise Error::TypeMismatch.new("funcref", table.elem_type.to_s)
      end
      type = @context.section.func_type(type_index)
      check_access(@context.section[type_index].shared?, "type", type_index)
      @stack.pop(table.index_type)
      type
    end

    private def call(type : Types::FuncType) : Nil
      @stack.pop(type.params.types)
      @stack.push(type.results.types)
    end

    private def return_call(type : Types::FuncType) : Nil
      expected = @stack.frames.first.results
      @work.try(&.spend(expected.size // 4))
      unless @types.matches?(type.results, Types::ResultType.new(expected))
        raise Error::TypeMismatch.new(expected.to_s, type.results.to_s)
      end
      branch_always(type.params.types)
    end
  end
end
