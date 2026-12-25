module Awsm::Validation
  # :nodoc:
  # Operand and result types of the instructions whose type does not depend on
  # the module.
  module Signatures
    extend self

    private alias Type = Types::ValueType
    private alias Op = AST::Opcode
    private alias Simd = AST::SimdOpcode

    # Takes *count* operands of type *operand* and produces one *result*.
    record Uniform, operand : Types::ValueType, count : Int32, result : Types::ValueType

    # Signature of a scalar numeric instruction, or `nil` for any other opcode.
    def numeric(opcode : AST::Opcode) : Uniform?
      case opcode
      when Op::I32Eqz                        then Uniform.new(Type::I32, 1, Type::I32)
      when Op::I32Eq..Op::I32GeU             then Uniform.new(Type::I32, 2, Type::I32)
      when Op::I64Eqz                        then Uniform.new(Type::I64, 1, Type::I32)
      when Op::I64Eq..Op::I64GeU             then Uniform.new(Type::I64, 2, Type::I32)
      when Op::F32Eq..Op::F32Ge              then Uniform.new(Type::F32, 2, Type::I32)
      when Op::F64Eq..Op::F64Ge              then Uniform.new(Type::F64, 2, Type::I32)
      when Op::I32Clz..Op::I32Popcnt         then Uniform.new(Type::I32, 1, Type::I32)
      when Op::I32Add..Op::I32Rotr           then Uniform.new(Type::I32, 2, Type::I32)
      when Op::I64Clz..Op::I64Popcnt         then Uniform.new(Type::I64, 1, Type::I64)
      when Op::I64Add..Op::I64Rotr           then Uniform.new(Type::I64, 2, Type::I64)
      when Op::F32Abs..Op::F32Sqrt           then Uniform.new(Type::F32, 1, Type::F32)
      when Op::F32Add..Op::F32Copysign       then Uniform.new(Type::F32, 2, Type::F32)
      when Op::F64Abs..Op::F64Sqrt           then Uniform.new(Type::F64, 1, Type::F64)
      when Op::F64Add..Op::F64Copysign       then Uniform.new(Type::F64, 2, Type::F64)
      when Op::I32Extend8S                   then Uniform.new(Type::I32, 1, Type::I32)
      when Op::I32Extend16S                  then Uniform.new(Type::I32, 1, Type::I32)
      when Op::I64Extend8S..Op::I64Extend32S then Uniform.new(Type::I64, 1, Type::I64)
      else                                        conversion(opcode)
      end
    end

    private def conversion(opcode : AST::Opcode) : Uniform?
      case opcode
      when Op::I32WrapI64                                                then Uniform.new(Type::I64, 1, Type::I32)
      when Op::I32TruncF32S, Op::I32TruncF32U, Op::I32ReinterpretF32     then Uniform.new(Type::F32, 1, Type::I32)
      when Op::I32TruncF64S, Op::I32TruncF64U                            then Uniform.new(Type::F64, 1, Type::I32)
      when Op::I64ExtendI32S, Op::I64ExtendI32U                          then Uniform.new(Type::I32, 1, Type::I64)
      when Op::I64TruncF32S, Op::I64TruncF32U                            then Uniform.new(Type::F32, 1, Type::I64)
      when Op::I64TruncF64S, Op::I64TruncF64U, Op::I64ReinterpretF64     then Uniform.new(Type::F64, 1, Type::I64)
      when Op::F32ConvertI32S, Op::F32ConvertI32U, Op::F32ReinterpretI32 then Uniform.new(Type::I32, 1, Type::F32)
      when Op::F32ConvertI64S, Op::F32ConvertI64U                        then Uniform.new(Type::I64, 1, Type::F32)
      when Op::F32DemoteF64                                              then Uniform.new(Type::F64, 1, Type::F32)
      when Op::F64ConvertI32S, Op::F64ConvertI32U                        then Uniform.new(Type::I32, 1, Type::F64)
      when Op::F64ConvertI64S, Op::F64ConvertI64U, Op::F64ReinterpretI64 then Uniform.new(Type::I64, 1, Type::F64)
      when Op::F64PromoteF32                                             then Uniform.new(Type::F32, 1, Type::F64)
      end
    end

    # Signature of a saturating truncation, or `nil` for any other opcode.
    def truncation(opcode : AST::FcOpcode) : Uniform?
      case opcode
      when .i32_trunc_sat_f32_s?, .i32_trunc_sat_f32_u? then Uniform.new(Type::F32, 1, Type::I32)
      when .i32_trunc_sat_f64_s?, .i32_trunc_sat_f64_u? then Uniform.new(Type::F64, 1, Type::I32)
      when .i64_trunc_sat_f32_s?, .i64_trunc_sat_f32_u? then Uniform.new(Type::F32, 1, Type::I64)
      when .i64_trunc_sat_f64_s?, .i64_trunc_sat_f64_u? then Uniform.new(Type::F64, 1, Type::I64)
      end
    end

    # Type of the value a scalar load or store moves.
    def accessed(opcode : AST::Opcode) : Types::ValueType
      case opcode
      when Op::I32Load, Op::I32Load8S..Op::I32Load16U, Op::I32Store, Op::I32Store8, Op::I32Store16
        Type::I32
      when Op::F32Load, Op::F32Store then Type::F32
      when Op::F64Load, Op::F64Store then Type::F64
      else                                Type::I64
      end
    end

    # Operands after the address, and the result, of an atomic access.
    def atomic(opcode : AST::AtomicOpcode) : {Array(Types::ValueType), Types::ValueType?}
      type = opcode.value_type
      case opcode.operation
      in .fence?, .pause?, .publish? then {[] of Types::ValueType, nil}
      in .load?                      then {[] of Types::ValueType, type}
      in .store?                     then {[type], nil}
      in .wait?                      then {[type, Type::I64], Type::I32}
      in .cmpxchg?                   then {[type, type], type}
      in .notify?, .add?, .sub?, .and?, .or?, .xor?, .xchg?
        {[type], type}
      end
    end

    # Number and unpacked type of the lanes a lane instruction addresses.
    def lanes(opcode : AST::SimdOpcode) : {Int32, Types::ValueType}
      case opcode
      when .i8x16_extract_lane_s?, .i8x16_extract_lane_u?, .i8x16_replace_lane? then {16, Type::I32}
      when .i16x8_extract_lane_s?, .i16x8_extract_lane_u?, .i16x8_replace_lane? then {8, Type::I32}
      when .i32x4_extract_lane?, .i32x4_replace_lane?                           then {4, Type::I32}
      when .i64x2_extract_lane?, .i64x2_replace_lane?                           then {2, Type::I64}
      when .f32x4_extract_lane?, .f32x4_replace_lane?                           then {4, Type::F32}
      when .f64x2_extract_lane?, .f64x2_replace_lane?                           then {2, Type::F64}
      else                                                                           raise Error::ValidationError.new("#{opcode} does not address a lane")
      end
    end

    # Operands and result of a vector instruction without immediates.
    def vector(opcode : AST::SimdOpcode) : {Array(Types::ValueType), Types::ValueType}
      case opcode
      when .i8x16_splat?, .i16x8_splat?, .i32x4_splat? then {[Type::I32], Type::V128}
      when .i64x2_splat?                               then {[Type::I64], Type::V128}
      when .f32x4_splat?                               then {[Type::F32], Type::V128}
      when .f64x2_splat?                               then {[Type::F64], Type::V128}
      when .v128_any_true?,
           .i8x16_all_true?, .i16x8_all_true?, .i32x4_all_true?, .i64x2_all_true?,
           .i8x16_bitmask?, .i16x8_bitmask?, .i32x4_bitmask?, .i64x2_bitmask?
        {UNARY, Type::I32}
      when .i8x16_shl?, .i8x16_shr_s?, .i8x16_shr_u?, .i16x8_shl?, .i16x8_shr_s?, .i16x8_shr_u?,
           .i32x4_shl?, .i32x4_shr_s?, .i32x4_shr_u?, .i64x2_shl?, .i64x2_shr_s?, .i64x2_shr_u?
        {SHIFT, Type::V128}
      when .v128_bitselect?,
           .i8x16_relaxed_laneselect?, .i16x8_relaxed_laneselect?,
           .i32x4_relaxed_laneselect?, .i64x2_relaxed_laneselect?,
           .f32x4_relaxed_madd?, .f32x4_relaxed_nmadd?, .f64x2_relaxed_madd?, .f64x2_relaxed_nmadd?,
           .i32x4_relaxed_dot_i8x16_i7x16_add_s?
        {TERNARY, Type::V128}
      else
        {unary?(opcode) ? UNARY : BINARY, Type::V128}
      end
    end

    private UNARY   = [Type::V128]
    private BINARY  = [Type::V128, Type::V128]
    private TERNARY = [Type::V128, Type::V128, Type::V128]
    private SHIFT   = [Type::V128, Type::I32]

    private def unary?(opcode : AST::SimdOpcode) : Bool
      case opcode
      when Simd::V128Not, Simd::I8x16Abs, Simd::I8x16Neg, Simd::I8x16Popcnt,
           Simd::I16x8Abs, Simd::I16x8Neg, Simd::I32x4Abs, Simd::I32x4Neg,
           Simd::I64x2Abs, Simd::I64x2Neg, Simd::F32x4Abs, Simd::F32x4Neg,
           Simd::F32x4Sqrt, Simd::F32x4Ceil, Simd::F32x4Floor, Simd::F32x4Trunc,
           Simd::F32x4Nearest, Simd::F64x2Abs, Simd::F64x2Neg, Simd::F64x2Sqrt,
           Simd::F64x2Ceil, Simd::F64x2Floor, Simd::F64x2Trunc, Simd::F64x2Nearest,
           Simd::I16x8ExtendLowI8x16S, Simd::I16x8ExtendLowI8x16U, Simd::I16x8ExtendHighI8x16S, Simd::I16x8ExtendHighI8x16U,
           Simd::I32x4ExtendLowI16x8S, Simd::I32x4ExtendLowI16x8U, Simd::I32x4ExtendHighI16x8S, Simd::I32x4ExtendHighI16x8U,
           Simd::I32x4TruncSatF32x4S, Simd::I32x4TruncSatF32x4U, Simd::I32x4TruncSatF64x2SZero, Simd::I32x4TruncSatF64x2UZero,
           Simd::I32x4RelaxedTruncF32x4S, Simd::I32x4RelaxedTruncF32x4U, Simd::I32x4RelaxedTruncF64x2SZero, Simd::I32x4RelaxedTruncF64x2UZero,
           Simd::I64x2ExtendLowI32x4S, Simd::I64x2ExtendLowI32x4U, Simd::I64x2ExtendHighI32x4S, Simd::I64x2ExtendHighI32x4U,
           Simd::F32x4DemoteF64x2Zero, Simd::F32x4ConvertI32x4S, Simd::F32x4ConvertI32x4U, Simd::F64x2PromoteLowF32x4,
           Simd::F64x2ConvertLowI32x4S, Simd::F64x2ConvertLowI32x4U, Simd::I16x8ExtaddPairwiseI8x16S, Simd::I16x8ExtaddPairwiseI8x16U,
           Simd::I32x4ExtaddPairwiseI16x8S, Simd::I32x4ExtaddPairwiseI16x8U
        true
      else
        false
      end
    end
  end
end
