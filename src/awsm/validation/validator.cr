require "./control_instructions"
require "./bulk_instructions"
require "./gc_instructions"
require "./atomic_object_instructions"
require "./wait_queue_instructions"

module Awsm::Validation
  # Checks modules against the validation rules of WebAssembly 3.0.
  #
  # ```
  # mod = Awsm::AST::Module.new
  # Awsm::Validation::Validator.validate(mod)
  # mod.start = 0_u32
  # Awsm::Validation::Validator.validate(mod) # raises Awsm::Error::InvalidFunctionIndex
  # ```
  module Validator
    extend self

    # Most parameters, and most results, a function type may have. Like the
    # other limits it matches the major engines; it keeps the cost of checking
    # an instruction independent of the module.
    MAX_ARITY = 1000
    # Most fields a struct type may have.
    MAX_FIELDS = 10_000
    # Most types, functions, imports, exports, globals or tags, each.
    MAX_DEFINITIONS = 1_000_000
    # Most element or data segments, each.
    MAX_SEGMENTS = 100_000
    # Most elements a segment may have.
    MAX_ELEMENTS = 10_000_000
    # Most memories.
    MAX_MEMORIES = 100
    # Most tables.
    MAX_TABLES = 100_000
    # Most pages a memory with 32-bit addresses can have.
    MAX_PAGES = 1_u64 << 16
    # Most pages a memory with 64-bit addresses can have.
    MAX_PAGES64 = 1_u64 << 48

    # Raises an `Error::ValidationError` unless *mod* is valid.
    #
    # Returns the module's types as resolved through *registry*. Pass a
    # registry shared with other modules to be able to compare their types.
    #
    # The module may only use the shared-everything-threads proposal, which is not
    # finished, if *shared_everything* is set.
    def validate(mod : AST::Module, registry : Types::TypeRegistry = Types::TypeRegistry.new, *, shared_everything : Bool = false) : Types::ResolvedTypes
      check_counts(mod)
      Work.spend(mod.types.size + mod.imports.size + mod.exports.size + mod.functions.size + mod.globals.size)
      mod.types.each { |type| check_size(type.composite) }
      types = registry.resolve(mod.types)
      context = ModuleContext.new(mod, types, shared_everything)
      check_proposal(mod.types, context) unless shared_everything
      mod.imports.each { |import| check_import(import, context) }
      mod.tags.each { |tag| check_tag(tag, context) }
      # Anything after this may refer to functions.
      mod.functions.each { |function| mod.types.func_type(function.type_idx) }
      check_globals(mod, context)
      mod.memories.each { |memory| check_memory(memory) }
      mod.tables.each { |table| check_table(table, mod, context) }
      mod.functions.each_with_index do |function, index|
        check_function(function, context)
      rescue error : Error::ValidationError
        raise Error::ValidationError.new("function #{mod.import_func_count + index}: #{error.message}", error)
      end
      mod.elements.each { |element| check_element(element, context) }
      mod.data.each { |data| check_data(data, context) }
      mod.start.try { |start| check_start(start, context) }
      check_exports(mod, context)
      types
    end

    # Bounds what a module can make an engine set up for a few bytes each.
    private def check_counts(mod : AST::Module) : Nil
      check_count("types", mod.types.size, MAX_DEFINITIONS)
      check_count("imports", mod.imports.size, MAX_DEFINITIONS)
      check_count("exports", mod.exports.size, MAX_DEFINITIONS)
      check_count("functions", mod.import_func_count + mod.functions.size, MAX_DEFINITIONS)
      check_count("globals", mod.import_global_count + mod.globals.size, MAX_DEFINITIONS)
      check_count("tags", mod.import_tag_count + mod.tags.size, MAX_DEFINITIONS)
      check_count("memories", mod.import_memory_count + mod.memories.size, MAX_MEMORIES)
      check_count("tables", mod.import_table_count + mod.tables.size, MAX_TABLES)
      check_count("data segments", mod.data.size, MAX_SEGMENTS)
      check_count("element segments", mod.elements.size, MAX_SEGMENTS)
      mod.elements.each { |segment| check_count("elements of a segment", segment.init.size, MAX_ELEMENTS) }
    end

    private def check_count(what : String, count : Int, limit : Int32) : Nil
      raise Error::ValidationError.new("module has more than #{limit} #{what}") if count > limit
    end

    private def check_size(type : Types::CompositeType) : Nil
      case type
      in Types::FuncType
        if type.params.size > MAX_ARITY || type.results.size > MAX_ARITY
          raise Error::ValidationError.new("Function type has more than #{MAX_ARITY} parameters or results")
        end
      in Types::StructType
        if type.fields.size > MAX_FIELDS
          raise Error::ValidationError.new("Struct type has more than #{MAX_FIELDS} fields")
        end
      in Types::ArrayType then nil
      end
    end

    private def check_import(import : AST::Import, context : ModuleContext) : Nil
      case descriptor = import.descriptor
      in AST::Import::FunctionImport then context.section.func_type(descriptor.type_idx)
      in AST::Import::TableImport    then check_table_type(descriptor.table_type, context)
      in AST::Import::MemoryImport   then check_memory(descriptor.mem_type)
      in AST::Import::GlobalImport   then check_global_type(descriptor.global_type, context)
      in AST::Import::TagImport      then check_tag(descriptor.tag_type, context)
      end
    end

    # Rejects types from the shared-everything-threads proposal.
    private def check_proposal(types : Types::TypeSection, context : ModuleContext) : Nil
      types.each do |type|
        context.require_proposal("shared types") if type.shared?
        case composite = type.composite
        in Types::FuncType
          composite.params.each { |param| context.check(param) }
          composite.results.each { |result| context.check(result) }
        in Types::StructType then composite.fields.each { |field| context.check(field.unpacked) }
        in Types::ArrayType  then context.check(composite.element.unpacked)
        end
      end
    end

    private def check_tag(tag : Types::TagType, context : ModuleContext) : Nil
      unless context.section.func_type(tag.type_idx).results.empty?
        raise Error::ValidationError.new("non-empty tag result type")
      end
    end

    # A global can only be initialized from the ones before it.
    private def check_globals(mod : AST::Module, context : ModuleContext) : Nil
      visible = mod.import_global_count
      mod.globals.each do |global|
        type = global.global_type
        check_global_type(type, context)
        check_constant(global.init, type.value_type, context, visible, shared: type.shared? || type.thread_local?)
        if type.thread_local? && !default?(global.init)
          raise Error::ValidationError.new("a thread-local global must be initialized to the default of its type")
        end
        visible += 1
      end
    end

    # Every thread starts with the default value of a thread-local global.
    private def check_global_type(type : Types::GlobalType, context : ModuleContext) : Nil
      context.check(type.value_type, shared: type.shared? || type.thread_local?)
      if type.thread_local? && !type.value_type.defaultable?
        raise Error::ValidationError.new("a thread-local global needs a type with a default value, not #{type.value_type}")
      end
    end

    # Whether an expression is the constant that memory full of zeros stands for.
    private def default?(body : AST::Expression) : Bool
      return false unless body.size == 1
      case instruction = body.first
      when AST::I32ConstInstruction, AST::I64ConstInstruction then instruction.value == 0
      when AST::F32ConstInstruction                           then instruction.value.unsafe_as(UInt32) == 0
      when AST::F64ConstInstruction                           then instruction.value.unsafe_as(UInt64) == 0
      when AST::SimdConstInstruction                          then instruction.bytes.all?(&.zero?)
      when AST::RefNullInstruction                            then true
      else                                                         false
      end
    end

    private def check_memory(type : Types::MemType) : Nil
      check_limits(type.limits, type.memory64? ? MAX_PAGES64 : MAX_PAGES, "memory size")
      raise Error::ValidationError.new("shared memory must have maximum") if type.shared? && type.limits.max.nil?
    end

    private def check_table_type(type : Types::TableType, context : ModuleContext) : Nil
      type.elem_type.ref_type!
      context.check(type.elem_type, shared: type.shared?)
      check_limits(type.limits, type.memory64? ? UInt64::MAX : UInt32::MAX.to_u64, "table size")
    end

    private def check_limits(limits : Types::Limits, bound : UInt64, what : String) : Nil
      max = limits.max || bound
      raise Error::ValidationError.new("#{what} must be at most #{bound}") if limits.min > bound || max > bound
      raise Error::ValidationError.new("size minimum must not be greater than maximum") if limits.min > max
    end

    private def check_table(table : AST::Table, mod : AST::Module, context : ModuleContext) : Nil
      type = table.table_type
      check_table_type(type, context)
      if init = table.init
        check_constant(init, type.elem_type, context, mod.import_global_count, shared: type.shared?)
      elsif !type.elem_type.defaultable?
        raise Error::ValidationError.new("type mismatch: table of non-nullable references needs an initializer")
      end
    end

    private def check_function(function : AST::Function, context : ModuleContext) : Nil
      type = context.section.func_type(function.type_idx)
      function.locals.each { |local| context.check(local) }
      locals = type.params.types + function.locals
      shared = context.section[function.type_idx].shared?
      function.locals.each { |local| context.check(local, shared: shared) } if shared
      Work.spend(locals.size // 16)
      ExpressionValidator.new(context, locals, type.params.size, shared).validate(function.body, type.results.types)
    end

    private def check_element(element : AST::Element, context : ModuleContext) : Nil
      element.elem_type.ref_type!
      context.check(element.elem_type, shared: element.shared?)
      element.init.each { |init| check_constant(init, element.elem_type, context, shared: element.shared?) }
      return unless element.mode.active?
      table = context.table(element.table_idx || 0_u32)
      unless context.types.matches?(element.elem_type, table.elem_type)
        raise Error::TypeMismatch.new(table.elem_type.to_s, element.elem_type.to_s)
      end
      check_offset(element.offset, table.index_type, context)
    end

    private def check_data(data : AST::Data, context : ModuleContext) : Nil
      context.require_proposal("shared segments") if data.shared?
      return unless data.mode.active?
      check_offset(data.offset, context.memory(data.mem_idx || 0_u32).index_type, context)
    end

    private def check_offset(offset : AST::Expression?, type : Types::ValueType, context : ModuleContext) : Nil
      check_constant(offset || raise(Error::ValidationError.new("Active segment has no offset")), type, context)
    end

    # Checks an expression that has to be evaluated during instantiation.
    # Only the first *visible_globals* globals may be read, and only *shared* ones
    # to initialize something shared.
    private def check_constant(body : AST::Expression, type : Types::ValueType, context : ModuleContext,
                               visible_globals : UInt32 = UInt32::MAX, *, shared : Bool = false) : Nil
      ExpressionValidator.new(context, shared: shared).validate(body, [type]) do |instruction|
        raise Error::ValidationError.new("constant expression required") unless constant?(instruction)
        next unless instruction.is_a?(AST::VarInstruction)
        index = instruction.index
        raise Error::InvalidGlobalIndex.new(index) unless index < visible_globals
        raise Error::ValidationError.new("constant expression required") if context.global(index).mutable
      end
    end

    private def constant?(instruction : AST::Instruction) : Bool
      case instruction
      when AST::I32ConstInstruction, AST::I64ConstInstruction, AST::F32ConstInstruction, AST::F64ConstInstruction,
           AST::SimdConstInstruction, AST::RefNullInstruction, AST::RefFuncInstruction, AST::GcArrayNewFixedInstruction
        true
      when AST::VarInstruction then instruction.opcode.global_get?
      when AST::SimpleInstruction
        instruction.opcode.in?(AST::Opcode::I32Add, AST::Opcode::I32Sub, AST::Opcode::I32Mul,
          AST::Opcode::I64Add, AST::Opcode::I64Sub, AST::Opcode::I64Mul)
      when AST::GcSimpleInstruction
        instruction.gc_opcode.in?(AST::GcOpcode::RefI31, AST::GcOpcode::RefI31Shared, AST::GcOpcode::AnyConvertExtern, AST::GcOpcode::ExternConvertAny)
      when AST::GcTypeInstruction
        instruction.gc_opcode.in?(AST::GcOpcode::StructNew, AST::GcOpcode::StructNewDefault,
          AST::GcOpcode::ArrayNew, AST::GcOpcode::ArrayNewDefault)
      when AST::WaitQueueInstruction then instruction.wait_opcode.waitqueue_new?
      else
        false
      end
    end

    private def check_start(index : UInt32, context : ModuleContext) : Nil
      type = context.function_type(index)
      raise Error::ValidationError.new("start function must not have parameters or results") unless type.params.empty? && type.results.empty?
    end

    private def check_exports(mod : AST::Module, context : ModuleContext) : Nil
      names = Set(String).new
      mod.exports.each do |export|
        raise Error::DuplicateExport.new(export.name) unless names.add?(export.name)
        case export.kind
        in .function? then context.function(export.index)
        in .table?    then context.table(export.index)
        in .memory?   then context.memory(export.index)
        in .global?   then context.global(export.index)
        in .tag?      then context.tag(export.index)
        end
      end
    end
  end
end
