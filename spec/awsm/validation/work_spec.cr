require "../../spec_helper"

private def work(source : String) : UInt64
  mod = Awsm::Text::Parser.parse(source)
  limit = Awsm::WorkLimit.new
  limit.apply { Awsm::Validation::Validator.validate(mod) }
  limit.used
end

describe Awsm::Validation::Validator do
  it "counts its work" do
    work("(module (func #{"nop " * 30_000}))").should be_close(30_000, 1000)
  end

  it "stops at a limit on work" do
    mod = Awsm::Text::Parser.parse("(module (func #{"nop " * 30_000}))")
    expect_raises(Awsm::Error::WorkLimitExceeded) do
      Awsm::WorkLimit.new(29_000_u64).apply { Awsm::Validation::Validator.validate(mod) }
    end
    Awsm::Validation::Validator.validate(mod)
  end

  it "counts all values that a branch carries" do
    # Each of these compares a thousand types, though it takes two instructions.
    types = "i32 " * 1000
    source = <<-WAT
      (module (func
        (block (result #{types})
          #{"i32.const 0 " * 1000}
          #{"i32.const 0 br_if 0 " * 500})
        #{"drop " * 1000}))
      WAT
    work(source).should be >= 100_000
  end
end
