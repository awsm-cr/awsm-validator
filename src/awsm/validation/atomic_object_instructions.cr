require "./expression_validator"

module Awsm::Validation
  # Atomic accesses to globals, tables, structs and arrays.
  class ExpressionValidator
    private def visit_atomic_object(instruction : AST::AtomicObjectInstruction) : Nil
      @context.require_proposal("atomic accesses to anything but memory")
      opcode = instruction.object_opcode
      place, field = accessed_field(instruction)
      raise Error::ValidationError.new("#{opcode.to_name} needs something mutable") unless field.mutable? || opcode.operation.load?
      check_atomic_type(opcode, field)
      type = field.unpacked
      case opcode.operation
      when .load?
        @stack.pop(place)
        @stack.push(type)
      when .store? then @stack.pop(place << type)
      when .cmpxchg?
        @stack.pop(place << compared_type(type) << type)
        @stack.push(type)
      else
        @stack.pop(place << type)
        @stack.push(type)
      end
    end

    # The operands that tell what to access, and the type of what is there.
    private def accessed_field(instruction : AST::AtomicObjectInstruction) : {Array(Types::ValueType), Types::FieldType}
      index = instruction.index
      case instruction.object_opcode.place
      in .global?
        global = global(index)
        {[] of Types::ValueType, Types::FieldType.new(global.value_type, global.mutable)}
      in .table?
        table = table(index)
        {[table.index_type], Types::FieldType.new(table.elem_type, true)}
      in .struct?
        field = @context.section.struct_type(index).fields[instruction.field_idx]? ||
                raise Error::InvalidIndex.new("field", instruction.field_idx)
        {[Type.ref(index)], field}
      in .array? then {[Type.ref(index), Type::I32], array(index)}
      end
    end

    private def check_atomic_type(opcode : AST::AtomicObjectOpcode, field : Types::FieldType) : Nil
      operation = opcode.operation
      return if atomic_type?(operation, field, extends: !opcode.signed?.nil?)
      raise Error::ValidationError.new("invalid type: #{opcode.to_name} does not work with #{field}")
    end

    private def atomic_type?(operation : AST::AtomicOperation, field : Types::FieldType, extends : Bool) : Bool
      return field.packed? if extends
      return operation.store? if field.packed?
      type = field.unpacked
      return true if type.i32? || type.i64?
      case operation
      when .load?, .store?, .xchg? then reference_to?(type, :any)
      when .cmpxchg?               then reference_to?(type, :eq)
      else                              false
      end
    end

    # Whether *type* is a reference to a subtype of *top*, shared or not.
    private def reference_to?(type : Types::ValueType, top : Types::AbstractHeapType) : Bool
      return false unless ref = type.ref_type
      @types.matches?(type, Type.ref(top, sharedness: @types.sharedness(ref.heap_type)))
    end

    # What a value of *type* can be compared with.
    private def compared_type(type : Types::ValueType) : Types::ValueType
      return type unless ref = type.ref_type
      Type.ref(Types::AbstractHeapType::Eq, sharedness: @types.sharedness(ref.heap_type))
    end
  end
end
