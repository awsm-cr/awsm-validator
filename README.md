# awsm-validator

[![CI](https://github.com/awsm-cr/awsm-validator/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-validator/actions/workflows/ci.yml)

Static WebAssembly 3.0 module validator in pure Crystal. Validates `AST::Module` structures against the WebAssembly specification before instantiation or compilation, catching type mismatches, stack underflows, invalid indices, and structural errors early.

## Features & Capabilities

- **Operand Stack & Type Checking (`Awsm::Validation::Validator`)**:
  - Full polymorphic stack validation across `unreachable`, `br`, `br_if`, `br_table`, `return`, `block`, `loop`, and `if`/`else`
  - Function signature & return arity/type validation (including multi-value returns)
  - Instruction operand & result type checking for integer, floating-point, reference, SIMD, and Wasm 3.0 instructions, and for the atomic ones of the threads proposal
  - The unfinished [shared-everything-threads](https://github.com/WebAssembly/shared-everything-threads) proposal with `shared_everything: true`. Without it, modules that use the proposal are invalid
- **Index Space & Structural Validation**:
  - Verifies bounds on type, function, table, memory, global, tag, element, and data indices
  - Enforces global immutability (`global.set` rejected on `const` globals)
  - Validates branch label depths against active control frames
  - Validates memory existence and alignment constraints on load/store instructions, and that shared memories have a maximum
  - Validates constant expressions (globals, data/element offsets)
- **Clear Diagnostics**:
  - Raises `Awsm::Error::ValidationError` with descriptive error messages on any spec violation. For a problem in a function the message names the function, and `cause` is the specific error
- **Type Identity**:
  - Returns the module's types resolved through an `Awsm::Types::TypeRegistry`, which modules can share to compare their types

## Installation

Add `awsm-validator` to your `shard.yml`:

```yaml
dependencies:
  awsm-validator:
    github: awsm-cr/awsm-validator
    version: ~> 0.1.0
```

Run `shards install`.

## Usage

```crystal
require "awsm-validator"
require "awsm-wasm"

bytes = File.read("untrusted.wasm").to_slice
mod = Awsm::Binary::Parser.parse(bytes)

begin
  Awsm::Validation::Validator.validate(mod)
  puts "Module is valid!"
rescue ex : Awsm::Error::ValidationError
  STDERR.puts "Validation failed: #{ex.message}"
end
```

## Development & Testing

```bash
crystal spec
crystal tool format --check

# Accept every valid and reject every invalid module of the official testsuite (needs wasm-tools)
crystal build conformance/validate.cr -o validate && crystal run conformance/run.cr -- ./validate
```

## License

MIT — see [LICENSE](LICENSE).
