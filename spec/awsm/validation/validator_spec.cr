require "../../spec_helper"

private def compile_module(wat : String) : Awsm::AST::Module
  mod = Awsm::Text::Parser.parse(wat)
  bytes = Awsm::Binary::Encoder.encode(mod)
  Awsm::Binary::Parser.parse(bytes)
end

describe Awsm::Validation::Validator do
  describe ".validate" do
    it "validates a simple add function" do
      mod = compile_module(<<-WAT
      (module
        (func (param i32 i32) (result i32)
          local.get 0
          local.get 1
          i32.add))
      WAT
      )

      Awsm::Validation::Validator.validate(mod)
      # Should not raise
    end

    it "rejects type mismatch in add" do
      mod = compile_module(<<-WAT
      (module
        (func (param i32) (result i32)
          local.get 0
          i64.const 1
          i32.add))
      WAT
      )

      error = expect_raises(Awsm::Error::ValidationError, "function 0: ") { Awsm::Validation::Validator.validate(mod) }
      error.cause.should be_a(Awsm::Error::TypeMismatch)
    end

    it "validates local variables" do
      mod = compile_module(<<-WAT
      (module
        (func (result i32)
          (local i32)
          i32.const 42
          local.set 0
          local.get 0))
      WAT
      )

      Awsm::Validation::Validator.validate(mod)
      # Should not raise
    end

    it "rejects invalid local index" do
      mod = compile_module(<<-WAT
      (module
        (func
          local.get 10))
      WAT
      )

      error = expect_raises(Awsm::Error::ValidationError, "function 0: ") { Awsm::Validation::Validator.validate(mod) }
      error.cause.should be_a(Awsm::Error::InvalidLocalIndex)
    end

    it "validates control flow" do
      mod = compile_module(<<-WAT
      (module
        (func (param i32) (result i32)
          local.get 0
          if (result i32)
            i32.const 1
          else
            i32.const 2
          end))
      WAT
      )

      Awsm::Validation::Validator.validate(mod)
      # Should not raise
    end

    it "validates block return types" do
      mod = compile_module(<<-WAT
      (module
        (func (result i32)
          block (result i32)
            i32.const 42
          end))
      WAT
      )

      Awsm::Validation::Validator.validate(mod)
      # Should not raise
    end

    it "validates branch instructions" do
      mod = compile_module(<<-WAT
      (module
        (func (param i32) (result i32)
          block (result i32)
            i32.const 42
            local.get 0
            br_if 0
            drop
            i32.const 0
          end))
      WAT
      )

      Awsm::Validation::Validator.validate(mod)
      # Should not raise
    end

    it "rejects stack underflow" do
      mod = compile_module(<<-WAT
      (module
        (func (result i32)
          i32.add
          i32.const 0))
      WAT
      )

      expect_raises(Awsm::Error::ValidationError) do
        Awsm::Validation::Validator.validate(mod)
      end
    end

    it "checks definitions outside of functions" do
      {
        "(start 0)"                                                        => Awsm::Error::InvalidFunctionIndex,
        "(memory 2 1)"                                                     => Awsm::Error::ValidationError,
        "(memory 65537)"                                                   => Awsm::Error::ValidationError,
        "(table 1 (ref func))"                                             => Awsm::Error::ValidationError,
        "(global i32 (i64.const 0))"                                       => Awsm::Error::TypeMismatch,
        "(func) (start 0) (export \"a\" (func 0)) (export \"a\" (func 0))" => Awsm::Error::ValidationError,
        "(tag (result i32))"                                               => Awsm::Error::ValidationError,
        "(type (sub final (func))) (type (sub 0 (func)))"                  => Awsm::Error::ValidationError,
      }.each do |source, error|
        expect_raises(error) { Awsm::Validation::Validator.validate(Awsm::Text::Parser.parse(source)) }
      end
    end

    it "rejects references to functions of unknown type" do
      mod = Awsm::Text::Parser.parse("(type (func)) (func (type 9)) (table 1 (ref null 0) (ref.func 0))")
      expect_raises(Awsm::Error::InvalidTypeIndex) { Awsm::Validation::Validator.validate(mod) }
    end

    it "bounds the size of types" do
      parameters = "i32 " * (Awsm::Validation::Validator::MAX_ARITY + 1)
      fields = "i32 " * (Awsm::Validation::Validator::MAX_FIELDS + 1)
      ["(type (func (param #{parameters})))", "(type (struct (field #{fields})))"].each do |source|
        expect_raises(Awsm::Error::ValidationError) { Awsm::Validation::Validator.validate(Awsm::Text::Parser.parse(source)) }
      end
    end

    it "accepts memories up to the largest size" do
      pages = Awsm::Validation::Validator::MAX_PAGES64
      mod = Awsm::Text::Parser.parse("(memory i64 0 #{pages}) (memory 0 #{Awsm::Validation::Validator::MAX_PAGES})")
      Awsm::Validation::Validator.validate(mod)
    end

    it "resolves equal types of modules sharing a registry to the same type" do
      registry = Awsm::Types::TypeRegistry.new
      one = Awsm::Validation::Validator.validate(Awsm::Text::Parser.parse("(type (struct)) (type (func (param i32)))"), registry)
      two = Awsm::Validation::Validator.validate(Awsm::Text::Parser.parse("(type (func (param i32)))"), registry)
      one[1_u32].should be(two[0_u32])
    end

    it "handles nesting deeper than the parsers allow" do
      body = [] of Awsm::AST::Instruction
      100_000.times do
        body = [Awsm::AST::BlockInstruction.new(Awsm::AST::Opcode::Block, Awsm::AST::BlockType.empty, body)] of Awsm::AST::Instruction
      end
      mod = Awsm::Text::Parser.parse("(func)")
      mod.functions[0] = Awsm::AST::Function.new(0_u32, [] of Awsm::Types::ValueType, body)
      Awsm::Validation::Validator.validate(mod)
    end
  end
end

describe "Limits on the size of a module" do
  it "bounds how many memories and segments there are" do
    mod = Awsm::AST::Module.new
    100.times { mod.memories << Awsm::Types::MemType.new(Awsm::Types::Limits.new(0)) }
    Awsm::Validation::Validator.validate(mod)
    mod.memories << mod.memories[0]
    expect_raises(Awsm::Error::ValidationError, "more than 100 memories") { Awsm::Validation::Validator.validate(mod) }

    mod = Awsm::AST::Module.new
    100_001.times { mod.data << Awsm::AST::Data.passive(Bytes.empty) }
    expect_raises(Awsm::Error::ValidationError, "more than 100000 data segments") { Awsm::Validation::Validator.validate(mod) }
  end
end
