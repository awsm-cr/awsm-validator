# Checks the validator with the official WebAssembly testsuite.
#
#     crystal build --release conformance/validate.cr -o validate
#     crystal run conformance/run.cr -- ./validate
#
# Every valid module must be accepted, in binary and in text form, and every module that
# the suite calls invalid rejected with an `Awsm::Error::ValidationError`. There is no list
# of known failures.
#
# Needs `wasm-tools` on PATH (or WASM_TOOLS).
require "awsm-ast/conformance/testsuite"

Testsuite.main("run", "validate.cr", __DIR__) do |checker, tools, work, jobs|
  modules = Testsuite.scripts(work, tools, jobs).flat_map(&.modules)
  # What is malformed is no module that could be validated.
  invalid, valid = modules.reject { |type, _| type == "assert_malformed" }.partition { |type, _| type == "assert_invalid" }
  Driver.fail("there are no modules") if valid.empty? || invalid.empty?
  problems, _ = Testsuite.ask(checker, valid.map { |_, path| "accept\t#{path}" } + invalid.map { |_, path| "reject\t#{path}" })
  {problems, "#{valid.size} valid and #{invalid.size} invalid modules"}
end
