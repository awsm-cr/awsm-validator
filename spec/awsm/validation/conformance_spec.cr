require "../../spec_helper"

describe "WebAssembly Static Validation Conformance (assert_invalid)" do
  it "accepts valid typed arithmetic and control flow" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (func (param i32 i32) (result i32)
          local.get 0
          local.get 1
          i32.add
        )
      )
    WAT
    Awsm::Validation::Validator.validate(mod)
  end

  it "rejects stack type mismatch in arithmetic" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (func (result i32)
          i32.const 1
          i64.const 2
          i32.add
        )
      )
    WAT
    expect_raises(Awsm::Error::ValidationError) do
      Awsm::Validation::Validator.validate(mod)
    end
  end

  it "rejects return type mismatch" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (func (result i32)
          (i64.const 42)
        )
      )
    WAT
    expect_raises(Awsm::Error::ValidationError) do
      Awsm::Validation::Validator.validate(mod)
    end
  end

  it "rejects out-of-bounds local index" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (func (result i32)
          (local.get 5)
        )
      )
    WAT
    expect_raises(Awsm::Error::ValidationError) do
      Awsm::Validation::Validator.validate(mod)
    end
  end

  it "rejects mutation of immutable global" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (global i32 (i32.const 0))
        (func
          i32.const 1
          global.set 0
        )
      )
    WAT
    expect_raises(Awsm::Error::ValidationError) do
      Awsm::Validation::Validator.validate(mod)
    end
  end

  it "rejects invalid branch label depth" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (func
          (br 5)
        )
      )
    WAT
    expect_raises(Awsm::Error::ValidationError) do
      Awsm::Validation::Validator.validate(mod)
    end
  end

  it "rejects memory access when module declares no memory" do
    mod = Awsm::Text::Parser.parse(<<-WAT)
      (module
        (func (result i32)
          i32.const 0
          i32.load
        )
      )
    WAT
    expect_raises(Awsm::Error::ValidationError) do
      Awsm::Validation::Validator.validate(mod)
    end
  end
end
