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

      expect_raises(Awsm::Error::TypeMismatch) do
        Awsm::Validation::Validator.validate(mod)
      end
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

      expect_raises(Awsm::Error::InvalidLocalIndex) do
        Awsm::Validation::Validator.validate(mod)
      end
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
  end
end
