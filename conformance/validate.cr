# Validates modules for run.cr. Reads one request per line:
#
#   accept FILE    FILE must be valid
#   reject FILE    FILE must decode, but fail validation
#
# Files ending in `.wat` are text, others binary. Prints a line for each
# request that fails, and `DONE` and the request after each.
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

STDIN.each_line do |line|
  action, path = line.split('\t')
  check(action, path).try { |problem| puts "#{path}\t#{problem}" }
  puts "DONE\t#{line}"
end
