require "../../spec_helper"

private def validate(source : String, shared_everything = true) : Nil
  mod = Awsm::Text::Parser.parse("(module #{source})")
  Awsm::Validation::Validator.validate(mod, shared_everything: shared_everything)
end

private def reject(source : String, message : String, file = __FILE__, line = __LINE__) : Nil
  expect_raises(Awsm::Error::ValidationError, message, file: file, line: line) { validate(source) }
end

private DEFINITIONS = <<-WAT
  (type $f (shared (func (param i32))))
  (type $s (shared (struct (field (mut i32)) (field (mut (ref null (shared any)))) (field (mut i8)))))
  (type $a (shared (array (mut (ref null (shared eq))))))
  (type $unshared (struct))
  (global $g (shared mut i32) (i32.const 0))
  (global $r (shared mut (ref null (shared eq))) (ref.null (shared none)))
  (global $u (mut i32) (i32.const 0))
  (table $t shared 1 (ref null (shared eq)))
  (table $functions shared 1 (ref null (shared func)))
  (table $v 1 anyref)
  (memory $m 1 1 shared)
  (memory $n 1)
  (tag $e (type $f))
  (tag $x (param i32))
  (elem $se (shared (ref null (shared eq))))
  (elem $ue (ref null (shared eq)))
  (data $sd shared "a")
  (data $ud "a")
  (func $shared (type $f))
  (func $private (param i32))
  WAT

private def code(code : String) : String
  "#{DEFINITIONS} (func (type $f) #{code})"
end

describe "Shared everything" do
  it "is off unless asked for" do
    ["(type (shared (func)))", "(global (shared i32) (i32.const 0))", "(table shared 1 (shared funcref))",
     %[(import "" "" (global (shared i32)))], "(type (struct (field (shared anyref))))", "(type (func (param (shared anyref))))",
     "(type (array (shared anyref)))", "(data shared)", "(elem (shared (shared funcref)))", "(func pause)",
     "(func (drop (ref.i31_shared (i32.const 0))))", "(func (drop (ref.null (shared any))))",
     "(func (local (shared anyref)))", "(global $g i32 (i32.const 0)) (func (drop (global.atomic.get seqcst $g)))"].each do |source|
      validate(source)
      expect_raises(Awsm::Error::ValidationError, "shared-everything-threads") { validate(source, shared_everything: false) }
    end
  end

  it "lets shared functions use what is shared only" do
    {
      "(global.set $g (global.get $g))"                                         => "(global.set $u (global.get $g))",
      "(drop (table.get $t (i32.const 0)))"                                     => "(drop (table.size $v))",
      "(drop (i32.load $m (i32.const 0)))"                                      => "(drop (i32.load $n (i32.const 0)))",
      "(memory.init $m $sd (i32.const 0) (i32.const 0) (i32.const 0))"          => "(memory.init $m $ud (i32.const 0) (i32.const 0) (i32.const 0))",
      "(table.init $t $se (i32.const 0) (i32.const 0) (i32.const 0))"           => "(table.init $t $ue (i32.const 0) (i32.const 0) (i32.const 0))",
      "(data.drop $sd) (elem.drop $se)"                                         => "(data.drop $ud)",
      "(call $shared (i32.const 0))"                                            => "(call $private (i32.const 0))",
      "(throw $e (i32.const 0))"                                                => "(throw $x (i32.const 0))",
      "(call_indirect $functions (type $f) (i32.const 0) (i32.const 0))"        => "(call_indirect $functions (param i32) (i32.const 0) (i32.const 0))",
      "(drop (ref.null (shared any)))"                                          => "(drop (ref.null any))",
      "(drop (struct.new_default $s))"                                          => "(drop (struct.new_default $unshared))",
      "(drop (ref.i31_shared (i32.const 0)))"                                   => "(drop (ref.i31 (i32.const 0)))",
      "(block (param i32) (drop)) (unreachable)"                                => "(unreachable) (ref.test (ref any)) (drop)",
      "(drop (block (result (ref null (shared any))) (ref.null (shared any))))" => "(drop (block (result anyref) (unreachable)))",
    }.each do |valid, invalid|
      valid = "(i32.const 0) #{valid}" if valid.starts_with?("(block (param")
      validate(code(valid))
      reject(code(invalid), "shared functions cannot use")
      # Everyone else can use both.
      validate("#{DEFINITIONS} (elem declare func $private) (func #{valid} #{"unreachable" if invalid.includes?("unreachable")} #{invalid})")
    end
    reject("(type $f (shared (func))) (func (type $f) (local anyref))", "must have a shared type")
  end

  it "keeps shared and unshared references apart" do
    validate(code("(drop (ref.eq (ref.null (shared eq)) (ref.null (shared i31))))"))
    reject("(func (drop (ref.eq (ref.null (shared eq)) (ref.null eq))))", "ref.eq compares")
    reject("(func (param anyref) (result (shared anyref)) (local.get 0))", "Type mismatch")
    validate("(func (param (shared externref)) (result (shared anyref)) (any.convert_extern (local.get 0)))")
    reject("(func (param (shared externref)) (result anyref) (any.convert_extern (local.get 0)))", "Type mismatch")
    # What unreachable code converts can be either.
    validate("(func (result anyref) (unreachable) (any.convert_extern))")
    validate("(func (result (shared anyref)) (unreachable) (any.convert_extern))")
    validate("(func (result i32) (unreachable) (any.convert_extern) (ref.cast (shared eqref)) (ref.cast (shared i31ref)) (i31.get_s))")
  end

  it "gives what is caught the sharedness of the tag" do
    validate(<<-WAT)
      (tag $x) (type $f (shared (func))) (tag $e (type $f))
      (func (result (ref exn)) (block $l (result (ref exn)) (try_table (catch_ref $x $l)) (unreachable)))
      (func (result (ref (shared exn))) (block $l (result (ref (shared exn))) (try_table (catch_ref $e $l)) (unreachable)))
      (func (type $f) (throw_ref (block $l (result (ref (shared exn))) (try_table (catch_all_ref $l)) (unreachable))))
      WAT
    reject("(tag $x) (func (result (ref (shared exn))) (block $l (result (ref (shared exn))) (try_table (catch_ref $x $l)) (unreachable)))", "Type mismatch")
  end

  it "initializes shared globals from shared ones only" do
    validate("(global $a (shared i32) (i32.const 0)) (global (shared i32) (global.get $a)) (global i32 (global.get $a))")
    reject("(global $a i32 (i32.const 0)) (global (shared i32) (global.get $a))", "unshared global 0")
  end

  it "checks what atomic accesses work with" do
    validate(code(<<-WAT))
      (drop (global.atomic.rmw.add seqcst $g (i32.const 1)))
      (drop (global.atomic.rmw.cmpxchg acqrel $r (ref.null (shared eq)) (ref.null (shared none))))
      (drop (table.atomic.rmw.xchg acqrel $t (i32.const 0) (ref.null (shared none))))
      (struct.atomic.set seqcst $s 2 (ref.null $s) (i32.const 0))
      (drop (struct.atomic.get_s seqcst $s 2 (ref.null $s)))
      (drop (struct.atomic.rmw.xchg seqcst $s 1 (ref.null $s) (ref.null (shared none))))
      (array.atomic.set seqcst $a (ref.null $a) (i32.const 0) (ref.null (shared none)))
      WAT
    reject(code("(drop (struct.atomic.get seqcst $s 2 (ref.null $s)))"), "does not work with (mut i8)")
    reject(code("(drop (struct.atomic.rmw.add seqcst $s 2 (ref.null $s) (i32.const 0)))"), "does not work with (mut i8)")
    reject(code("(drop (struct.atomic.rmw.cmpxchg seqcst $s 1 (ref.null $s) (ref.null (shared eq)) (ref.null (shared none))))"), "does not work with")
    reject(code("(drop (table.atomic.get seqcst $functions (i32.const 0)))"), "does not work with")
    reject(code("(drop (global.atomic.rmw.add seqcst $u (i32.const 1)))"), "unshared global")
    reject("(global $g i32 (i32.const 0)) (func (global.atomic.set seqcst $g (i32.const 1)))", "mutable")
    # They need not be shared.
    validate("(global $g i32 (i32.const 0)) (func (result i32) (global.atomic.get seqcst $g))")
  end
end
