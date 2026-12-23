# awsm-validator

[![CI](https://github.com/awsm-cr/awsm-validator/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-validator/actions/workflows/ci.yml)

Static WebAssembly 3.0 module validator for Crystal (type checking, stack discipline, index bounds, mutability, control-flow labels, constant expressions, SIMD, and v3 proposals).

Part of the [`awsm-cr`](https://github.com/awsm-cr) ecosystem.

## Installation

```yaml
dependencies:
  awsm-validator:
    github: awsm-cr/awsm-validator
```

## Usage

```crystal
require "awsm-validator"
require "awsm-wasm"

mod = Awsm::Binary::Parser.parse(File.read("module.wasm").to_slice)
Awsm::Validation::Validator.validate(mod) # raises Awsm::Error::ValidationError if invalid
```

## License

MIT — see [LICENSE](LICENSE).
