require "./expression_validator"

module Awsm::Validation
  # Garbage collected objects, casts and `i31`.
  class ExpressionValidator
    # Most operands `array.new_fixed` may take, the limit all major engines
    # share. Without it a few bytes could demand billions of operands.
    private MAX_FIXED_ARRAY = 10_000

    private def visit_gc(instruction : AST::Instruction) : Nil
      case instruction
      when AST::GcSimpleInstruction      then visit_gc_simple(instruction.gc_opcode)
      when AST::GcTypeInstruction        then visit_gc_type(instruction)
      when AST::GcStructFieldInstruction then visit_struct_field(instruction)
      when AST::GcArrayNewFixedInstruction
        element = array(instruction.type_idx).unpacked
        raise Error::ValidationError.new("array.new_fixed has too many operands") if instruction.count > MAX_FIXED_ARRAY
        instruction.count.times { @stack.pop(element) }
        push_object(instruction.type_idx)
      when AST::GcArraySegInstruction  then visit_array_segment(instruction)
      when AST::GcArrayCopyInstruction then visit_array_copy(instruction)
      when AST::GcRefCastInstruction   then visit_cast(instruction)
      when AST::GcBrOnCastInstruction  then visit_br_on_cast(instruction)
      else                                  raise Error::ValidationError.new("Unexpected instruction #{instruction.name}")
      end
    end

    private def visit_gc_simple(opcode : AST::GcOpcode) : Nil
      case opcode
      when .array_len?
        @stack.pop(Type::ArrayRef)
        @stack.push(Type::I32)
      when .ref_i31?
        @stack.pop(Type::I32)
        @stack.push(Type.ref(Types::AbstractHeapType::I31, nullable: false))
      when .i31_get_s?, .i31_get_u?
        @stack.pop(Type::I31Ref)
        @stack.push(Type::I32)
      when .any_convert_extern? then convert(Type::ExternRef, Types::AbstractHeapType::Any)
      when .extern_convert_any? then convert(Type::AnyRef, Types::AbstractHeapType::Extern)
      else                           raise Error::ValidationError.new("Unexpected instruction #{opcode.to_name}")
      end
    end

    private def convert(from : Types::ValueType, to : Types::AbstractHeapType) : Nil
      nullable = @stack.pop(from).ref_type.try(&.nullable?) || false
      @stack.push(Type.ref(to, nullable))
    end

    private def visit_gc_type(instruction : AST::GcTypeInstruction) : Nil
      type = instruction.type_idx
      case opcode = instruction.gc_opcode
      when .struct_new?
        @stack.pop(@context.section.struct_type(type).fields.map(&.unpacked))
        push_object(type)
      when .struct_new_default?
        @context.section.struct_type(type).fields.each { |field| check_defaultable(field) }
        push_object(type)
      when .array_new?
        @stack.pop([array(type).unpacked, Type::I32])
        push_object(type)
      when .array_new_default?
        check_defaultable(array(type))
        @stack.pop(Type::I32)
        push_object(type)
      when .array_get?, .array_get_s?, .array_get_u?
        element = array(type)
        check_extension(element, !opcode.array_get?)
        @stack.pop([Type.ref(type), Type::I32])
        @stack.push(element.unpacked)
      when .array_set?
        @stack.pop([Type.ref(type), Type::I32, mutable_array(type).unpacked])
      when .array_fill?
        @stack.pop([Type.ref(type), Type::I32, mutable_array(type).unpacked, Type::I32])
      else
        raise Error::ValidationError.new("Unexpected instruction #{opcode.to_name}")
      end
    end

    private def visit_struct_field(instruction : AST::GcStructFieldInstruction) : Nil
      type = instruction.type_idx
      field = @context.section.struct_type(type).fields[instruction.field_idx]? ||
              raise Error::InvalidIndex.new("field", instruction.field_idx)
      if instruction.gc_opcode.struct_set?
        check_mutable(field)
        @stack.pop([Type.ref(type), field.unpacked])
      else
        check_extension(field, !instruction.gc_opcode.struct_get?)
        @stack.pop(Type.ref(type))
        @stack.push(field.unpacked)
      end
    end

    private def visit_array_segment(instruction : AST::GcArraySegInstruction) : Nil
      type = instruction.type_idx
      opcode = instruction.gc_opcode
      creates = opcode.array_new_data? || opcode.array_new_elem?
      element = creates ? array(type) : mutable_array(type)
      if opcode.array_new_data? || opcode.array_init_data?
        raise Error::ValidationError.new("array type is not numeric or vector") if element.unpacked.reference?
        @context.check_data(instruction.seg_idx)
      else
        segment = @context.element(instruction.seg_idx)
        unless @types.matches?(segment.as(Types::StorageType), element.storage_type)
          raise Error::TypeMismatch.new(element.storage_type.to_s, segment.to_s)
        end
      end
      if creates
        @stack.pop([Type::I32, Type::I32])
        push_object(type)
      else
        @stack.pop([Type.ref(type), Type::I32, Type::I32, Type::I32])
      end
    end

    private def visit_array_copy(instruction : AST::GcArrayCopyInstruction) : Nil
      target = mutable_array(instruction.dst_type_idx)
      source = array(instruction.src_type_idx)
      unless @types.matches?(source.storage_type, target.storage_type)
        raise Error::ValidationError.new("array types do not match")
      end
      @stack.pop([Type.ref(instruction.dst_type_idx), Type::I32, Type.ref(instruction.src_type_idx), Type::I32, Type::I32])
    end

    # A cast accepts any operand from the same type hierarchy.
    private def visit_cast(instruction : AST::GcRefCastInstruction) : Nil
      heap_type = instruction.heap_type
      @context.check(heap_type)
      abstract_type = heap_type.type_index.try { |index| @types[index].abstract_type } || heap_type.abstract_type.not_nil!
      @stack.pop(Type.ref(abstract_type.top))
      test = instruction.gc_opcode.ref_test? || instruction.gc_opcode.ref_test_null?
      @stack.push(test ? Type::I32 : Type.ref(instruction.ref_type))
    end

    private def push_object(type : UInt32) : Nil
      @stack.push(Type.ref(type, nullable: false))
    end

    private def array(type : UInt32) : Types::FieldType
      @context.section.array_type(type).element
    end

    private def mutable_array(type : UInt32) : Types::FieldType
      array(type).tap { |element| check_mutable(element) }
    end

    private def check_mutable(field : Types::FieldType) : Nil
      raise Error::ValidationError.new("field is immutable") unless field.mutable?
    end

    private def check_defaultable(field : Types::FieldType) : Nil
      raise Error::ValidationError.new("field type is not defaultable") unless field.unpacked.defaultable?
    end

    # Packed fields need an explicit sign extension, others must not have one.
    private def check_extension(field : Types::FieldType, extends : Bool) : Nil
      return if field.packed? == extends
      raise Error::ValidationError.new(extends ? "field is not packed" : "field is packed")
    end
  end
end
