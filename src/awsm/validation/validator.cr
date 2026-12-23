require "logit"
require "./context"
require "awsm-ast"

# WebAssembly validation namespace containing `Validator` and supporting
# stack/context types.
#
# ```
# mod = Awsm::AST::Module.new
# Awsm::Validation::Validator.validate(mod)
# ```
module Awsm::Validation
  # Main validator for WebAssembly modules, functions, expressions, and
  # instructions.
  #
  # Verifies type safety of function bodies, global initializers, and active
  # element/data segment offset expressions against the WebAssembly
  # specification.
  #
  # ```
  # mod = Awsm::AST::Module.new
  # Awsm::Validation::Validator.validate(mod)
  # ```
  module Validator
    extend self

    # Validates a complete WebAssembly module.
    #
    # Checks every defined function body, global initializer constant
    # expression, and active element/data segment offset expression.
    #
    # Parameters:
    # - `mod`: the `AST::Module` to validate.
    #
    # Returns `Nil`.
    # Raises `Error::ValidationError` (or a subclass such as
    # `Error::TypeMismatch`) if validation fails.
    #
    # ```
    # mod = Awsm::AST::Module.new
    # Awsm::Validation::Validator.validate(mod)
    # ```
    @[Logit::Log]
    def validate(mod : AST::Module) : Nil
      # Validate all function bodies
      mod.functions.each_with_index do |func, i|
        validate_function(mod, func, i.to_u32)
      end

      # Validate globals initialization expressions
      mod.globals.each_with_index do |global, i|
        validate_constant_expression(mod, global.init, global.global_type.value_type)
      end

      # Validate element segments
      mod.elements.each do |elem|
        if offset = elem.offset
          table_idx = elem.table_idx || 0_u32
          expected_offset_type = table_index_type(mod, table_idx)
          validate_constant_expression(mod, offset, expected_offset_type)
        end
      end

      # Validate data segments
      mod.data.each do |data|
        if offset = data.offset
          mem_idx = data.mem_idx || 0_u32
          expected_offset_type = memory_index_type(mod, mem_idx)
          validate_constant_expression(mod, offset, expected_offset_type)
        end
      end
    end

    private def memory_index_type(mod : AST::Module, mem_idx : UInt32) : Types::ValueType
      imported = mod.imports.select(&.kind.memory?)
      if mem_idx < imported.size
        imported[mem_idx].descriptor.as(AST::Import::MemoryImport).mem_type.index_type
      else
        local_idx = mem_idx - imported.size
        if local_idx < mod.memories.size
          mod.memories[local_idx].index_type
        else
          Types::ValueType::I32
        end
      end
    end

    private def table_index_type(mod : AST::Module, table_idx : UInt32) : Types::ValueType
      imported = mod.imports.select(&.kind.table?)
      if table_idx < imported.size
        imported[table_idx].descriptor.as(AST::Import::TableImport).table_type.index_type
      else
        local_idx = table_idx - imported.size
        if local_idx < mod.tables.size
          mod.tables[local_idx].index_type
        else
          Types::ValueType::I32
        end
      end
    end

    # Validates a single defined function body within `mod`.
    #
    # Builds the local variable environment from the function's parameter types
    # and declared locals, pushes the function's control frame, validates all
    # instructions in `func.body`, and pops the control frame to verify the
    # return types.
    #
    # Parameters:
    # - `mod`: the enclosing `AST::Module`.
    # - `func`: the `AST::Function` whose body is validated.
    # - `func_idx`: zero-based index into `mod.functions` (excluding imports).
    #
    # Returns `Nil`.
    # Raises `Error::ValidationError` or a subclass if the function body is invalid.
    private def validate_function(mod : AST::Module, func : AST::Function, func_idx : UInt32) : Nil
      # Get function type
      type_idx = mod.function_types[func_idx]
      func_type = mod.types[type_idx]

      # Build local types (params + locals)
      locals = func_type.params.types.dup
      locals.concat(func.locals)

      # Create validation context
      ctx = Context.new(mod, locals, func_type.results)

      # Push function control frame
      ctx.push_control(
        ControlFrame::Kind::Function,
        AST::BlockType.type_idx(type_idx)
      )

      # Validate function body
      validate_expression(ctx, func.body)

      # Pop function frame
      ctx.pop_control
    end

    # Validates an expression (a sequence of instructions) within `ctx`.
    #
    # Parameters:
    # - `ctx`: the active `Context` tracking operand and control stacks.
    # - `expr`: the `AST::Expression` to validate.
    #
    # Returns `Nil`.
    # Raises `Error::ValidationError` or a subclass if any instruction is invalid.
    private def validate_expression(ctx : Context, expr : AST::Expression) : Nil
      expr.each do |instr|
        validate_instruction(ctx, instr)
      end
    end

    # Validates a constant expression used for global initializers or
    # element/data segment offsets.
    #
    # Ensures every instruction is permitted in a constant expression (numeric
    # and SIMD constants, `global.get`, `ref.null`, `ref.func`, and extended
    # `i32`/`i64` `add`/`sub`/`mul`) and verifies that the expression produces
    # `expected_type`.
    #
    # Parameters:
    # - `mod`: the enclosing `AST::Module`.
    # - `expr`: the constant `AST::Expression` to validate.
    # - `expected_type`: the `Types::ValueType` the expression must evaluate to.
    #
    # Returns `Nil`.
    # Raises `Error::ValidationError` or `Error::TypeMismatch` if invalid.
    private def validate_constant_expression(mod : AST::Module, expr : AST::Expression, expected_type : Types::ValueType) : Nil
      expr.each do |instr|
        case instr
        when AST::I32ConstInstruction, AST::I64ConstInstruction,
             AST::F32ConstInstruction, AST::F64ConstInstruction,
             AST::SimdConstInstruction
          # OK
        when AST::VarInstruction
          unless instr.opcode.global_get?
            raise Error::ValidationError.new("Invalid instruction in constant expression")
          end
        when AST::RefNullInstruction, AST::RefFuncInstruction
          # OK for reference types
        when AST::SimpleInstruction
          unless instr.opcode.i32_add? || instr.opcode.i32_sub? || instr.opcode.i32_mul? ||
                 instr.opcode.i64_add? || instr.opcode.i64_sub? || instr.opcode.i64_mul?
            raise Error::ValidationError.new("Invalid instruction in constant expression: #{instr.opcode}")
          end
        else
          raise Error::ValidationError.new("Invalid instruction in constant expression: #{instr.class}")
        end
      end

      # Create a temporary context to check the type
      temp_ctx = Context.new(mod, [] of Types::ValueType, Types::ResultType.new([expected_type]))
      temp_ctx.push_control(ControlFrame::Kind::Function, AST::BlockType.value(expected_type))
      validate_expression(temp_ctx, expr)
      temp_ctx.pop_control
    end

    # Validates a single WebAssembly instruction against the current `ctx`.
    #
    # Pops the instruction's expected operand types from `ctx`, checks any
    # index or immediate constraints, and pushes its result types.
    #
    # Parameters:
    # - `ctx`: the active `Context`.
    # - `instr`: the `AST::Instruction` to validate.
    #
    # Returns `Nil`.
    # Raises `Error::ValidationError` or a subclass if validation fails.
    private def validate_instruction(ctx : Context, instr : AST::Instruction) : Nil
      case instr
      when AST::SimpleInstruction
        validate_simple_instruction(ctx, instr)
      when AST::BlockInstruction
        validate_block_instruction(ctx, instr)
      when AST::IfInstruction
        validate_if_instruction(ctx, instr)
      when AST::BrInstruction
        validate_br_instruction(ctx, instr)
      when AST::BrTableInstruction
        validate_br_table_instruction(ctx, instr)
      when AST::CallInstruction
        validate_call_instruction(ctx, instr)
      when AST::CallIndirectInstruction
        validate_call_indirect_instruction(ctx, instr)
      when AST::VarInstruction
        validate_var_instruction(ctx, instr)
      when AST::MemoryInstruction
        validate_memory_instruction(ctx, instr)
      when AST::I32ConstInstruction
        ctx.push_type(Types::ValueType::I32)
      when AST::I64ConstInstruction
        ctx.push_type(Types::ValueType::I64)
      when AST::F32ConstInstruction
        ctx.push_type(Types::ValueType::F32)
      when AST::F64ConstInstruction
        ctx.push_type(Types::ValueType::F64)
      when AST::SelectTypedInstruction
        validate_select_typed(ctx, instr)
      when AST::RefNullInstruction
        ctx.push_type(instr.ref_type)
      when AST::RefFuncInstruction
        # Validate function index exists
        ctx.function_type(instr.func_idx)
        ctx.push_type(Types::ValueType::FuncRef)
      when AST::FcInstruction
        validate_fc_instruction(ctx, instr)
      when AST::MemoryInitInstruction
        validate_memory_init(ctx, instr)
      when AST::DataDropInstruction
        validate_data_drop(ctx, instr)
      when AST::MemoryCopyInstruction
        validate_memory_copy(ctx, instr)
      when AST::MemoryFillInstruction
        validate_memory_fill(ctx, instr)
      when AST::TableInitInstruction
        validate_table_init(ctx, instr)
      when AST::ElemDropInstruction
        validate_elem_drop(ctx, instr)
      when AST::TableCopyInstruction
        validate_table_copy(ctx, instr)
      when AST::TableGrowInstruction
        validate_table_grow(ctx, instr)
      when AST::TableSizeInstruction
        validate_table_size(ctx, instr)
      when AST::TableFillInstruction
        validate_table_fill(ctx, instr)
      when AST::MemorySizeGrowInstruction
        idx_type = memory_index_type(ctx.module, instr.mem_idx)
        if instr.opcode.memory_grow?
          ctx.pop_type(idx_type)
        end
        ctx.push_type(idx_type)
      when AST::TableInstruction
        idx_type = table_index_type(ctx.module, instr.table_idx)
        table_type = get_table_type(ctx.module, instr.table_idx)
        if instr.opcode.table_get?
          ctx.pop_type(idx_type)
          ctx.push_type(table_type.elem_type)
        else
          ctx.pop_type(table_type.elem_type)
          ctx.pop_type(idx_type)
        end
      when AST::SimdConstInstruction
        ctx.push_type(Types::ValueType::V128)
      when AST::SimdShuffleInstruction
        instr.lanes.each do |lane|
          if lane >= 32
            raise Error::ValidationError.new("Invalid shuffle lane index: #{lane} (must be < 32)")
          end
        end
        ctx.pop_type(Types::ValueType::V128)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      when AST::SimdLaneInstruction
        validate_simd_lane(ctx, instr)
      when AST::SimdMemInstruction
        validate_simd_mem(ctx, instr)
      when AST::SimdMemLaneInstruction
        validate_simd_mem_lane(ctx, instr)
      when AST::SimdInstruction
        validate_simd_instruction(ctx, instr)
      when AST::ReturnCallInstruction
        func_type = ctx.function_type(instr.func_idx)
        func_type.params.types.reverse_each { |t| ctx.pop_type(t) }
        ctx.mark_unreachable
      when AST::ReturnCallIndirectInstruction
        func_type = ctx.type_at(instr.type_idx)
        ctx.pop_type(table_index_type(ctx.module, instr.table_idx))
        func_type.params.types.reverse_each { |t| ctx.pop_type(t) }
        ctx.mark_unreachable
      when AST::CallRefInstruction
        func_type = ctx.type_at(instr.type_idx)
        ctx.pop_any_type
        func_type.params.types.reverse_each { |t| ctx.pop_type(t) }
        func_type.results.types.each { |t| ctx.push_type(t) }
      when AST::ReturnCallRefInstruction
        func_type = ctx.type_at(instr.type_idx)
        ctx.pop_any_type
        func_type.params.types.reverse_each { |t| ctx.pop_type(t) }
        ctx.mark_unreachable
      when AST::BrOnNullInstruction
        ref_t = ctx.pop_any_type
        if instr.opcode.br_on_null?
          ctx.push_type(ref_t) if ref_t
        end
      when AST::ThrowInstruction
        ctx.mark_unreachable
      when AST::TryTableInstruction
        ctx.push_control(ControlFrame::Kind::Block, instr.block_type)
        validate_expression(ctx, instr.body)
        ctx.pop_control
      when AST::GcSimpleInstruction
        validate_gc_simple(ctx, instr)
      when AST::GcTypeInstruction
        validate_gc_type(ctx, instr)
      when AST::GcStructFieldInstruction
        validate_gc_struct_field(ctx, instr)
      when AST::GcArrayNewFixedInstruction
        instr.count.times { ctx.pop_any_type }
        ctx.push_type(Types::ValueType::ArrayRef)
      when AST::GcArraySegInstruction
        validate_gc_array_seg(ctx, instr)
      when AST::GcArrayCopyInstruction
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
      when AST::GcRefCastInstruction
        ctx.pop_any_type
        if instr.gc_opcode.ref_test? || instr.gc_opcode.ref_test_null?
          ctx.push_type(Types::ValueType::I32)
        else
          ctx.push_type(Types::ValueType::AnyRef)
        end
      when AST::GcBrOnCastInstruction
        t = ctx.pop_any_type
        ctx.push_type(t) if t
      else
        raise "Unknown instruction type: #{instr.class}"
      end
    end

    private def validate_simple_instruction(ctx : Context, instr : AST::SimpleInstruction) : Nil
      case instr.opcode
      # Control
      when .unreachable?
        ctx.mark_unreachable
      when .throw_ref?
        ctx.pop_any_type
        ctx.mark_unreachable
      when .ref_eq?
        ctx.pop_any_type
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::I32)
      when .ref_as_non_null?
        t = ctx.pop_any_type
        ctx.push_type(t) if t
      when .nop?
        # No-op
      when .return?
        ctx.pop_types(ctx.return_type)
        ctx.mark_unreachable
      when .drop?
        ctx.pop_type
      when .select?
        ctx.pop_type(Types::ValueType::I32)
        t2 = ctx.pop_type
        t1 = ctx.pop_type
        unless t1 == t2
          raise Error::TypeMismatch.new(t1.to_s, t2.to_s)
        end
        ctx.push_type(t1)

        # i32 comparisons
      when .i32_eqz?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I32)
      when .i32_eq?, .i32_ne?, .i32_lt_s?, .i32_lt_u?, .i32_gt_s?, .i32_gt_u?, .i32_le_s?, .i32_le_u?, .i32_ge_s?, .i32_ge_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I32)

        # i64 comparisons
      when .i64_eqz?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::I32)
      when .i64_eq?, .i64_ne?, .i64_lt_s?, .i64_lt_u?, .i64_gt_s?, .i64_gt_u?, .i64_le_s?, .i64_le_u?, .i64_ge_s?, .i64_ge_u?
        ctx.pop_type(Types::ValueType::I64)
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::I32)

        # f32/f64 comparisons
      when .f32_eq?, .f32_ne?, .f32_lt?, .f32_gt?, .f32_le?, .f32_ge?
        ctx.pop_type(Types::ValueType::F32)
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::I32)
      when .f64_eq?, .f64_ne?, .f64_lt?, .f64_gt?, .f64_le?, .f64_ge?
        ctx.pop_type(Types::ValueType::F64)
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::I32)

        # i32 arithmetic
      when .i32_clz?, .i32_ctz?, .i32_popcnt?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I32)
      when .i32_add?, .i32_sub?, .i32_mul?, .i32_div_s?, .i32_div_u?, .i32_rem_s?, .i32_rem_u?,
           .i32_and?, .i32_or?, .i32_xor?, .i32_shl?, .i32_shr_s?, .i32_shr_u?, .i32_rotl?, .i32_rotr?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I32)

        # i64 arithmetic (similar pattern)
      when .i64_clz?, .i64_ctz?, .i64_popcnt?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::I64)
      when .i64_add?, .i64_sub?, .i64_mul?, .i64_div_s?, .i64_div_u?, .i64_rem_s?, .i64_rem_u?,
           .i64_and?, .i64_or?, .i64_xor?, .i64_shl?, .i64_shr_s?, .i64_shr_u?, .i64_rotl?, .i64_rotr?
        ctx.pop_type(Types::ValueType::I64)
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::I64)

        # f32/f64 arithmetic
      when .f32_abs?, .f32_neg?, .f32_ceil?, .f32_floor?, .f32_trunc?, .f32_nearest?, .f32_sqrt?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::F32)
      when .f32_add?, .f32_sub?, .f32_mul?, .f32_div?, .f32_min?, .f32_max?, .f32_copysign?
        ctx.pop_type(Types::ValueType::F32)
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::F32)
      when .f64_abs?, .f64_neg?, .f64_ceil?, .f64_floor?, .f64_trunc?, .f64_nearest?, .f64_sqrt?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::F64)
      when .f64_add?, .f64_sub?, .f64_mul?, .f64_div?, .f64_min?, .f64_max?, .f64_copysign?
        ctx.pop_type(Types::ValueType::F64)
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::F64)

        # Conversions
      when .i32_wrap_i64?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::I32)
      when .i32_trunc_f32_s?, .i32_trunc_f32_u?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::I32)
      when .i32_trunc_f64_s?, .i32_trunc_f64_u?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::I32)
      when .i64_extend_i32_s?, .i64_extend_i32_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I64)
      when .i64_trunc_f32_s?, .i64_trunc_f32_u?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::I64)
      when .i64_trunc_f64_s?, .i64_trunc_f64_u?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::I64)
      when .f32_convert_i32_s?, .f32_convert_i32_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::F32)
      when .f32_convert_i64_s?, .f32_convert_i64_u?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::F32)
      when .f32_demote_f64?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::F32)
      when .f64_convert_i32_s?, .f64_convert_i32_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::F64)
      when .f64_convert_i64_s?, .f64_convert_i64_u?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::F64)
      when .f64_promote_f32?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::F64)
      when .i32_reinterpret_f32?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::I32)
      when .i64_reinterpret_f64?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::I64)
      when .f32_reinterpret_i32?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::F32)
      when .f64_reinterpret_i64?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::F64)

        # Sign extension
      when .i32_extend8_s?, .i32_extend16_s?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I32)
      when .i64_extend8_s?, .i64_extend16_s?, .i64_extend32_s?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::I64)

        # Reference types
      when .ref_is_null?
        # Pop any reference type, push i32
        t = ctx.pop_type
        unless t.func_ref? || t.extern_ref?
          raise Error::TypeMismatch.new("reftype", t.to_s)
        end
        ctx.push_type(Types::ValueType::I32)
      else
        raise "Unhandled simple instruction: #{instr.opcode}"
      end
    end

    private def validate_block_instruction(ctx : Context, instr : AST::BlockInstruction) : Nil
      kind = instr.opcode.loop? ? ControlFrame::Kind::Loop : ControlFrame::Kind::Block
      ctx.push_control(kind, instr.block_type)
      validate_expression(ctx, instr.body)
      ctx.pop_control
    end

    private def validate_if_instruction(ctx : Context, instr : AST::IfInstruction) : Nil
      ctx.pop_type(Types::ValueType::I32)
      ctx.push_control(ControlFrame::Kind::If, instr.block_type)
      validate_expression(ctx, instr.then_body)

      if !instr.else_body.empty?
        # Reset to start of block for else
        frame = ctx.control_stack.peek
        ctx.type_stack.truncate(frame.height)
        frame.start_types.types.each { |t| ctx.type_stack.push(t) }

        validate_expression(ctx, instr.else_body)
      end

      ctx.pop_control
    end

    private def validate_br_instruction(ctx : Context, instr : AST::BrInstruction) : Nil
      frame = ctx.control_stack.label(instr.label_idx)
      # Branch to loop goes to start, branch to block/if goes to end
      target_types = frame.kind.loop? ? frame.start_types : frame.end_types
      ctx.pop_types(target_types)

      if instr.opcode.br?
        ctx.mark_unreachable
      else # br_if
        ctx.push_types(target_types)
      end
    end

    private def validate_br_table_instruction(ctx : Context, instr : AST::BrTableInstruction) : Nil
      ctx.pop_type(Types::ValueType::I32)

      # Get default target type
      default_frame = ctx.control_stack.label(instr.default_label)
      default_types = default_frame.kind.loop? ? default_frame.start_types : default_frame.end_types

      # All targets must have same type
      instr.labels.each do |label|
        frame = ctx.control_stack.label(label)
        target_types = frame.kind.loop? ? frame.start_types : frame.end_types
        unless target_types == default_types
          raise Error::ValidationError.new("br_table targets have inconsistent types")
        end
      end

      ctx.pop_types(default_types)
      ctx.mark_unreachable
    end

    private def validate_call_instruction(ctx : Context, instr : AST::CallInstruction) : Nil
      func_type = ctx.function_type(instr.func_idx)
      ctx.pop_types(func_type.params)
      ctx.push_types(func_type.results)
    end

    private def validate_call_indirect_instruction(ctx : Context, instr : AST::CallIndirectInstruction) : Nil
      ctx.pop_type(Types::ValueType::I32) # table index
      func_type = ctx.func_type(instr.type_idx)
      ctx.pop_types(func_type.params)
      ctx.push_types(func_type.results)
    end

    private def validate_var_instruction(ctx : Context, instr : AST::VarInstruction) : Nil
      case instr.opcode
      when .local_get?
        t = ctx.local_type(instr.index)
        ctx.push_type(t)
      when .local_set?, .local_tee?
        t = ctx.local_type(instr.index)
        ctx.pop_type(t)
        ctx.push_type(t) if instr.opcode.local_tee?
      when .global_get?
        t = ctx.global_type(instr.index).value_type
        ctx.push_type(t)
      when .global_set?
        global_type = ctx.global_type(instr.index)
        raise Error::ValidationError.new("Cannot set immutable global") unless global_type.mutable
        ctx.pop_type(global_type.value_type)
      end
    end

    private def validate_memory_instruction(ctx : Context, instr : AST::MemoryInstruction) : Nil
      # Check that memory exists
      raise Error::ValidationError.new("No memory defined") if ctx.module.memories.empty? && ctx.module.import_memory_count == 0

      case instr.opcode
      when .i32_load?, .i32_load8_s?, .i32_load8_u?, .i32_load16_s?, .i32_load16_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I32)
      when .i64_load?, .i64_load8_s?, .i64_load8_u?, .i64_load16_s?, .i64_load16_u?, .i64_load32_s?, .i64_load32_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I64)
      when .f32_load?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::F32)
      when .f64_load?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::F64)
      when .i32_store?, .i32_store8?, .i32_store16?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
      when .i64_store?, .i64_store8?, .i64_store16?, .i64_store32?
        ctx.pop_type(Types::ValueType::I64)
        ctx.pop_type(Types::ValueType::I32)
      when .f32_store?
        ctx.pop_type(Types::ValueType::F32)
        ctx.pop_type(Types::ValueType::I32)
      when .f64_store?
        ctx.pop_type(Types::ValueType::F64)
        ctx.pop_type(Types::ValueType::I32)
      end
    end

    private def validate_select_typed(ctx : Context, instr : AST::SelectTypedInstruction) : Nil
      ctx.pop_type(Types::ValueType::I32)
      raise Error::ValidationError.new("select must have exactly one type") unless instr.types.size == 1
      t = instr.types[0]
      ctx.pop_type(t)
      ctx.pop_type(t)
      ctx.push_type(t)
    end

    # FC instruction validation

    private def validate_fc_instruction(ctx : Context, instr : AST::FcInstruction) : Nil
      # Saturating truncate operations
      case instr.fc_opcode
      when .i32_trunc_sat_f32_s?, .i32_trunc_sat_f32_u?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::I32)
      when .i32_trunc_sat_f64_s?, .i32_trunc_sat_f64_u?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::I32)
      when .i64_trunc_sat_f32_s?, .i64_trunc_sat_f32_u?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::I64)
      when .i64_trunc_sat_f64_s?, .i64_trunc_sat_f64_u?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::I64)
      else
        raise Error::ValidationError.new("Unknown FC opcode: #{instr.fc_opcode}")
      end
    end

    private def validate_memory_init(ctx : Context, instr : AST::MemoryInitInstruction) : Nil
      # Validate data segment exists
      raise Error::ValidationError.new("Data segment index out of bounds: #{instr.data_idx}") if instr.data_idx >= ctx.module.data.size
      # Validate memory exists
      raise Error::ValidationError.new("Memory index out of bounds: #{instr.mem_idx}") if instr.mem_idx >= ctx.module.memories.size
      # Pop: i32 (size), i32 (offset in data), i32 (dest in memory)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
    end

    private def validate_data_drop(ctx : Context, instr : AST::DataDropInstruction) : Nil
      # Validate data segment exists
      raise Error::ValidationError.new("Data segment index out of bounds: #{instr.data_idx}") if instr.data_idx >= ctx.module.data.size
    end

    private def validate_memory_copy(ctx : Context, instr : AST::MemoryCopyInstruction) : Nil
      # Validate memories exist
      raise Error::ValidationError.new("Dest memory index out of bounds: #{instr.dest_mem}") if instr.dest_mem >= ctx.module.memories.size
      raise Error::ValidationError.new("Src memory index out of bounds: #{instr.src_mem}") if instr.src_mem >= ctx.module.memories.size
      # Pop: i32 (size), i32 (src offset), i32 (dest offset)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
    end

    private def validate_memory_fill(ctx : Context, instr : AST::MemoryFillInstruction) : Nil
      # Validate memory exists
      raise Error::ValidationError.new("Memory index out of bounds: #{instr.mem_idx}") if instr.mem_idx >= ctx.module.memories.size
      # Pop: i32 (size), i32 (value), i32 (offset)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
    end

    private def validate_table_init(ctx : Context, instr : AST::TableInitInstruction) : Nil
      # Validate element segment exists
      raise Error::ValidationError.new("Element segment index out of bounds: #{instr.elem_idx}") if instr.elem_idx >= ctx.module.elements.size
      # Validate table exists
      raise Error::ValidationError.new("Table index out of bounds: #{instr.table_idx}") if instr.table_idx >= ctx.module.tables.size
      # Pop: i32 (size), i32 (offset in elem), i32 (dest in table)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
    end

    private def validate_elem_drop(ctx : Context, instr : AST::ElemDropInstruction) : Nil
      # Validate element segment exists
      raise Error::ValidationError.new("Element segment index out of bounds: #{instr.elem_idx}") if instr.elem_idx >= ctx.module.elements.size
    end

    private def validate_table_copy(ctx : Context, instr : AST::TableCopyInstruction) : Nil
      # Validate tables exist
      raise Error::ValidationError.new("Dest table index out of bounds: #{instr.dest_table}") if instr.dest_table >= ctx.module.tables.size
      raise Error::ValidationError.new("Src table index out of bounds: #{instr.src_table}") if instr.src_table >= ctx.module.tables.size
      # Pop: i32 (size), i32 (src offset), i32 (dest offset)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(Types::ValueType::I32)
    end

    private def validate_table_grow(ctx : Context, instr : AST::TableGrowInstruction) : Nil
      # Validate table exists
      raise Error::ValidationError.new("Table index out of bounds: #{instr.table_idx}") if instr.table_idx >= ctx.module.tables.size
      # Get table type
      table = ctx.module.tables[instr.table_idx]
      # Pop: i32 (delta), ref_type (init value)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(table.elem_type)
      # Push: i32 (old size or -1)
      ctx.push_type(Types::ValueType::I32)
    end

    private def validate_table_size(ctx : Context, instr : AST::TableSizeInstruction) : Nil
      # Validate table exists
      raise Error::ValidationError.new("Table index out of bounds: #{instr.table_idx}") if instr.table_idx >= ctx.module.tables.size
      # Push: i32 (size)
      ctx.push_type(Types::ValueType::I32)
    end

    private def validate_table_fill(ctx : Context, instr : AST::TableFillInstruction) : Nil
      # Validate table exists
      raise Error::ValidationError.new("Table index out of bounds: #{instr.table_idx}") if instr.table_idx >= ctx.module.tables.size
      # Get table type
      table = ctx.module.tables[instr.table_idx]
      # Pop: i32 (size), ref_type (value), i32 (offset)
      ctx.pop_type(Types::ValueType::I32)
      ctx.pop_type(table.elem_type)
      ctx.pop_type(Types::ValueType::I32)
    end

    private def get_table_type(mod : AST::Module, table_idx : UInt32) : Types::TableType
      imported = mod.imports.select(&.kind.table?)
      if table_idx < imported.size
        imported[table_idx].descriptor.as(AST::Import::TableImport).table_type
      else
        local_idx = table_idx - imported.size
        raise Error::ValidationError.new("Table index out of bounds: #{table_idx}") if local_idx >= mod.tables.size
        mod.tables[local_idx]
      end
    end

    private def validate_simd_lane(ctx : Context, instr : AST::SimdLaneInstruction) : Nil
      max_lanes = case instr.simd_opcode
                  when .i8x16_extract_lane_s?, .i8x16_extract_lane_u?, .i8x16_replace_lane?                   then 16_u8
                  when .i16x8_extract_lane_s?, .i16x8_extract_lane_u?, .i16x8_replace_lane?                   then 8_u8
                  when .i32x4_extract_lane?, .i32x4_replace_lane?, .f32x4_extract_lane?, .f32x4_replace_lane? then 4_u8
                  else                                                                                             2_u8
                  end
      if instr.lane >= max_lanes
        raise Error::ValidationError.new("Invalid SIMD lane index: #{instr.lane} (must be < #{max_lanes})")
      end

      case instr.simd_opcode
      when .i8x16_extract_lane_s?, .i8x16_extract_lane_u?,
           .i16x8_extract_lane_s?, .i16x8_extract_lane_u?,
           .i32x4_extract_lane?
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::I32)
      when .i64x2_extract_lane?
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::I64)
      when .f32x4_extract_lane?
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::F32)
      when .f64x2_extract_lane?
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::F64)
      when .i8x16_replace_lane?, .i16x8_replace_lane?, .i32x4_replace_lane?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      when .i64x2_replace_lane?
        ctx.pop_type(Types::ValueType::I64)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      when .f32x4_replace_lane?
        ctx.pop_type(Types::ValueType::F32)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      when .f64x2_replace_lane?
        ctx.pop_type(Types::ValueType::F64)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      end
    end

    private def validate_simd_mem(ctx : Context, instr : AST::SimdMemInstruction) : Nil
      idx_type = memory_index_type(ctx.module, instr.memarg.mem_idx)
      max_align = case instr.simd_opcode
                  when .v128_load?, .v128_store? then 4_u32
                  when .v128_load8x8_s?, .v128_load8x8_u?, .v128_load16x4_s?, .v128_load16x4_u?,
                       .v128_load32x2_s?, .v128_load32x2_u?, .v128_load64_splat?, .v128_load64_zero? then 3_u32
                  when .v128_load32_splat?, .v128_load32_zero? then 2_u32
                  when .v128_load16_splat?                     then 1_u32
                  else                                              0_u32
                  end
      if instr.memarg.align > max_align
        raise Error::ValidationError.new("Alignment must not be larger than natural alignment (#{instr.memarg.align} > #{max_align})")
      end
      if instr.simd_opcode.v128_store?
        ctx.pop_type(Types::ValueType::V128)
        ctx.pop_type(idx_type)
      else
        ctx.pop_type(idx_type)
        ctx.push_type(Types::ValueType::V128)
      end
    end

    private def validate_simd_mem_lane(ctx : Context, instr : AST::SimdMemLaneInstruction) : Nil
      idx_type = memory_index_type(ctx.module, instr.memarg.mem_idx)
      max_lanes, max_align = case instr.simd_opcode
                             when .v128_load8_lane?, .v128_store8_lane?   then {16_u8, 0_u32}
                             when .v128_load16_lane?, .v128_store16_lane? then {8_u8, 1_u32}
                             when .v128_load32_lane?, .v128_store32_lane? then {4_u8, 2_u32}
                             else                                              {2_u8, 3_u32}
                             end
      if instr.lane >= max_lanes
        raise Error::ValidationError.new("Invalid SIMD lane index: #{instr.lane} (must be < #{max_lanes})")
      end
      if instr.memarg.align > max_align
        raise Error::ValidationError.new("Alignment must not be larger than natural alignment (#{instr.memarg.align} > #{max_align})")
      end
      ctx.pop_type(Types::ValueType::V128)
      ctx.pop_type(idx_type)
      unless instr.simd_opcode.v128_store8_lane? || instr.simd_opcode.v128_store16_lane? ||
             instr.simd_opcode.v128_store32_lane? || instr.simd_opcode.v128_store64_lane?
        ctx.push_type(Types::ValueType::V128)
      end
    end

    private def validate_simd_instruction(ctx : Context, instr : AST::SimdInstruction) : Nil
      case instr.simd_opcode
      when .i8x16_splat?, .i16x8_splat?, .i32x4_splat?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::V128)
      when .i64x2_splat?
        ctx.pop_type(Types::ValueType::I64)
        ctx.push_type(Types::ValueType::V128)
      when .f32x4_splat?
        ctx.pop_type(Types::ValueType::F32)
        ctx.push_type(Types::ValueType::V128)
      when .f64x2_splat?
        ctx.pop_type(Types::ValueType::F64)
        ctx.push_type(Types::ValueType::V128)
      when .v128_any_true?, .i8x16_all_true?, .i8x16_bitmask?,
           .i16x8_all_true?, .i16x8_bitmask?,
           .i32x4_all_true?, .i32x4_bitmask?,
           .i64x2_all_true?, .i64x2_bitmask?
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::I32)
      when .i8x16_shl?, .i8x16_shr_s?, .i8x16_shr_u?,
           .i16x8_shl?, .i16x8_shr_s?, .i16x8_shr_u?,
           .i32x4_shl?, .i32x4_shr_s?, .i32x4_shr_u?,
           .i64x2_shl?, .i64x2_shr_s?, .i64x2_shr_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      when .v128_bitselect?,
           .f32x4_relaxed_madd?, .f32x4_relaxed_nmadd?,
           .f64x2_relaxed_madd?, .f64x2_relaxed_nmadd?,
           .i8x16_relaxed_laneselect?, .i16x8_relaxed_laneselect?,
           .i32x4_relaxed_laneselect?, .i64x2_relaxed_laneselect?,
           .i32x4_relaxed_dot_i8x16_i7x16_add_s?
        ctx.pop_type(Types::ValueType::V128)
        ctx.pop_type(Types::ValueType::V128)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      when .v128_not?, .f32x4_demote_f64x2_zero?, .f64x2_promote_low_f32x4?,
           .i8x16_abs?, .i8x16_neg?, .i8x16_popcnt?,
           .f32x4_ceil?, .f32x4_floor?, .f32x4_trunc?, .f32x4_nearest?,
           .f64x2_ceil?, .f64x2_floor?, .f64x2_trunc?, .f64x2_nearest?,
           .i16x8_extadd_pairwise_i8x16_s?, .i16x8_extadd_pairwise_i8x16_u?,
           .i32x4_extadd_pairwise_i16x8_s?, .i32x4_extadd_pairwise_i16x8_u?,
           .i16x8_abs?, .i16x8_neg?,
           .i16x8_extend_low_i8x16_s?, .i16x8_extend_high_i8x16_s?,
           .i16x8_extend_low_i8x16_u?, .i16x8_extend_high_i8x16_u?,
           .i32x4_abs?, .i32x4_neg?,
           .i32x4_extend_low_i16x8_s?, .i32x4_extend_high_i16x8_s?,
           .i32x4_extend_low_i16x8_u?, .i32x4_extend_high_i16x8_u?,
           .i64x2_abs?, .i64x2_neg?,
           .i64x2_extend_low_i32x4_s?, .i64x2_extend_high_i32x4_s?,
           .i64x2_extend_low_i32x4_u?, .i64x2_extend_high_i32x4_u?,
           .f32x4_abs?, .f32x4_neg?, .f32x4_sqrt?,
           .f64x2_abs?, .f64x2_neg?, .f64x2_sqrt?,
           .i32x4_trunc_sat_f32x4_s?, .i32x4_trunc_sat_f32x4_u?,
           .f32x4_convert_i32x4_s?, .f32x4_convert_i32x4_u?,
           .i32x4_trunc_sat_f64x2_s_zero?, .i32x4_trunc_sat_f64x2_u_zero?,
           .f64x2_convert_low_i32x4_s?, .f64x2_convert_low_i32x4_u?,
           .i32x4_relaxed_trunc_f32x4_s?, .i32x4_relaxed_trunc_f32x4_u?,
           .i32x4_relaxed_trunc_f64x2_s_zero?, .i32x4_relaxed_trunc_f64x2_u_zero?
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      else
        # All remaining SIMD instructions are binary (v128, v128) -> v128
        ctx.pop_type(Types::ValueType::V128)
        ctx.pop_type(Types::ValueType::V128)
        ctx.push_type(Types::ValueType::V128)
      end
    end

    private def validate_gc_simple(ctx : Context, instr : AST::GcSimpleInstruction) : Nil
      case instr.gc_opcode
      when .array_len?
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::I32)
      when .ref_i31?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::I31Ref)
      when .i31_get_s?, .i31_get_u?
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::I32)
      when .any_convert_extern?
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::AnyRef)
      when .extern_convert_any?
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::ExternRef)
      end
    end

    private def validate_gc_type(ctx : Context, instr : AST::GcTypeInstruction) : Nil
      case instr.gc_opcode
      when .struct_new?
        if st = ctx.module.sub_types[instr.type_idx]?.try(&.struct_type?)
          st.fields.size.times { ctx.pop_any_type }
        end
        ctx.push_type(Types::ValueType::StructRef)
      when .struct_new_default?
        ctx.push_type(Types::ValueType::StructRef)
      when .array_new?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::ArrayRef)
      when .array_new_default?
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::ArrayRef)
      when .array_get?, .array_get_s?, .array_get_u?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::I32)
      when .array_set?
        ctx.pop_any_type
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
      when .array_fill?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
      end
    end

    private def validate_gc_struct_field(ctx : Context, instr : AST::GcStructFieldInstruction) : Nil
      if instr.gc_opcode.struct_set?
        ctx.pop_any_type
        ctx.pop_any_type
      else
        ctx.pop_any_type
        ctx.push_type(Types::ValueType::I32)
      end
    end

    private def validate_gc_array_seg(ctx : Context, instr : AST::GcArraySegInstruction) : Nil
      case instr.gc_opcode
      when .array_new_data?, .array_new_elem?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
        ctx.push_type(Types::ValueType::ArrayRef)
      when .array_init_data?, .array_init_elem?
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_type(Types::ValueType::I32)
        ctx.pop_any_type
      end
    end
  end
end
