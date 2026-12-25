module Awsm::Validation
  # :nodoc:
  # What instructions may refer to: the module's index spaces, its resolved
  # types and the functions `ref.func` can name.
  class ModuleContext
    getter types : Types::ResolvedTypes
    @spaces : AST::IndexSpaces
    @references = Set(UInt32).new

    def initialize(@module : AST::Module, @types : Types::ResolvedTypes)
      @spaces = AST::IndexSpaces.new(@module)
      collect_references
    end

    # Type section index of the function at *index*.
    def function(index : UInt32) : UInt32
      @spaces.functions[index]? || raise Error::InvalidFunctionIndex.new(index)
    end

    # Signature of the function at *index*.
    def function_type(index : UInt32) : Types::FuncType
      section.func_type(function(index))
    end

    def table(index : UInt32) : Types::TableType
      @spaces.tables[index]? || raise Error::InvalidTableIndex.new(index)
    end

    def memory(index : UInt32) : Types::MemType
      @spaces.memories[index]? || raise Error::InvalidMemoryIndex.new(index)
    end

    def global(index : UInt32) : Types::GlobalType
      @spaces.globals[index]? || raise Error::InvalidGlobalIndex.new(index)
    end

    # Payload types of the tag at *index*.
    def tag(index : UInt32) : Array(Types::ValueType)
      type = @spaces.tags[index]? || raise Error::InvalidIndex.new("tag", index)
      section.func_type(type.type_idx).params.types
    end

    # Reference type of the element segment at *index*.
    def element(index : UInt32) : Types::ValueType
      (@module.elements[index]? || raise Error::InvalidIndex.new("element segment", index)).elem_type
    end

    def check_data(index : UInt32) : Nil
      raise Error::InvalidIndex.new("data segment", index) unless index < @module.data.size
    end

    # Requires the function at *index* to be mentioned outside of function
    # bodies, so engines know up front which functions need a reference.
    def check_reference(index : UInt32) : Nil
      raise Error::ValidationError.new("undeclared function reference #{index}") unless @references.includes?(index)
    end

    def section : Types::TypeSection
      @types.section
    end

    def check(type : Types::HeapType) : Nil
      index = type.type_index
      raise Error::UnknownType.new(index) if index && index >= @types.size
      raise Error::ValidationError.new("type mismatch: bottom type") if type.bottom?
    end

    def check(type : Types::ValueType) : Nil
      raise Error::ValidationError.new("type mismatch: bottom type") if type.bottom?
      type.ref_type.try { |ref| check(ref.heap_type) }
    end

    private def collect_references : Nil
      @module.globals.each { |global| collect(global.init) }
      @module.tables.each { |table| table.init.try { |init| collect(init) } }
      @module.elements.each do |element|
        element.offset.try { |offset| collect(offset) }
        element.init.each { |init| collect(init) }
      end
      @module.exports.each { |export| @references << export.index if export.kind.function? }
    end

    private def collect(expression : AST::Expression) : Nil
      expression.each do |instruction|
        @references << instruction.func_idx if instruction.is_a?(AST::RefFuncInstruction)
      end
    end
  end
end
