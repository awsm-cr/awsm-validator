require "../../spec_helper"

private DEFINITIONS = <<-WAT
  (type $f (shared (func (param i32))))
  (type $s (shared (struct (field $i (mut i32)) (field $l i64) (field $r (mut (ref null (shared i31))))
    (field $b (mut i8)) (field $f (mut f32)) (field $q (mut (ref null (shared waitqueue)))))))
  (type $a (shared (array (mut i32))))
  (type $u (struct (field $e (mut eqref))))
  (global $q (shared mut (ref null (shared waitqueue))) (waitqueue.new))
  (global $g (shared mut i32) (i32.const 0))
  (global $h (shared mut f32) (f32.const 0))
  (global $s (shared (ref $s)) (struct.new_default $s))
  (global $a (shared (ref $a)) (array.new_default $a (i32.const 1)))
  (global $l (thread_local mut i32) (i32.const 0))
  (global $p (mut i32) (i32.const 0))
  (table $t shared i64 1 (ref null (shared eq)))
  (table $c shared 1 (ref null (shared func)))
  (memory $m 1 1 shared)
  (memory $n 1)
  WAT

private def validate(source : String, shared_everything = true) : Nil
  mod = Awsm::Text::Parser.parse("(module #{source})")
  Awsm::Validation::Validator.validate(mod, shared_everything: shared_everything)
end

private def reject(source : String, message : String, file = __FILE__, line = __LINE__) : Nil
  expect_raises(Awsm::Error::ValidationError, message, file: file, line: line) { validate(source) }
end

private def shared(code : String) : String
  "#{DEFINITIONS} (func (type $f) #{code})"
end

private QUEUE = "(global.get $q)"

describe "Wait queues" do
  it "are off unless asked for" do
    ["(func (drop (waitqueue.new)))", "(func (drop (ref.null waitqueue)))", "(type (struct (field nullwaitqueueref)))",
     "(global (thread_local i32) (i32.const 0))", %[(import "" "" (global (thread_local mut i32)))],
     "(func (drop (publish (ref.null any))))", "(func (atomic.fence acqrel))",
     "(memory 1) (func (drop (i32.atomic.load seqcst (i32.const 0))))"].each do |source|
      validate(source)
      expect_raises(Awsm::Error::ValidationError, "shared-everything-threads") { validate(source, shared_everything: false) }
    end
    validate("(memory 1) (func (drop (i32.atomic.load (i32.const 0))) (atomic.fence))", shared_everything: false)
  end

  it "accept what can be compared" do
    [
      "(struct.wait $s $i (global.get $s) #{QUEUE} (i32.const 0) (i64.const 0))",
      "(struct.wait $s $l (global.get $s) #{QUEUE} (i64.const 0) (i64.const 0))",
      "(struct.wait $s $r (global.get $s) #{QUEUE} (ref.null (shared eq)) (i64.const 0))",
      "(array.wait $a (global.get $a) #{QUEUE} (i32.const 0) (i32.const 0) (i64.const 0))",
      "(global.wait $g #{QUEUE} (i32.const 0) (i64.const 0))",
      "(global.wait $l #{QUEUE} (i32.const 0) (i64.const 0))",
      "(table.wait $t #{QUEUE} (i64.const 0) (ref.null (shared none)) (i64.const 0))",
      "(memory.wait32 $m #{QUEUE} (i32.const 0) (i32.const 0) (i64.const 0))",
      "(memory.wait64 $m #{QUEUE} (i32.const 0) (i64.const 0) (i64.const 0))",
      "(waitqueue.notify #{QUEUE} (i32.const 1))",
      "(waitqueue.notify (waitqueue.new) (i32.const 1))",
      "(waitqueue.notify (unreachable))",
      "(ref.test (ref (shared nowaitqueue)) #{QUEUE})",
    ].each { |code| validate(shared("(drop #{code})")) }
    # Only traps when it runs.
    validate("#{DEFINITIONS} (func (drop (global.wait $p #{QUEUE} (i32.const 0) (i64.const 0))))")
    validate("#{DEFINITIONS} (func (drop (memory.wait32 $n #{QUEUE} (i32.const 0) (i32.const 0) (i64.const 0))))")
    validate("#{DEFINITIONS} (func (param (ref $u)) (drop (struct.wait $u $e (local.get 0) #{QUEUE} (ref.null eq) (i64.const 0))))")
  end

  it "reject everything else" do
    {
      "(struct.wait $s $b (global.get $s) #{QUEUE} (i32.const 0) (i64.const 0))"             => "cannot wait for a change of (mut i8)",
      "(struct.wait $s $f (global.get $s) #{QUEUE} (f32.const 0) (i64.const 0))"             => "cannot wait for a change of f32",
      "(struct.wait $s $q (global.get $s) #{QUEUE} #{QUEUE} (i64.const 0))"                  => "cannot wait for a change of (ref null (shared waitqueue))",
      "(struct.wait $s 6 (global.get $s) #{QUEUE} (i32.const 0) (i64.const 0))"              => "Invalid field index: 6",
      "(struct.wait $a 0 (global.get $a) #{QUEUE} (i32.const 0) (i64.const 0))"              => "struct",
      "(struct.wait $s $i (global.get $s) #{QUEUE} (i64.const 0) (i64.const 0))"             => "mismatch",
      "(struct.wait $s $i (global.get $s) #{QUEUE} (i32.const 0) (i32.const 0))"             => "mismatch",
      "(struct.wait $s $r (global.get $s) #{QUEUE} (ref.null eq) (i64.const 0))"             => "unshared type eqref",
      "(array.wait $s (global.get $s) #{QUEUE} (i32.const 0) (i32.const 0) (i64.const 0))"   => "array",
      "(global.wait $h #{QUEUE} (f32.const 0) (i64.const 0))"                                => "cannot wait for a change of f32",
      "(global.wait $p #{QUEUE} (i32.const 0) (i64.const 0))"                                => "shared functions cannot use the unshared global",
      "(global.wait 9 #{QUEUE} (i32.const 0) (i64.const 0))"                                 => "global",
      "(table.wait $t #{QUEUE} (i32.const 0) (ref.null (shared none)) (i64.const 0))"        => "mismatch",
      "(table.wait $c #{QUEUE} (i32.const 0) (ref.null (shared nofunc)) (i64.const 0))"      => "cannot wait for a change of",
      "(memory.wait32 $n #{QUEUE} (i32.const 0) (i32.const 0) (i64.const 0))"                => "shared functions cannot use the unshared memory",
      "(memory.wait64 $m #{QUEUE} (i32.const 0) (i32.const 0) (i64.const 0))"                => "mismatch",
      "(memory.wait32 $m (ref.null (shared any)) (i32.const 0) (i32.const 0) (i64.const 0))" => "mismatch",
      "(waitqueue.notify (ref.null waitqueue) (i32.const 0))"                                => "shared",
      "(waitqueue.notify #{QUEUE} (i64.const 0))"                                            => "mismatch",
      "(ref.eq #{QUEUE} #{QUEUE})"                                                           => "mismatch",
    }.each { |code, message| reject(shared("(drop #{code})"), message) }
    reject("#{DEFINITIONS} (func (drop (waitqueue.notify (ref.null waitqueue) (i32.const 0))))", "mismatch")
  end

  it "keep the type of what is published" do
    validate(shared("(global.set $q (publish #{QUEUE})) (drop (struct.get $s $i (publish (global.get $s))))"))
    validate("(func (param (ref any)) (result (ref any)) (publish (local.get 0)))")
    reject("(func (drop (publish (i32.const 0))))", "mismatch")
    reject("(func (result (ref any)) (publish (ref.null any)))", "mismatch")
  end
end

describe "Thread-local globals" do
  it "start with the default of their type" do
    ["i32) (i32.const 0)", "mut i64) (i64.const 0)", "mut f32) (f32.const 0)", "mut f64) (f64.const 0)", "mut v128) (v128.const i64x2 0 0)",
     "mut (ref null (shared any))) (ref.null (shared none))"].each { |global| validate("(global (thread_local #{global})") }
    ["i32) (i32.const 1)", "i64) (i64.const -1)", "f32) (f32.const -0)", "f64) (f64.const 1)", "v128) (v128.const i64x2 0 1)",
     "i32) (i32.add (i32.const 0) (i32.const 0))"].each { |global| reject("(global (thread_local #{global})", "must be initialized to the default") }
    reject("(global (thread_local (ref (shared i31))) (ref.i31_shared (i32.const 0)))", "default value")
    reject("(global (thread_local (ref null (shared i31))) (ref.i31_shared (i32.const 0)))", "must be initialized to the default")
    reject(%[(import "" "" (global (thread_local (ref (shared i31)))))], "default value")
    reject("(global (thread_local anyref) (ref.null any))", "must have a shared type")
  end

  it "can be used by shared functions and constants" do
    validate(shared("(global.set $l (global.get $l)) (drop (global.atomic.rmw.add seqcst $l (i32.const 1)))"))
    validate("(global $l (thread_local i32) (i32.const 0)) (global (shared i32) (global.get $l))")
    reject("(global $l (thread_local i32) (i32.const 0)) (func (global.set $l (i32.const 0)))", "immutable")
  end
end
