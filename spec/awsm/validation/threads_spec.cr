require "../../spec_helper"

private def validate(source : String) : Nil
  Awsm::Validation::Validator.validate(Awsm::Text::Parser.parse(source))
end

private def validate_code(code : String, memory = "(memory 1 1 shared)") : Nil
  validate("(module #{memory} (func #{code}))")
end

describe "Threads" do
  it "requires a maximum of shared memories" do
    validate("(module (memory 1 1 shared))")
    ["(memory 1 shared)", %[(import "m" "m" (memory 1 shared))]].each do |memory|
      expect_raises(Awsm::Error::ValidationError, "shared memory must have maximum") { validate("(module #{memory})") }
    end
  end

  it "checks the types of every atomic instruction" do
    Awsm::AST::AtomicOpcode.each do |opcode|
      # Not part of the threads proposal.
      next if opcode.pause? || opcode.publish?
      type = opcode.value_type.to_s
      operands, result = case opcode.operation
                         in .fence?, .pause?, .publish? then { %w[], nil }
                         in .load?                      then { %w[i32], type }
                         in .store?                     then {["i32", type], nil}
                         in .wait?                      then {["i32", type, "i64"], "i32"}
                         in .cmpxchg?                   then {["i32", type, type], type}
                         in .notify?, .add?, .sub?, .and?, .or?, .xor?, .xchg?
                           {["i32", type], type}
                         end
      constants = operands.map { |operand| "(#{operand}.const 0)" }
      code = ->(values : Array(String)) { "#{"(result #{result})" if result} #{values.join(' ')} #{opcode.to_name}" }
      # Atomic accesses do not need a shared memory.
      validate_code(code.call(constants))
      validate_code(code.call(constants), "(memory 1)")
      constants.each_index do |index|
        wrong = constants.dup
        wrong[index] = "(f32.const 0)"
        expect_raises(Awsm::Error::ValidationError) { validate_code(code.call(wrong)) }
      end
      next if opcode.atomic_fence?
      expect_raises(Awsm::Error::ValidationError, "memory") { validate_code(code.call(constants), "") }
    end
  end

  it "takes addresses of the type of the memory" do
    validate_code("(drop (i32.atomic.load (i64.const 0)))", "(memory i64 1 1 shared)")
    expect_raises(Awsm::Error::ValidationError) { validate_code("(drop (i32.atomic.load (i32.const 0)))", "(memory i64 1 1 shared)") }
  end

  it "requires natural alignment, neither more nor less" do
    validate_code("(drop (i32.atomic.load align=4 (i32.const 0)))")
    {1, 2, 8}.each do |align|
      expect_raises(Awsm::Error::ValidationError, "align") { validate_code("(drop (i32.atomic.load align=#{align} (i32.const 0)))") }
    end
  end

  it "allows a fence without a memory" do
    validate_code("atomic.fence", "")
  end
end
