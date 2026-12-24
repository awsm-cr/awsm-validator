# Validates modules for run.py. Reads one request per line:
#
#   accept FILE    FILE must be valid
#   reject FILE    FILE must decode, but fail validation
#
# Files ending in `.wat` are text, others binary. Prints a line for each
# request that fails, and "done COUNT" at the end.
require "../src/awsm-validator"
require "awsm-wasm"
require "awsm-wat"

# Returns what is wrong, if anything.
def check(action, path) : String?
  mod = path.ends_with?(".wat") ? Awsm::Text::Parser.parse(File.read(path)) : Awsm::Binary::Parser.parse(File.open(path, &.getb_to_end))
  begin
    Awsm::Validation::Validator.validate(mod)
    "accepted invalid module" if action == "reject"
  rescue error : Awsm::Error::ValidationError
    "#{error.class}: #{error.message}" if action == "accept"
  end
rescue error
  "#{error.class}: #{error.message}"
end

count = 0
STDIN.each_line do |line|
  action, path = line.split('\t')
  count += 1
  check(action, path).try { |problem| puts "#{path}\t#{problem}" }
end
puts "done #{count}"
