const std = @import("std");
const Ast = @import("../Ast.zig");
const CompilationTrace = @import("../CompilationTrace.zig");
const Arguments = @import("Arguments.zig");
const Defaults = @import("Defaults.zig");
const NamedCalls = @import("NamedCalls.zig");
const Boundary = @import("../Boundary.zig");
const Ir = @import("../Ir.zig");
const MainBoundary = @import("../MainBoundary.zig");
const InjectedSystems = @import("InjectedSystems.zig");
const Packages = @import("../Packages.zig");
const PackageCache = @import("PackageCache.zig");
const Numeric = @import("../Numeric.zig");
const Source = @import("../Source.zig");
const ShaderAssets = @import("../ShaderAssets.zig");
const Mutation = @import("Mutation.zig");
const Moves = @import("Moves.zig");
const Copies = @import("Copies.zig");
const Cascades = @import("Cascades.zig");
const Tuples = @import("Tuples.zig");
const Borrowing = @import("Borrowing.zig");
const Bindings = @import("Bindings.zig");
const MutableReferences = @import("MutableReferences.zig");
const Resources = @import("Resources.zig");
const ValueResources = @import("ValueResources.zig");
const ProjectionOwnership = @import("ProjectionOwnership.zig");
const Optionals = @import("Optionals.zig");
const Operators = @import("Operators.zig");
const Constructors = @import("Constructors.zig");
const Collections = @import("Collections.zig");
const Callbacks = @import("Callbacks.zig");
const Model = @import("Model.zig");
const Methods = @import("Methods.zig");
const BoundMethods = @import("BoundMethods.zig");
const Control = @import("Control.zig");
const Enums = @import("Enums.zig");
const Matches = @import("Matches.zig");
const MapError = @import("MapError.zig");
const RoundedFloats = @import("RoundedFloats.zig");
const Support = @import("Support.zig");
const Try = @import("Try.zig");
const Visibility = @import("Visibility.zig");
const Declarations = @import("Declarations.zig");
const Inheritance = @import("Inheritance.zig");
const Interop = @import("Interop.zig");
const EmbeddedFiles = @import("../EmbeddedFiles.zig");
const Reflection = @import("Reflection.zig");
const StaticMembers = @import("StaticMembers.zig");
const StaticInitialization = @import("StaticInitialization.zig");
const StaticFinalization = @import("StaticFinalization.zig");
const Protocols = @import("Protocols.zig");
const ProtocolValues = @import("ProtocolValues.zig");
const Conversions = @import("Conversions.zig");
const GenericSyntax = @import("../Parser/Generics.zig");
const Types = @import("../Types.zig");
const Target = @import("../Target.zig").Target;
const Allocator = std.mem.Allocator;
const AnalyzeError = Source.Error || Allocator.Error;
pub const Binding = Model.Binding;
pub const TypedValue = Model.TypedValue;
pub const BlockBuilder = Model.BlockBuilder;
pub const FunctionBuilder = Model.FunctionBuilder;
pub const AnonymousCapture = struct {
    nominal_receiver: bool = false,
    name: []const u8,
    type: Types.Type,
    mutable: bool,
    borrowed_root: ?[]const u8,
    borrowed_mode: Ast.Parameter.Mode,
};
const AnonymousAccess = struct {
    member: ?usize,
    extension: bool,
};
pub const Analyzer = struct {
    allocator: Allocator,
    program: Ast.Program = undefined,
    structures: []const Ir.Structure = &.{},
    structure_declarations: std.StringHashMapUnmanaged(usize) = .empty,
    globals: []const Ir.Global = &.{},
    external_functions: []const Boundary.Function = &.{},
    enums: []const Ir.Enum = &.{},
    method_mutability: []const bool = &.{},
    default_expansions: std.ArrayList(*const Ast.Expression) = .empty,
    default_scopes: std.AutoHashMapUnmanaged(*const Ast.Expression, Defaults.Scope) = .empty,
    diagnostic: ?Source.Diagnostic = null,
    member_context: ?usize = null,
    constructor_context: ?usize = null,
    extension_context: bool = false,
    specialization_file: ?usize = null,
    module_context: ?[]const u8 = null,
    module_scope_roots: []const []const u8 = &.{},
    owner_context: ?usize = null,
    anonymous_captures: []?[]const AnonymousCapture = &.{},
    anonymous_access: []?AnonymousAccess = &.{},
    bound_methods: std.ArrayList(Callbacks.BoundMethod) = .empty,
    recursive_value_resources: []const bool = &.{},
    class_drop_plans: Resources.ClassDropPlanCache = .{},
    function_context: ?Ast.Function = null,
    static_initialization_limit: ?usize = null,
    target: ?Target = null,
    packages: ?Packages.Graph = null,
    io: ?std.Io = null,
    source_files: []const []const u8 = &.{},
    shader_file_uses: ?*std.ArrayList(EmbeddedFiles.Use) = null,
    shadercross_path: ?[]const u8 = null,
    shader_worker_count: u16 = 1,
    shader_compilation: ?*ShaderAssets.Compilation = null,
    shader_files: std.ArrayList([]const u8) = .empty,
    embedded_files: std.ArrayList([]const u8) = .empty,
    embedded_file_uses: std.ArrayList(EmbeddedFiles.Use) = .empty,
    package_cache_digest: ?PackageCache.Digest = null,
    package_cache_project_sources: []const ?PackageCache.Digest = &.{},
    function_analysis_has_side_effects: bool = false,
    trace: ?*CompilationTrace.Reporter = null,
    package_functions_reused: usize = 0,
    package_function_misses: usize = 0,
    package_function_relocation_failures: usize = 0,
    package_functions_stored: usize = 0,
    pub fn init(allocator: Allocator) Analyzer {
        return .{ .allocator = allocator };
    }
    pub fn analyze(self: *Analyzer, program: Ast.Program) AnalyzeError!Ir.Program {
        return self.analyzeProgram(program, true);
    }
    pub fn analyzeUnit(self: *Analyzer, program: Ast.Program) AnalyzeError!Ir.Program {
        return self.analyzeProgram(program, false);
    }
    fn analyzeProgram(self: *Analyzer, source_program: Ast.Program, require_entry: bool) AnalyzeError!Ir.Program {
        // Earlier asset diagnostics retain priority if semantic lowering
        // finds a later error while those assets are still being compiled.
        return self.lowerProgram(source_program, require_entry) catch |err| {
            try ShaderAssets.finish(self);
            return err;
        };
    }
    fn lowerProgram(self: *Analyzer, source_program: Ast.Program, require_entry: bool) AnalyzeError!Ir.Program {
        self.class_drop_plans.reset();
        self.diagnostic = null;
        const program = materialized: {
            var span = self.traceSpan(.semantic_materialization);
            defer span.finish();
            const fields = try Protocols.materializeFieldWitnesses(self.allocator, source_program);
            break :materialized try @import("ProtocolDefaults.zig").materialize(self, fields);
        };
        self.program = program;
        self.structure_declarations = .empty;
        self.diagnostic = null;
        self.bound_methods.clearRetainingCapacity();
        self.anonymous_captures = try self.allocator.alloc(?[]const AnonymousCapture, program.functions.len);
        @memset(self.anonymous_captures, null);
        self.anonymous_access = try self.allocator.alloc(?AnonymousAccess, program.functions.len);
        @memset(self.anonymous_access, null);
        const function_types = prepared: {
            var span = self.traceSpan(.semantic_preparation);
            defer span.finish();
            self.structures = try Declarations.prepareStructures(self);
            const prepared_function_types = try Callbacks.prepare(self);
            self.globals = try StaticMembers.prepare(self);
            self.external_functions = try Interop.prepare(self);
            self.enums = try Enums.prepare(self);
            self.method_mutability = try Methods.inferMutability(self.allocator, self.program);
            try Methods.validateAccessors(self);
            self.structures = try Methods.extendStructures(self.allocator, self.program, self.structures, self.method_mutability);
            break :prepared prepared_function_types;
        };
        try @import("ProtocolDefaults.zig").prepare(self);
        try Defaults.prepare(self);
        {
            var span = self.traceSpan(.semantic_validation);
            defer span.finish();
            try Inheritance.validateOverrides(self);
            try Protocols.validate(self);
            try Declarations.validateFieldDefaults(self);
            try self.validateDeclarations(require_entry);
            try Defaults.validate(self);
        }
        self.recursive_value_resources = try ValueResources.prepare(self);
        var generated_keys: std.ArrayList(?[]const u8) = .empty;
        const package_cache_enabled = self.package_cache_digest != null;
        for (program.structures) |structure| {
            if (structure.is_protocol) continue;
            for (structure.constructors) |constructor| {
                const key = if (package_cache_enabled and constructor.specialization_file == null)
                    PackageCache.functionKey(self.allocator, self.packages.?, self.source_files, structure.owner, constructor.position, "constructor", structure.name)
                else
                    null;
                try generated_keys.append(self.allocator, key);
            }
        }
        for (program.structures) |structure| {
            if (structure.is_protocol) continue;
            for (structure.methods) |method| {
                const key = if (package_cache_enabled and structure.owner != 0 and method.specialization_file == null)
                    // Generated helpers may share a source position with the
                    // public method they were derived from, but not its body.
                    PackageCache.functionKey(self.allocator, self.packages.?, self.source_files, method.owner, method.position, "method", try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ structure.name, method.name }))
                else
                    null;
                try generated_keys.append(self.allocator, key);
            }
        }
        for (program.structures) |structure| if (structure.drop) |drop| {
            const key = if (package_cache_enabled and structure.owner != 0 and std.mem.indexOfScalar(u8, structure.name, '<') == null)
                PackageCache.functionKey(self.allocator, self.packages.?, self.source_files, structure.owner, drop.position, "drop", structure.name)
            else
                null;
            try generated_keys.append(self.allocator, key);
        };
        for (program.structures) |structure| if (structure.is_class and !structure.is_static) {
            const key = if (package_cache_enabled and structure.owner != 0 and std.mem.indexOfScalar(u8, structure.name, '<') == null)
                PackageCache.functionKey(self.allocator, self.packages.?, self.source_files, structure.owner, structure.position, "fields", structure.name)
            else
                null;
            try generated_keys.append(self.allocator, key);
        };
        // These helpers depend on the complete dynamic conformer graph. Until
        // they have cache provenance, callers referring to them are cache misses.
        for (0..ValueResources.count(self)) |_| try generated_keys.append(self.allocator, null);
        const semantic_target = if (self.target) |target| target else Target.macos_arm64;
        var package_cache = cache: {
            var span = self.traceSpan(.package_cache_read);
            defer span.finish();
            break :cache if (self.package_cache_digest) |digest| PackageCache.Session.init(
                self.allocator,
                self.io.?,
                digest,
                semantic_target.name(),
                self.packages.?,
                self.source_files,
                self.package_cache_project_sources,
                program,
                self.structures,
                self.enums,
                function_types,
                self.globals,
                self.external_functions,
                generated_keys.items,
            ) catch null else null;
        };
        const source_functions = try self.allocator.alloc(?Ir.Function, program.functions.len);
        @memset(source_functions, null);
        const source_keys: []?[]const u8 = if (package_cache != null)
            try self.allocator.alloc(?[]const u8, program.functions.len)
        else
            &.{};
        @memset(source_keys, null);
        {
            var span = self.traceSpan(.semantic_source_functions);
            defer span.finish();
            for (program.functions, 0..) |function, function_id| {
                if (function.is_anonymous) continue;
                const key = if (package_cache_enabled and function.specialization_file == null and
                    function.intrinsic == null and function.protocol_body == null and !function.is_test)
                    PackageCache.functionKey(self.allocator, self.packages.?, self.source_files, function.owner, function.position, "function", function.name)
                else
                    null;
                if (key) |cache_key| if (package_cache) |*cache| {
                    var relocation_span = self.traceSpan(.package_cache_relocation);
                    defer relocation_span.finish();
                    if (cache.loadFunction(cache_key, function.name)) |cached| {
                        source_functions[function_id] = cached;
                        source_keys[function_id] = cache_key;
                        continue;
                    }
                };
                const bound_methods_before = self.bound_methods.items.len;
                self.function_analysis_has_side_effects = false;
                source_functions[function_id] = try self.analyzeFunction(function_id, function);
                // Asset reads, callback discovery and inferred layouts must
                // happen again when the lowered function cannot replay them.
                if (package_cache != null and !self.function_analysis_has_side_effects and bound_methods_before == self.bound_methods.items.len) {
                    source_keys[function_id] = key;
                }
            }
        }
        var generated_functions: std.ArrayList(Ir.Function) = .empty;
        var generated_index: usize = 0;
        var generated_dependencies: PackageCache.Dependencies = .{};
        {
            var span = self.traceSpan(.semantic_generated_functions);
            defer span.finish();
            // Only dependencies read while lowering generated bodies belong in
            // their cache. Source functions may add or remove assets on edits.
            const source_shaders = self.shader_files;
            const source_embedded_files = self.embedded_files;
            const source_embedded_uses = self.embedded_file_uses;
            if (package_cache) |cache| {
                self.shader_files = .empty;
                self.embedded_files = .empty;
                self.embedded_file_uses = .empty;
                try cache.restoreDependencies(self);
            }
            {
                var constructor_span = self.traceSpan(.semantic_constructors);
                defer constructor_span.finish();
                for (program.structures, 0..) |structure, structure_index| {
                    if (structure.is_protocol) continue;
                    for (structure.constructors, 0..) |constructor, constructor_index| {
                        const name = try std.fmt.allocPrint(self.allocator, "{s}.init#{d}", .{ structure.name, constructor_index });
                        const key = generated_keys.items[generated_index];
                        generated_index += 1;
                        const cached = if (key) |cache_key| if (package_cache) |*cache| cached: {
                            var relocation_span = self.traceSpan(.package_cache_relocation);
                            defer relocation_span.finish();
                            break :cached cache.loadFunction(cache_key, name);
                        } else null else null;
                        try generated_functions.append(
                            self.allocator,
                            cached orelse try Constructors.analyze(self, structure_index, constructor_index, constructor),
                        );
                    }
                }
            }
            {
                var method_span = self.traceSpan(.semantic_methods);
                defer method_span.finish();
                for (program.structures, 0..) |structure, structure_index| {
                    if (structure.is_protocol) continue;
                    for (structure.methods, 0..) |method, method_index| {
                        const name = if (method.is_static)
                            try std.fmt.allocPrint(self.allocator, "{s}.{s}#static{d}", .{ structure.name, method.name, method_index })
                        else
                            try std.fmt.allocPrint(self.allocator, "{s}.{s}#{d}", .{ structure.name, method.name, method_index });
                        const key = generated_keys.items[generated_index];
                        generated_index += 1;
                        const cached = if (key) |cache_key| if (package_cache) |*cache| cached: {
                            var relocation_span = self.traceSpan(.package_cache_relocation);
                            defer relocation_span.finish();
                            break :cached cache.loadFunction(cache_key, name);
                        } else null else null;
                        try generated_functions.append(
                            self.allocator,
                            cached orelse try Methods.analyze(self, structure_index, method_index, method),
                        );
                    }
                }
            }
            {
                var drop_span = self.traceSpan(.semantic_drops);
                defer drop_span.finish();
                for (program.structures) |structure| if (structure.drop) |drop| {
                    const key = generated_keys.items[generated_index];
                    generated_index += 1;
                    const nominal = self.structureIndex(structure.name) orelse return error.InvalidSource;
                    const name = try std.fmt.allocPrint(self.allocator, "{s}.$drop", .{structure.name});
                    const cached = if (key) |cache_key| if (package_cache) |*cache| cached: {
                        var relocation_span = self.traceSpan(.package_cache_relocation);
                        defer relocation_span.finish();
                        break :cached cache.loadFunction(cache_key, name);
                    } else null else null;
                    try generated_functions.append(self.allocator, cached orelse try Resources.analyzeDrop(self, nominal, structure, drop));
                };
            }
            {
                var field_span = self.traceSpan(.semantic_class_fields);
                defer field_span.finish();
                for (program.structures) |structure| if (structure.is_class and !structure.is_static) {
                    const key = generated_keys.items[generated_index];
                    generated_index += 1;
                    const nominal = self.structureIndex(structure.name) orelse return error.InvalidSource;
                    const name = try std.fmt.allocPrint(self.allocator, "{s}.$fields", .{structure.name});
                    const cached = if (key) |cache_key| if (package_cache) |*cache| cached: {
                        var relocation_span = self.traceSpan(.package_cache_relocation);
                        defer relocation_span.finish();
                        break :cached cache.loadFunction(cache_key, name);
                    } else null else null;
                    try generated_functions.append(self.allocator, cached orelse try Resources.analyzeClassFields(self, nominal, structure));
                };
            }
            for (self.recursive_value_resources, 0..) |recursive, protocol| {
                if (!recursive) continue;
                for (0..3) |kind| {
                    for ([_]Ir.Ownership{ .root, .edge }) |ownership| {
                        try generated_functions.append(self.allocator, try ValueResources.analyze(self, protocol, kind == 0, ownership, kind != 2));
                        generated_index += 1;
                    }
                }
            }
            std.debug.assert(generated_index == generated_keys.items.len);
            {
                var bound_span = self.traceSpan(.semantic_bound_methods);
                defer bound_span.finish();
                for (self.bound_methods.items) |bound| {
                    try generated_functions.append(self.allocator, try BoundMethods.analyze(self, bound));
                }
            }
            if (package_cache != null) {
                generated_dependencies = .{
                    .shader_files = self.shader_files.items,
                    .embedded_file_uses = self.embedded_file_uses.items,
                };
                self.shader_files = source_shaders;
                self.embedded_files = source_embedded_files;
                self.embedded_file_uses = source_embedded_uses;
                try generated_dependencies.restore(self);
            }
        }
        const analyzed: Ir.Program = finalized: {
            var span = self.traceSpan(.semantic_finalization);
            defer span.finish();
            var remaining = program.functions.len;
            while (remaining != 0) {
                var progressed = false;
                for (program.functions, 0..) |function, function_id| {
                    if (!function.is_anonymous or source_functions[function_id] != null or self.anonymous_captures[function_id] == null) continue;
                    source_functions[function_id] = try self.analyzeFunction(function_id, function);
                    progressed = true;
                }
                if (!progressed) break;
                remaining -= 1;
            }
            var functions: std.ArrayList(Ir.Function) = .empty;
            for (program.functions, 0..) |function, function_id| {
                if (source_functions[function_id] == null) {
                    if (!function.is_anonymous) return error.InvalidSource;
                    self.anonymous_captures[function_id] = &.{};
                    source_functions[function_id] = try self.analyzeFunction(function_id, function);
                }
                try functions.append(self.allocator, source_functions[function_id].?);
            }
            try functions.appendSlice(self.allocator, generated_functions.items);
            const static_initializer = try StaticInitialization.analyze(self);
            // Finish shader constants before cloning instructions into entry
            // points or publishing functions in the package cache.
            try ShaderAssets.finish(self);
            if (static_initializer) |initializer| {
                const initializer_id = functions.items.len;
                try functions.append(self.allocator, initializer);
                try StaticInitialization.attachToEntries(self, &functions, initializer_id);
            }
            try StaticFinalization.attachToEntries(self, &functions);
            if (package_cache) |*cache| {
                {
                    var cache_span = self.traceSpan(.package_cache_write);
                    defer cache_span.finish();
                    cache.storeFunctions(source_functions, source_keys, generated_functions.items[0..generated_keys.items.len], generated_dependencies);
                }
                self.package_functions_reused = cache.function_hits;
                self.package_function_misses = cache.function_misses;
                self.package_function_relocation_failures = cache.relocation_failures;
                self.package_functions_stored = cache.functions_stored;
            }
            break :finalized .{
                .globals = self.globals,
                .structures = self.structures,
                .enums = self.enums,
                .function_types = function_types,
                .functions = try functions.toOwnedSlice(self.allocator),
            };
        };
        {
            var span = self.traceSpan(.semantic_callback_provenance);
            defer span.finish();
            if (try @import("CallbackProvenance.zig").checkWithTrace(self.allocator, analyzed, self.trace)) |diagnostic| {
                self.diagnostic = diagnostic;
                return error.InvalidSource;
            }
        }
        return analyzed;
    }

    fn traceSpan(self: *Analyzer, phase: CompilationTrace.Phase) CompilationTrace.Span {
        const trace = self.trace orelse return .{};
        return trace.span(phase);
    }

    fn validateDeclarations(self: *Analyzer, require_entry: bool) AnalyzeError!void {
        var main: ?Ast.Function = null;
        for (self.program.functions) |function| {
            if (function.operator != null) try self.validateOperatorFunction(function);
            if (std.mem.eql(u8, function.name, "main")) {
                if (function.is_public) return self.fail(function.name_position, "'main' cannot be public");
                if (main != null) return self.fail(function.name_position, "'main' cannot be overloaded");
                main = function;
            }
            for (function.parameters, 0..) |parameter, index| {
                if (self.isAccessPattern(parameter.type)) {
                    return self.fail(parameter.position, "borrowed access tuples are non-runtime generic patterns");
                }
                // The generated header includes the method's implicit receiver.
                // This is not a source-level borrowed protocol parameter.
                if (!(function.protocol_body != null and index == 0)) try Resources.validateParameter(self, parameter);
                for (function.parameters[0..index]) |previous| {
                    if (std.mem.eql(u8, parameter.name, previous.name)) {
                        const message = try std.fmt.allocPrint(self.allocator, "parameter '{s}' is already declared", .{parameter.name});
                        return self.fail(parameter.position, message);
                    }
                }
            }
            if (self.isAccessPattern(function.return_type)) {
                return self.fail(function.name_position, "borrowed access tuples cannot be returned as values");
            }
            if (function.return_mode != .value) {
                const provenance = function.return_provenance orelse return self.fail(function.name_position, "borrowed return provenance is ambiguous; qualify it with a parameter name");
                var compatible = false;
                for (function.parameters) |parameter| if (std.mem.eql(u8, parameter.name, provenance)) {
                    compatible = if (function.return_mode == .read) parameter.mode != .value else parameter.mode == .mutable;
                    break;
                };
                if (!compatible) return self.fail(function.name_position, "borrowed return provenance must name a compatible borrowed parameter");
            }
            try Resources.validateReturn(self, function);
        }
        for (self.program.functions, 0..) |function, index| {
            for (self.program.functions[0..index]) |previous| {
                if (!std.mem.eql(u8, function.name, previous.name)) continue;
                if (Support.effectiveSignatureCollision(function.parameters, previous.parameters)) |arity| {
                    if (Support.sameParameterTypes(function.parameters, previous.parameters) and
                        Support.requiredParameterCount(function.parameters) == function.parameters.len and
                        Support.requiredParameterCount(previous.parameters) == previous.parameters.len)
                    {
                        const message = if (function.operator) |operator|
                            try std.fmt.allocPrint(self.allocator, "operator '{s}' with these operand types is already declared", .{operator.text()})
                        else
                            try std.fmt.allocPrint(self.allocator, "function '{s}' with these parameter types is already declared", .{function.name});
                        return self.fail(function.name_position, message);
                    }
                    const signature = try self.effectiveSignature(function.name, function.parameters, arity);
                    const message = try std.fmt.allocPrint(self.allocator, "function '{s}' is already exposed by the declaration at {d}:{d}", .{ signature, previous.name_position.line, previous.name_position.column });
                    return self.fail(function.name_position, message);
                }
                if (function.operator != null) continue;
                if (Arguments.arityRangesOverlap(function.parameters, previous.parameters) and
                    !Arguments.labelsCompatible(function.parameters, previous.parameters))
                {
                    const message = try std.fmt.allocPrint(self.allocator, "overloads of function '{s}' must use the same parameter labels", .{function.name});
                    return self.fail(function.name_position, message);
                }
            }
        }
        for (self.program.structures) |structure| {
            if (structure.drop) |drop| try Resources.validateDrop(self, drop);
            for (structure.constructors, 0..) |constructor, index| {
                for (constructor.parameters, 0..) |parameter, parameter_index| {
                    if (self.isAccessPattern(parameter.type)) {
                        return self.fail(parameter.position, "borrowed access tuples are non-runtime generic patterns");
                    }
                    try Resources.validateParameter(self, parameter);
                    for (constructor.parameters[0..parameter_index]) |previous| {
                        if (std.mem.eql(u8, parameter.name, previous.name)) {
                            const message = try std.fmt.allocPrint(self.allocator, "parameter '{s}' is already declared", .{parameter.name});
                            return self.fail(parameter.position, message);
                        }
                    }
                }
                for (structure.constructors[0..index]) |previous| {
                    if (Support.effectiveSignatureCollision(constructor.parameters, previous.parameters)) |arity| {
                        if (Support.sameParameterTypes(constructor.parameters, previous.parameters) and
                            Support.requiredParameterCount(constructor.parameters) == constructor.parameters.len and
                            Support.requiredParameterCount(previous.parameters) == previous.parameters.len)
                        {
                            const message = try std.fmt.allocPrint(self.allocator, "constructor for '{s}' with these parameter types is already declared", .{structure.name});
                            return self.fail(constructor.position, message);
                        }
                        const signature = try self.effectiveSignature("init", constructor.parameters, arity);
                        const message = try std.fmt.allocPrint(self.allocator, "constructor '{s}' is already exposed by the declaration at {d}:{d}", .{ signature, previous.position.line, previous.position.column });
                        return self.fail(constructor.position, message);
                    }
                    if (Arguments.arityRangesOverlap(constructor.parameters, previous.parameters) and
                        !Arguments.labelsCompatible(constructor.parameters, previous.parameters))
                    {
                        const message = try std.fmt.allocPrint(self.allocator, "constructors of '{s}' must use the same parameter labels", .{structure.name});
                        return self.fail(constructor.position, message);
                    }
                }
            }
            for (structure.methods, 0..) |method, index| {
                for (method.parameters, 0..) |parameter, parameter_index| {
                    if (self.isAccessPattern(parameter.type)) {
                        return self.fail(parameter.position, "borrowed access tuples are non-runtime generic patterns");
                    }
                    try Resources.validateParameter(self, parameter);
                    for (method.parameters[0..parameter_index]) |previous| {
                        if (std.mem.eql(u8, parameter.name, previous.name)) {
                            const message = try std.fmt.allocPrint(self.allocator, "parameter '{s}' is already declared", .{parameter.name});
                            return self.fail(parameter.position, message);
                        }
                    }
                }
                if (self.isAccessPattern(method.return_type)) {
                    return self.fail(method.name_position, "borrowed access tuples cannot be returned as values");
                }
                for (structure.methods[0..index]) |previous| {
                    if (method.is_static != previous.is_static) continue;
                    if (!std.mem.eql(u8, method.name, previous.name)) continue;
                    if (Support.effectiveSignatureCollision(method.parameters, previous.parameters)) |arity| {
                        if (Support.sameParameterTypes(method.parameters, previous.parameters) and
                            Support.requiredParameterCount(method.parameters) == method.parameters.len and
                            Support.requiredParameterCount(previous.parameters) == previous.parameters.len)
                        {
                            const message = try std.fmt.allocPrint(self.allocator, "method '{s}' with these parameter types is already declared in '{s}'", .{ method.name, structure.name });
                            return self.fail(method.name_position, message);
                        }
                        // Iterator discovery intentionally distinguishes the
                        // observable result contract of overlapping `next`
                        // overloads. Keep those declarations available so a
                        // `for` source can select the unique `T?` form or
                        // diagnose iterator ambiguity at the use site.
                        if (std.mem.eql(u8, method.name, "next")) continue;
                        const signature = try self.effectiveSignature(method.name, method.parameters, arity);
                        const message = try std.fmt.allocPrint(self.allocator, "method '{s}' is already exposed in '{s}' by the declaration at {d}:{d}", .{ signature, structure.name, previous.name_position.line, previous.name_position.column });
                        return self.fail(method.name_position, message);
                    }
                    if (Arguments.arityRangesOverlap(method.parameters, previous.parameters) and
                        !Arguments.labelsCompatible(method.parameters, previous.parameters))
                    {
                        const message = try std.fmt.allocPrint(self.allocator, "overloads of method '{s}' in '{s}' must use the same parameter labels", .{ method.name, structure.name });
                        return self.fail(method.name_position, message);
                    }
                }
            }
        }
        const entry = main orelse {
            if (require_entry) return self.fail(.{ .offset = 0, .line = 1, .column = 1 }, "missing 'main' function");
            return;
        };
        if (entry.parameters.len != 0) return self.fail(entry.name_position, "'main' must have no parameters");
        if (entry.return_type != .void and !MainBoundary.accepts(self.enums, entry.return_type)) return self.fail(entry.name_position, "'main' must return 'void' or 'Result<void,str>'");
    }

    fn validateOperatorFunction(self: *Analyzer, function: Ast.Function) AnalyzeError!void {
        const operator = function.operator.?;
        if (function.type_parameters.len != 0) return self.fail(function.name_position, "operator functions cannot declare type parameters yet");
        if (function.return_mode != .value or function.return_type == .void) {
            return self.fail(function.name_position, "operator functions must return an owned value");
        }
        const valid_arity = switch (operator) {
            .subtract => function.parameters.len == 1 or function.parameters.len == 2,
            .add, .multiply, .divide => function.parameters.len == 2,
        };
        if (!valid_arity) return self.fail(function.name_position, "operator function has invalid arity");
        var owns_operand = false;
        for (function.parameters) |parameter| {
            if (parameter.mode != .value) return self.fail(parameter.position, "operator function parameters must be passed by value");
            if (parameter.default != null) return self.fail(parameter.position, "operator functions cannot declare default arguments");
            owns_operand = owns_operand or self.typeOwnedBy(parameter.type, function.owner);
        }
        if (!owns_operand) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "operator '{s}' must use at least one nominal operand owned by its package",
                .{operator.text()},
            );
            return self.fail(function.name_position, message);
        }
    }

    fn typeOwnedBy(self: *Analyzer, type_value: Ast.Type, owner: usize) bool {
        if (type_value.optionalChild()) |child| return self.typeOwnedBy(child, owner);
        if (type_value.genericInstantiationIndex()) |index| {
            if (index >= self.program.generic_types.len) return false;
            return self.typeOwnedBy(self.program.generic_types[index].base, owner);
        }
        const index = type_value.structureIndex() orelse return false;
        if (index >= self.program.type_names.len) return false;
        const name = self.program.type_names[index];
        for (self.program.structures) |structure| {
            if (std.mem.eql(u8, structure.name, name)) return structure.owner == owner;
        }
        for (self.program.enums) |enumeration| {
            if (std.mem.eql(u8, enumeration.name, name)) return enumeration.owner == owner;
        }
        return false;
    }

    fn isAccessPattern(self: *Analyzer, type_value: Ast.Type) bool {
        const index = type_value.structureIndex() orelse return false;
        if (index >= self.program.structures.len) return false;
        const structure = self.program.structures[index];
        if (!structure.is_tuple) return false;
        for (structure.fields) |field| if (field.access_mode != .value) return true;
        return false;
    }

    fn effectiveSignature(
        self: *Analyzer,
        name: []const u8,
        parameters: []const Ast.Parameter,
        arity: usize,
    ) Allocator.Error![]const u8 {
        var signature = try std.fmt.allocPrint(self.allocator, "{s}(", .{name});
        for (parameters[0..arity], 0..) |parameter, index| {
            signature = try std.fmt.allocPrint(
                self.allocator,
                "{s}{s}{s}",
                .{ signature, if (index == 0) "" else ", ", self.typeName(parameter.type) },
            );
        }
        return std.fmt.allocPrint(self.allocator, "{s})", .{signature});
    }

    fn analyzeFunction(self: *Analyzer, function_id: Ir.FunctionId, function: Ast.Function) AnalyzeError!Ir.Function {
        if (function.protocol_body) |origin| {
            const protocol = self.structureIndex(origin.protocol) orelse return error.InvalidSource;
            var lowered = try Methods.analyze(self, protocol, origin.method, self.program.structures[protocol].methods[origin.method]);
            lowered.name = function.name;
            return lowered;
        }
        if (function.intrinsic) |intrinsic| switch (intrinsic) {
            .system_adapter => |adapter| return InjectedSystems.analyze(self, function, adapter),
            else => {},
        };
        const previous_member_context = self.member_context;
        const previous_extension_context = self.extension_context;
        if (function.is_anonymous) {
            const access = self.anonymous_access[function_id];
            self.member_context = if (access) |value| value.member else null;
            self.extension_context = if (access) |value| value.extension else false;
        }
        defer self.member_context = previous_member_context;
        defer self.extension_context = previous_extension_context;
        const previous_owner_context = self.owner_context;
        self.owner_context = function.owner;
        defer self.owner_context = previous_owner_context;
        const previous_module_context = self.module_context;
        self.module_context = if (std.mem.lastIndexOfScalar(u8, function.name, '.')) |separator|
            function.name[0..separator]
        else if (std.mem.eql(u8, function.name, "main") and self.program.entry_module.len != 0)
            self.program.entry_module
        else
            null;
        defer self.module_context = previous_module_context;
        const previous_specialization_file = self.specialization_file;
        self.specialization_file = function.specialization_file;
        defer self.specialization_file = previous_specialization_file;
        const previous_function_context = self.function_context;
        self.function_context = function;
        defer self.function_context = previous_function_context;
        var builder: FunctionBuilder = .{
            .return_type = function.return_type,
            .current_position = function.position,
        };
        try builder.blocks.append(self.allocator, .{});
        const captures = if (function.is_anonymous)
            self.anonymous_captures[function_id] orelse &.{}
        else
            &.{};
        const capture_types = try self.allocator.alloc(Types.Type, captures.len);
        for (captures, 0..) |capture, capture_index| {
            capture_types[capture_index] = .address;
            try builder.value_types.append(self.allocator, .address);
            try builder.bindings.append(self.allocator, .{
                .name = capture.name,
                .nominal_receiver = capture.nominal_receiver,
                .type = capture.type,
                .reference = capture_index,
                .mutable = capture.mutable,
                .borrowed_root = capture.borrowed_root,
                .borrowed_mode = capture.borrowed_mode,
            });
        }
        var parameter_types: std.ArrayList(Types.Type) = .empty;
        for (function.parameters, captures.len..) |parameter, value| {
            try parameter_types.append(self.allocator, try Collections.bindFunctionParameter(self, &builder, parameter, value));
        }

        const ends_with_return = try self.analyzeStatements(&builder, function, function.statements);
        if (function.return_type == .void) {
            if (!ends_with_return) {
                try Resources.emitActiveDrops(self, &builder, 0);
                self.terminate(&builder, .return_void);
            }
        } else if (!ends_with_return) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "function '{s}' must return '{s}' on every path",
                .{ function.name, self.typeName(function.return_type) },
            );
            return self.fail(function.name_position, message);
        }

        var blocks: std.ArrayList(Ir.Block) = .empty;
        for (builder.blocks.items) |*block| {
            try blocks.append(self.allocator, .{
                .instructions = try block.finishInstructions(self.allocator),
                .instruction_positions = try block.instruction_positions.toOwnedSlice(self.allocator),
                .terminator = block.terminator orelse return error.InvalidSource,
                .terminator_position = block.terminator_position,
            });
        }
        const owned_blocks = try blocks.toOwnedSlice(self.allocator);
        return .{
            .name = function.name,
            .is_test_entry = function.is_test_entry,
            .source_position = function.name_position,
            .capture_types = capture_types,
            .parameter_types = try parameter_types.toOwnedSlice(self.allocator),
            .return_type = Collections.loweredBorrowType(self.structures, function.return_mode, function.return_type),
            .value_types = try builder.value_types.toOwnedSlice(self.allocator),
            .local_types = try builder.local_types.toOwnedSlice(self.allocator),
            .borrow_origins = try builder.borrow_origins.toOwnedSlice(self.allocator),
            .borrow_ends = try builder.borrow_ends.toOwnedSlice(self.allocator),
            .blocks = owned_blocks,
        };
    }

    pub fn prepareAnonymousCaptures(
        self: *Analyzer,
        builder: *FunctionBuilder,
        function_id: Ir.FunctionId,
    ) AnalyzeError![]const Ir.ValueId {
        if (function_id >= self.program.functions.len or !self.program.functions[function_id].is_anonymous) return &.{};
        self.function_analysis_has_side_effects = true;
        if (self.anonymous_access[function_id] == null) {
            self.anonymous_access[function_id] = .{
                .member = self.member_context,
                .extension = self.extension_context,
            };
        }
        var infos: std.ArrayList(AnonymousCapture) = .empty;
        var values: std.ArrayList(Ir.ValueId) = .empty;
        for (builder.bindings.items) |binding| {
            if (!binding.available or !functionMentionsName(self.program, self.program.functions[function_id], binding.name)) continue;
            const reference = if (binding.reference) |existing|
                existing
            else if (binding.local) |local| reference: {
                const created = try self.newValue(builder, .address);
                try self.emit(builder, .{ .local_address = .{ .result = created, .local = local } });
                break :reference created;
            } else if (binding.value) |value| reference: {
                const local = builder.local_types.items.len;
                try builder.local_types.append(self.allocator, binding.type);
                try self.emit(builder, .{ .local_store = .{ .local = local, .operand = value } });
                const created = try self.newValue(builder, .address);
                try self.emit(builder, .{ .local_address = .{ .result = created, .local = local } });
                break :reference created;
            } else continue;
            try Resources.recordBorrow(self, builder, binding.name, reference);
            try infos.append(self.allocator, .{
                .name = binding.name,
                .nominal_receiver = binding.nominal_receiver,
                .type = binding.type,
                .mutable = binding.mutable,
                .borrowed_root = binding.borrowed_root,
                .borrowed_mode = binding.borrowed_mode,
            });
            try values.append(self.allocator, reference);
        }
        const capture_infos = try infos.toOwnedSlice(self.allocator);
        if (self.anonymous_captures[function_id]) |existing| {
            if (existing.len != capture_infos.len) return self.fail(self.program.functions[function_id].position, "anonymous function has inconsistent lexical captures");
        } else self.anonymous_captures[function_id] = capture_infos;
        return values.toOwnedSlice(self.allocator);
    }

    pub fn analyzeStatements(self: *Analyzer, builder: *FunctionBuilder, function: Ast.Function, statements: []const Ast.Statement) AnalyzeError!bool {
        for (statements) |statement| {
            builder.current_position = statement.position();
            if (try self.analyzeStatement(builder, function, statement)) return true;
        }
        return false;
    }

    pub fn analyzeParameterDefault(self: *Analyzer, builder: *FunctionBuilder, parameter: Ast.Parameter) AnalyzeError!TypedValue {
        return Defaults.analyze(self, builder, parameter);
    }
    fn analyzeStatement(self: *Analyzer, builder: *FunctionBuilder, function: Ast.Function, statement: Ast.Statement) AnalyzeError!bool {
        return switch (statement) {
            .variable_declaration => |declaration| variable: {
                if (declaration.destructuring.len != 0)
                    try Tuples.analyzeDestructuring(self, builder, declaration)
                else
                    try Bindings.analyzeVariable(self, builder, declaration);
                break :variable false;
            },
            .assignment_statement => |assignment| assignment_statement: {
                try Mutation.analyzeAssignment(self, builder, assignment);
                break :assignment_statement false;
            },
            .return_statement => |return_statement| return_value: {
                if (builder.mutating_return) |context|
                    try Methods.analyzeMutatingReturnStatement(self, builder, function, context, return_statement)
                else
                    try Bindings.analyzeReturn(self, builder, function, return_statement);
                break :return_value true;
            },
            .yield_statement => |yield_statement| self.fail(yield_statement.position, "yield is only valid as the final statement of a value-producing match block"),
            .expression_statement => |expression| switch (expression.value) {
                .call => |call| {
                    if (try self.analyzeCall(builder, call)) |value| if (value.transferred and (Resources.needsDrop(self, value.type) or Resources.containsClass(self, value.type)))
                        try Resources.emitDrop(self, builder, value.type, value.value);
                    return false;
                },
                .match_expression => |match_value| return Matches.analyzeStatement(self, builder, function, match_value),
                .cascade => {
                    const value = try self.analyzeExpression(builder, expression);
                    if (value.transferred and (Resources.needsDrop(self, value.type) or Resources.containsClass(self, value.type))) {
                        try Resources.emitDrop(self, builder, value.type, value.value);
                    }
                    return false;
                },
                .unary => |unary| if (unary.operator == .try_result) {
                    try Try.analyzeStatement(self, builder, unary);
                    return false;
                } else unreachable,
                else => unreachable,
            },
            .print_statement => |print_statement| effect: {
                try self.analyzePrint(builder, print_statement);
                break :effect false;
            },
            .assert_statement => |assert_statement| effect: {
                try self.analyzeAssert(builder, assert_statement);
                break :effect false;
            },
            .panic_statement => |panic_statement| fatal: {
                try self.analyzePanic(builder, panic_statement);
                break :fatal true;
            },
            .if_statement => |conditional| Control.analyzeIf(self, builder, function, conditional),
            .while_statement => |loop| Control.analyzeWhile(self, builder, function, loop),
            .for_statement => |loop| Control.analyzeFor(self, builder, function, loop),
            .mutex_statement => |mutex| Control.analyzeMutex(self, builder, function, mutex),
            .break_statement => |position| Control.analyzeLoopControl(self, builder, position, false),
            .continue_statement => |position| Control.analyzeLoopControl(self, builder, position, true),
        };
    }

    pub fn analyzeExpression(self: *Analyzer, builder: *FunctionBuilder, expression: *const Ast.Expression) AnalyzeError!TypedValue {
        return self.analyzeExpressionExpected(builder, expression, null);
    }

    pub fn analyzeExpressionExpected(
        self: *Analyzer,
        builder: *FunctionBuilder,
        expression: *const Ast.Expression,
        expected: ?Types.Type,
    ) AnalyzeError!TypedValue {
        const value = try switch (expression.value) {
            .integer => |lexeme| integer: {
                const target = if (expected != null and expected.?.isInteger()) expected.? else Types.Type.int;
                break :integer try self.emitIntegerLiteral(builder, lexeme, false, target, expression.position);
            },
            .floating => |lexeme| floating: {
                const target = if (expected != null and expected.?.isFloat()) expected.? else Types.Type.float32;
                break :floating try self.emitFloatingLiteral(builder, lexeme, target, expression.position);
            },
            .boolean => |value| self.emitBool(builder, value),
            .null_value => Optionals.analyzeNull(self, builder, expected, expression.position),
            .string => |value| self.emitString(builder, value),
            .interpolated_string => |value| self.analyzeInterpolatedString(builder, value),
            .identifier => |name| identifier: {
                if (Support.findBinding(builder.bindings.items, name) != null) {
                    break :identifier Borrowing.analyzeIdentifier(self, builder, expression.position, name);
                }
                if (expected) |target| {
                    break :identifier (try Callbacks.reference(self, builder, expression.position, name, target)) orelse
                        Borrowing.analyzeIdentifier(self, builder, expression.position, name);
                }
                break :identifier (try Callbacks.inferredReference(self, builder, expression.position, name)) orelse
                    Borrowing.analyzeIdentifier(self, builder, expression.position, name);
            },
            .generic_reference => self.fail(expression.position, "generic type reference was not specialized"),
            .field_access => |access| function_reference: {
                // A module's principal enum and its helper functions can share
                // a qualified prefix. Preserve variant identity before trying
                // to infer a callback from that same spelling.
                if (access.base.value == .identifier and Support.findBinding(builder.bindings.items, access.base.value.identifier) == null) {
                    if (Enums.find(self, access.base.value.identifier)) |enum_index| {
                        for (self.program.enums[enum_index].variants) |variant| {
                            if (std.mem.eql(u8, variant.name, access.name)) {
                                break :function_reference try self.analyzeFieldAccess(builder, access);
                            }
                        }
                    }
                }
                if (try Callbacks.memberReference(self, builder, access, expected)) |reference| {
                    break :function_reference reference;
                }
                if (access.base.value == .identifier and Support.findBinding(builder.bindings.items, access.base.value.identifier) != null) {
                    break :function_reference try self.analyzeFieldAccess(builder, access);
                }
                if (try GenericSyntax.qualifiedName(self.allocator, expression)) |name| {
                    if (expected) |target| {
                        if (try Callbacks.reference(self, builder, expression.position, name, target)) |reference| break :function_reference reference;
                    } else if (try Callbacks.inferredReference(self, builder, expression.position, name)) |reference| break :function_reference reference;
                }
                break :function_reference try self.analyzeFieldAccess(builder, access);
            },
            .call => |call| (try self.analyzeCall(builder, call)) orelse {
                const message = try std.fmt.allocPrint(self.allocator, "function '{s}' returns 'void' and cannot be used as a value", .{call.name});
                return self.fail(call.name_position, message);
            },
            .cascade => |cascade| Cascades.analyze(self, builder, cascade, expected),
            .unary => |unary| self.analyzeUnary(builder, unary, expected),
            .binary => |binary| self.analyzeBinary(builder, binary, expected),
            .conversion => |conversion| self.analyzeConversion(builder, conversion),
            .string_count => |operand| self.analyzeStringCount(builder, operand),
            .sequence_literal => |literal| Collections.analyzeLiteral(self, builder, literal, expected, expression.position),
            .tuple_literal => |literal| Tuples.analyzeLiteral(self, builder, literal, expected, expression.position),
            .index_access => |access| Collections.analyzeIndex(self, builder, access),
            .slice_access => |access| Collections.analyzeSlice(self, builder, access, expected),
            .match_expression => |match_value| Matches.analyze(self, builder, match_value),
        };
        if (expected) |target| return self.coerce(builder, value, target, expression.position);
        return value;
    }

    fn analyzeUnary(
        self: *Analyzer,
        builder: *FunctionBuilder,
        unary: Ast.Expression.Unary,
        expected: ?Types.Type,
    ) AnalyzeError!TypedValue {
        if (unary.operator == .try_result) return Try.analyzeValue(self, builder, unary);
        if (unary.operator == .move) return Moves.analyze(self, builder, unary);
        if (unary.operator == .copy) return Copies.analyze(self, builder, unary);
        if (unary.operator == .borrow_read or unary.operator == .borrow_mutable) return Collections.analyzeView(self, builder, unary);
        if (unary.operator == .force_optional) return self.analyzeForcedOptional(builder, unary);
        if (unary.operator == .logical_not) {
            const operand = try self.analyzeExpressionExpected(builder, unary.operand, .bool);
            if (operand.type != .bool) {
                const message = try std.fmt.allocPrint(self.allocator, "operator '!' expects 'bool', found '{s}'", .{operand.type.name()});
                return self.fail(unary.operator_position, message);
            }
            const false_value = try self.emitBool(builder, false);
            const result = try self.newValue(builder, .bool);
            try self.emit(builder, .{ .binary = .{
                .result = result,
                .operator = .equal,
                .left = operand.value,
                .right = false_value.value,
            } });
            return .{ .type = .bool, .value = result };
        }
        switch (unary.operand.value) {
            .integer => |lexeme| {
                const target = if (expected != null and expected.?.isInteger()) expected.? else Types.Type.int;
                if (target.isSignedInteger()) return self.emitIntegerLiteral(builder, lexeme, true, target, unary.operator_position);
            },
            else => {},
        }

        const operand = try self.analyzeExpressionExpected(builder, unary.operand, if (expected != null and expected.?.isNumeric()) expected else null);
        if (!operand.type.isNumeric()) {
            if (try Operators.analyzeUnary(self, builder, unary, operand)) |result| return result;
            const message = try std.fmt.allocPrint(
                self.allocator,
                "operator '-' expects a numeric value, found '{s}'",
                .{operand.type.name()},
            );
            return self.fail(unary.operator_position, message);
        }
        const result = try self.newValue(builder, operand.type);
        try self.emit(builder, .{ .unary = .{
            .result = result,
            .operator = .negate,
            .operand = operand.value,
        } });
        return .{ .type = operand.type, .value = result };
    }

    fn analyzeForcedOptional(self: *Analyzer, builder: *FunctionBuilder, unary: Ast.Expression.Unary) AnalyzeError!TypedValue {
        const operand = try self.analyzeExpression(builder, unary.operand);
        if (operand.type.optionalChild() == null) {
            const message = try std.fmt.allocPrint(self.allocator, "postfix '!' expects an optional value, found '{s}'", .{self.typeName(operand.type)});
            return self.fail(unary.operator_position, message);
        }
        return Optionals.unwrapOrPanic(self, builder, operand, unary.operator_position, "forced optional extraction failed");
    }

    fn analyzeBinary(
        self: *Analyzer,
        builder: *FunctionBuilder,
        binary: Ast.Expression.Binary,
        expected: ?Types.Type,
    ) AnalyzeError!TypedValue {
        if (binary.operator == .logical_and or binary.operator == .logical_or) {
            return self.analyzeLogical(builder, binary);
        }
        if (binary.operator == .coalesce) return self.analyzeCoalesce(builder, binary);
        const equality = binary.operator == .equal or binary.operator == .not_equal;
        var left: TypedValue = undefined;
        var right: TypedValue = undefined;
        if (equality and binary.left.value == .null_value) {
            right = try self.analyzeExpression(builder, binary.right);
            left = try self.analyzeExpressionExpected(builder, binary.left, right.type);
        } else {
            const left_hint = if (expected != null and expected.?.isNumeric() and Support.isNumericLiteral(binary.left)) expected else null;
            left = try self.analyzeExpressionExpected(builder, binary.left, left_hint);
            if (equality and binary.right.value == .null_value) {
                right = try self.analyzeExpressionExpected(builder, binary.right, left.type);
            } else {
                const right_hint = if (Support.isNumericLiteral(binary.right))
                    (if (expected != null and expected.?.isNumeric()) expected else if (left.type.isNumeric()) left.type else null)
                else
                    null;
                right = try self.analyzeExpressionExpected(builder, binary.right, right_hint);
            }
        }
        if (equality and left.type != right.type) {
            if (Optionals.canConvert(right.type, left.type)) {
                right = try self.coerce(builder, right, left.type, binary.right.position);
            } else if (Optionals.canConvert(left.type, right.type)) {
                left = try self.coerce(builder, left, right.type, binary.left.position);
            }
        }
        if (binary.operator == .add and left.type == .str and right.type == .str) {
            const result = try self.newValue(builder, .str);
            try self.emit(builder, .{ .string_concat = .{
                .result = result,
                .left = left.value,
                .right = right.value,
            } });
            if (left.transferred) try Resources.emitDrop(self, builder, left.type, left.value);
            if (right.transferred) try Resources.emitDrop(self, builder, right.type, right.value);
            return .{ .type = .str, .value = result, .transferred = true };
        }
        const ordering = binary.operator == .less or binary.operator == .less_equal or
            binary.operator == .greater or binary.operator == .greater_equal;
        const bitwise = binary.operator == .bit_and or binary.operator == .bit_xor;
        const shift = binary.operator == .shift_left or binary.operator == .shift_right;
        if (left.type.isNumeric() and right.type.isNumeric() and !shift) {
            if (Numeric.commonNumeric(left.type, right.type)) |common| {
                left = try self.coerce(builder, left, common, binary.left.position);
                right = try self.coerce(builder, right, common, binary.right.position);
            }
        }
        const same_numeric = left.type == right.type and left.type.isNumeric();
        // Testing absence never compares the payload (which may be a dynamic
        // protocol or another non-comparable type). Optional control flow uses
        // the same IR comparison against an absent value.
        const null_comparison = equality and left.type == right.type and left.type.optionalChild() != null and
            (binary.left.value == .null_value or binary.right.value == .null_value);
        const valid = if (bitwise)
            same_numeric and left.type.isInteger() and !left.type.isSignedInteger()
        else if (shift)
            left.type.isInteger() and !left.type.isSignedInteger() and right.type.isInteger()
        else if (equality)
            null_comparison or same_numeric or (left.type == right.type and Support.isComparable(self, left.type))
        else
            same_numeric and (!left.type.isFloat() or binary.operator != .remainder);
        if (!valid) {
            if (try Operators.analyzeBinary(self, builder, binary, left, right)) |result| return result;
            const message = if (!equality)
                try std.fmt.allocPrint(
                    self.allocator,
                    "operator '{s}' does not accept '{s}' and '{s}'",
                    .{ Support.binaryOperatorText(binary.operator), self.typeName(left.type), self.typeName(right.type) },
                )
            else
                try std.fmt.allocPrint(
                    self.allocator,
                    "operator '{s}' does not accept '{s}' and '{s}'",
                    .{ Support.binaryOperatorText(binary.operator), self.typeName(left.type), self.typeName(right.type) },
                );
            return self.fail(binary.operator_position, message);
        }
        const result_type: Types.Type = if (equality or ordering) .bool else left.type;
        const result = try self.newValue(builder, result_type);
        try self.emit(builder, .{ .binary = .{
            .result = result,
            .operator = switch (binary.operator) {
                .add => .add,
                .subtract => .subtract,
                .multiply => .multiply,
                .divide => .divide,
                .remainder => .remainder,
                .less => .less,
                .less_equal => .less_equal,
                .greater => .greater,
                .greater_equal => .greater_equal,
                .equal => .equal,
                .not_equal => .not_equal,
                .logical_and, .logical_or, .coalesce => unreachable,
                .bit_and => .bit_and,
                .bit_xor => .bit_xor,
                .shift_left => .shift_left,
                .shift_right => .shift_right,
            },
            .left = left.value,
            .right = right.value,
        } });
        if (left.transferred and Resources.ownsValue(self, left.type)) {
            try Resources.emitDrop(self, builder, left.type, left.value);
        }
        if (right.transferred and Resources.ownsValue(self, right.type)) {
            try Resources.emitDrop(self, builder, right.type, right.value);
        }
        return .{ .type = result_type, .value = result };
    }

    fn analyzeCoalesce(self: *Analyzer, builder: *FunctionBuilder, binary: Ast.Expression.Binary) AnalyzeError!TypedValue {
        const left = try self.analyzeExpression(builder, binary.left);
        const child = left.type.optionalChild() orelse {
            const message = try std.fmt.allocPrint(self.allocator, "left operand of '??' must be optional, found '{s}'", .{self.typeName(left.type)});
            return self.fail(binary.operator_position, message);
        };
        const presence = try Optionals.emitPresence(self, builder, left);
        const present = try self.newBlock(builder);
        const absent = try self.newBlock(builder);
        const merge = try self.newBlock(builder);
        self.terminate(builder, .{ .branch = .{ .condition = presence.value, .then_block = present, .else_block = absent } });

        builder.current_block = absent;
        // Collection literals obtain their element/shape from the optional
        // payload, just like typed bindings and parameters. Keep ordinary
        // numeric fallbacks independently typed so widening is unchanged.
        const right_hint = switch (binary.right.value) {
            .sequence_literal, .tuple_literal => Optionals.expectedContext(left.type, binary.right),
            else => null,
        };
        var right = try self.analyzeExpressionExpected(builder, binary.right, right_hint);
        const result_type = if (right.type == left.type)
            left.type
        else if (right.type == child)
            child
        else if (child.isNumeric() and right.type.isNumeric())
            Numeric.commonNumeric(child, right.type) orelse {
                const message = try std.fmt.allocPrint(self.allocator, "right operand of '??' expects '{s}' or '{s}', found '{s}'", .{ self.typeName(child), self.typeName(left.type), self.typeName(right.type) });
                return self.fail(binary.right.position, message);
            }
        else {
            const message = try std.fmt.allocPrint(self.allocator, "right operand of '??' expects '{s}' or '{s}', found '{s}'", .{ self.typeName(child), self.typeName(left.type), self.typeName(right.type) });
            return self.fail(binary.right.position, message);
        };
        if (right.type != result_type) right = try self.coerce(builder, right, result_type, binary.right.position);
        const result = try self.newValue(builder, result_type);
        if (Resources.requiresRetain(self, result_type) and !right.transferred) try Resources.retainValue(self, builder, result_type, right.value);
        try self.emit(builder, .{ .copy = .{ .result = result, .operand = right.value } });
        self.terminate(builder, .{ .jump = merge });

        builder.current_block = present;
        var selected = if (result_type == left.type) left else try Optionals.unwrap(self, builder, left);
        if (selected.type != result_type) selected = try self.coerce(builder, selected, result_type, binary.left.position);
        if (Resources.requiresRetain(self, result_type) and !selected.transferred) try Resources.retainValue(self, builder, result_type, selected.value);
        try self.emit(builder, .{ .copy = .{ .result = result, .operand = selected.value } });
        self.terminate(builder, .{ .jump = merge });
        builder.current_block = merge;
        const lexical_borrows = try self.allocator.alloc(Model.LexicalBorrow, left.lexical_borrows.len + right.lexical_borrows.len);
        @memcpy(lexical_borrows[0..left.lexical_borrows.len], left.lexical_borrows);
        @memcpy(lexical_borrows[left.lexical_borrows.len..], right.lexical_borrows);
        return .{
            .type = result_type,
            .value = result,
            .transferred = Resources.ownsValue(self, result_type),
            .lexical_captures = left.lexical_captures or right.lexical_captures,
            .lexical_borrows = lexical_borrows,
        };
    }

    fn analyzeLogical(self: *Analyzer, builder: *FunctionBuilder, binary: Ast.Expression.Binary) AnalyzeError!TypedValue {
        const left = try self.analyzeExpression(builder, binary.left);
        if (left.type != .bool) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "operator '{s}' expects 'bool' operands, found '{s}'",
                .{ Support.binaryOperatorText(binary.operator), left.type.name() },
            );
            return self.fail(binary.operator_position, message);
        }

        const result = try self.newValue(builder, .bool);
        const right_block = try self.newBlock(builder);
        const short_block = try self.newBlock(builder);
        const merge_block = try self.newBlock(builder);
        self.terminate(builder, .{ .branch = if (binary.operator == .logical_and) .{
            .condition = left.value,
            .then_block = right_block,
            .else_block = short_block,
        } else .{
            .condition = left.value,
            .then_block = short_block,
            .else_block = right_block,
        } });

        builder.current_block = short_block;
        try self.emit(builder, .{ .constant_bool = .{
            .result = result,
            .value = binary.operator == .logical_or,
        } });
        self.terminate(builder, .{ .jump = merge_block });

        builder.current_block = right_block;
        const right = try self.analyzeExpression(builder, binary.right);
        if (right.type != .bool) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "operator '{s}' expects 'bool' operands, found '{s}'",
                .{ Support.binaryOperatorText(binary.operator), right.type.name() },
            );
            return self.fail(binary.operator_position, message);
        }
        try self.emit(builder, .{ .copy = .{ .result = result, .operand = right.value } });
        self.terminate(builder, .{ .jump = merge_block });
        builder.current_block = merge_block;
        return .{ .type = .bool, .value = result };
    }

    pub fn findAstStructure(self: *Analyzer, name: []const u8) ?Ast.Structure {
        for (self.program.structures) |structure| {
            if (std.mem.eql(u8, structure.name, name)) return structure;
        }
        return null;
    }

    pub fn structureIndex(self: *Analyzer, name: []const u8) ?usize {
        for (self.structures, 0..) |structure, index| {
            if (std.mem.eql(u8, structure.name, name)) return index;
        }
        return null;
    }

    pub fn resolveStructureIndex(self: *Analyzer, name: []const u8) ?usize {
        if (std.mem.indexOfScalar(u8, name, '.') == null) if (self.member_context) |context| {
            var prefix = self.structures[context].name;
            while (true) {
                const candidate = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ prefix, name }) catch return null;
                if (self.structureIndex(candidate)) |index| return index;
                prefix = if (std.mem.lastIndexOfScalar(u8, prefix, '.')) |dot| prefix[0..dot] else break;
            }
        };
        return self.structureIndex(name);
    }

    pub fn ownerStorageVisible(self: *Analyzer, structure_index: usize, position: Source.Position) bool {
        const declaration = self.findAstStructure(self.structures[structure_index].name) orelse return false;
        if (position.file == declaration.position.file or Visibility.sameModule(self, structure_index)) return true;
        for (self.program.uses) |use_value| {
            if (use_value.position.file == position.file and use_value.type_target != null and use_value.type_target.? == Ast.Type.structure(structure_index)) return true;
        }
        return false;
    }

    pub fn typeName(self: *Analyzer, type_value: Types.Type) []const u8 {
        if (type_value.optionalChild()) |child| {
            return std.fmt.allocPrint(self.allocator, "{s}?", .{self.typeName(child)}) catch "optional";
        }
        if (type_value.structureIndex()) |index| {
            if (index < self.structures.len) return self.structures[index].name;
        }
        return type_value.name();
    }

    fn analyzeFieldAccess(self: *Analyzer, builder: *FunctionBuilder, access: Ast.Expression.FieldAccess) AnalyzeError!TypedValue {
        if (try GenericSyntax.qualifiedName(self.allocator, access.base)) |owner_name| {
            if (Enums.find(self, owner_name)) |enum_index| {
                return Enums.analyzeValue(self, builder, access.name, access.name_position, enum_index);
            }
            if (StaticMembers.ownerIndex(self, owner_name)) |structure_index| {
                if (!Visibility.typeVisible(self, structure_index, access.name_position)) {
                    return self.fail(access.name_position, "nested type is unavailable in this context");
                }
                if (try StaticMembers.analyzeLoad(self, builder, structure_index, access.name, access.name_position)) |value| return value;
                return self.fail(access.name_position, "type has no static field with this name");
            }
        }
        const base = try self.analyzeExpression(builder, access.base);
        if (access.safe) return self.analyzeSafeFieldAccess(builder, access, base);
        return self.analyzeFieldValue(builder, access, base);
    }

    fn analyzeSafeFieldAccess(
        self: *Analyzer,
        builder: *FunctionBuilder,
        access: Ast.Expression.FieldAccess,
        optional_base: TypedValue,
    ) AnalyzeError!TypedValue {
        if (optional_base.type.optionalChild() == null) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "safe access '?.' requires an optional receiver, found '{s}'",
                .{self.typeName(optional_base.type)},
            );
            return self.fail(access.name_position, message);
        }
        const presence = try Optionals.emitPresence(self, builder, optional_base);
        const present_block = try self.newBlock(builder);
        const absent_block = try self.newBlock(builder);
        const merge_block = try self.newBlock(builder);
        self.terminate(builder, .{ .branch = .{
            .condition = presence.value,
            .then_block = present_block,
            .else_block = absent_block,
        } });

        builder.current_block = present_block;
        const base = try Optionals.unwrap(self, builder, optional_base);
        const field = try self.analyzeFieldValue(builder, access, base);
        const result = if (field.type.optionalChild() != null)
            field
        else
            (try Optionals.promote(self, builder, field, .optional(field.type))).?;
        self.terminate(builder, .{ .jump = merge_block });

        builder.current_block = absent_block;
        try self.emit(builder, .{ .optional_null = .{ .result = result.value } });
        self.terminate(builder, .{ .jump = merge_block });
        builder.current_block = merge_block;
        return result;
    }

    pub fn analyzeFieldValue(
        self: *Analyzer,
        builder: *FunctionBuilder,
        access: Ast.Expression.FieldAccess,
        base: TypedValue,
    ) AnalyzeError!TypedValue {
        const structure_index = base.type.structureIndex() orelse {
            const message = try std.fmt.allocPrint(self.allocator, "type '{s}' has no fields", .{self.typeName(base.type)});
            return self.fail(access.name_position, message);
        };
        if (try Enums.analyzeProperty(self, builder, base, access.name, access.name_position)) |value| return value;
        const structure = self.structures[structure_index];
        if (structure.is_tuple) {
            if (!structure.tuple_named) {
                return self.fail(access.name_position, "a positional tuple has no named members; use destructuring");
            }
            for (structure.fields, 0..) |field, field_index| {
                if (!std.mem.eql(u8, field.name, access.name)) continue;
                const result = try self.newValue(builder, field.type);
                try self.emit(builder, .{ .field_load = .{ .result = result, .base = base.value, .field = field_index } });
                return ProjectionOwnership.finishLoad(self, builder, base, .{ .type = field.type, .value = result, .borrowed_root = base.borrowed_root, .borrowed_mode = base.borrowed_mode });
            }
            const message = try std.fmt.allocPrint(self.allocator, "type '{s}' has no member named '{s}'", .{ self.typeName(base.type), access.name });
            return self.fail(access.name_position, message);
        }
        const declaration = self.findAstStructure(structure.name) orelse {
            const message = try std.fmt.allocPrint(self.allocator, "type '{s}' has no fields", .{self.typeName(base.type)});
            return self.fail(access.name_position, message);
        };
        if (!structure.is_tuple and declaration.drop != null and !self.ownerStorageVisible(structure_index, access.name_position)) {
            return self.fail(access.name_position, "owner structure storage is private to its declaring file and direct module users");
        }
        if (declaration.is_local and access.name_position.file != declaration.position.file) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "members of local structure '{s}' are unavailable outside its source file",
                .{structure.name},
            );
            return self.fail(access.name_position, message);
        }
        if (declaration.is_internal and !Visibility.packageVisible(self, declaration.owner)) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "members of package-visible structure '{s}' are unavailable outside its package",
                .{structure.name},
            );
            return self.fail(access.name_position, message);
        }
        if (structure.is_protocol) {
            for (declaration.methods) |requirement| {
                const accessor = requirement.accessor orelse continue;
                if (accessor.kind != .get or !std.mem.eql(u8, accessor.property, access.name)) continue;
                return (try Methods.analyzeCallWithReceiver(self, builder, .{
                    .name = requirement.name,
                    .name_position = access.name_position,
                    .receiver = access.base,
                    .compiler_generated = true,
                    .arguments = &.{},
                }, base, null)) orelse error.InvalidSource;
            }
            const message = try std.fmt.allocPrint(self.allocator, "protocol '{s}' has no property named '{s}'", .{ structure.name, access.name });
            return self.fail(access.name_position, message);
        }
        for (structure.fields, 0..) |field, field_index| {
            if (!std.mem.eql(u8, field.name, access.name)) continue;
            const inherited = Inheritance.fieldByIndex(self, structure_index, field_index) orelse return error.InvalidSource;
            const source_field = inherited.declaration;
            if (!Visibility.memberVisible(self, inherited.owner, source_field, access.name_position)) {
                const message = if (source_field.is_local)
                    try std.fmt.allocPrint(self.allocator, "field '{s}' is local to its source file", .{field.name})
                else
                    try std.fmt.allocPrint(self.allocator, "field '{s}' is {s} and unavailable here", .{ field.name, Visibility.name(source_field) });
                return self.fail(access.name_position, message);
            }
            if (source_field.property != null and !insideOwnAccessor(self, self.program.structures[inherited.owner].name, source_field.name)) {
                const getter_name = try std.fmt.allocPrint(self.allocator, "$get.{s}", .{source_field.name});
                return (try Methods.analyzeCallWithReceiver(self, builder, .{
                    .name = getter_name,
                    .name_position = access.name_position,
                    .receiver = access.base,
                    .compiler_generated = true,
                    .arguments = &.{},
                }, base, null)) orelse error.InvalidSource;
            }
            const result = try self.newValue(builder, field.type);
            try self.emit(builder, .{ .field_load = .{ .result = result, .base = base.value, .field = field_index } });
            const reference = if (base.reference != null and base.borrowed_mode == .mutable and field.mutable) reference: {
                const field_reference = try self.newValue(builder, .address);
                try self.emit(builder, .{ .reference_field = .{
                    .result = field_reference,
                    .reference = base.reference.?,
                    .structure = structure_index,
                    .field = field_index,
                } });
                break :reference field_reference;
            } else null;
            return ProjectionOwnership.finishLoad(self, builder, base, .{ .type = field.type, .value = result, .borrowed_root = base.borrowed_root, .borrowed_mode = base.borrowed_mode, .reference = reference, .lexical_captures = base.lexical_captures, .lexical_borrows = base.lexical_borrows });
        }
        const message = try std.fmt.allocPrint(
            self.allocator,
            "type '{s}' has no member named '{s}'",
            .{ structure.name, access.name },
        );
        return self.fail(access.name_position, message);
    }

    fn insideOwnAccessor(self: *Analyzer, owner: []const u8, property: []const u8) bool {
        const function = self.function_context orelse return false;
        const accessor = function.accessor orelse return false;
        return std.mem.eql(u8, accessor.owner, owner) and std.mem.eql(u8, accessor.property, property);
    }

    fn analyzeStructureInitializer(
        self: *Analyzer,
        builder: *FunctionBuilder,
        call: Ast.Expression.Call,
        structure_index: usize,
    ) AnalyzeError!TypedValue {
        const structure = self.structures[structure_index];
        const declaration = self.findAstStructure(structure.name).?;
        if (declaration.is_protocol) return self.fail(call.name_position, "protocols cannot be constructed");
        if (!Visibility.typeVisible(self, structure_index, call.name_position)) {
            const message = try std.fmt.allocPrint(self.allocator, "type '{s}' is unavailable in this context", .{structure.name});
            return self.fail(call.name_position, message);
        }
        if (declaration.is_static) {
            return self.fail(call.name_position, if (declaration.is_class) "static classes cannot be constructed" else "static structures cannot be constructed");
        }
        if (declaration.constructors.len != 0) {
            return Constructors.analyzeCall(self, builder, structure_index, declaration, call);
        }
        if (declaration.drop != null and !self.ownerStorageVisible(structure_index, call.name_position)) {
            return self.fail(call.name_position, "owner structure aggregate initializer is private to its declaring file and direct module users");
        }
        if (call.arguments.len != 0) {
            const message = try std.fmt.allocPrint(self.allocator, "structure '{s}' uses named fields", .{structure.name});
            return self.fail(call.name_position, message);
        }
        for (call.named_arguments, 0..) |argument, index| {
            for (call.named_arguments[0..index]) |previous| {
                if (std.mem.eql(u8, argument.name, previous.name)) {
                    const message = try std.fmt.allocPrint(self.allocator, "field '{s}' is provided more than once", .{argument.name});
                    return self.fail(argument.position, message);
                }
            }
            var known = false;
            for (declaration.fields) |source_field| if (source_field.property == null and std.mem.eql(u8, source_field.name, argument.name)) {
                if (!Visibility.memberVisible(self, structure_index, source_field, argument.position)) {
                    const message = if (source_field.is_local)
                        try std.fmt.allocPrint(self.allocator, "field '{s}' is local to its source file", .{source_field.name})
                    else
                        try std.fmt.allocPrint(self.allocator, "field '{s}' is {s} and unavailable here", .{ source_field.name, Visibility.name(source_field) });
                    return self.fail(argument.position, message);
                }
                known = true;
                break;
            };
            if (!known) {
                const message = try std.fmt.allocPrint(
                    self.allocator,
                    "structure '{s}' has no field named '{s}'",
                    .{ structure.name, argument.name },
                );
                return self.fail(argument.position, message);
            }
        }

        var field_values: std.ArrayList(Ir.ValueId) = .empty;
        var field_transfers: std.ArrayList(bool) = .empty;
        var lexical_captures = false;
        var lexical_borrows: std.ArrayList(Model.LexicalBorrow) = .empty;
        var constructed_base: ?Model.TypedValue = null;
        if (structure.base) |base_index| {
            const base = try self.analyzeStructureInitializer(builder, .{
                .name = self.structures[base_index].name,
                .name_position = call.name_position,
                .arguments = &.{},
            }, base_index);
            constructed_base = base;
            for (self.structures[base_index].fields, 0..) |field, field_index| {
                const value = try self.newValue(builder, field.type);
                try self.emit(builder, .{ .field_load = .{ .result = value, .base = base.value, .field = field_index } });
                try field_values.append(self.allocator, value);
                try field_transfers.append(self.allocator, false);
            }
        }
        for (declaration.fields) |field| {
            var provided: ?*Ast.Expression = null;
            for (call.named_arguments) |argument| {
                if (std.mem.eql(u8, field.name, argument.name)) provided = argument.value;
            }
            var value = if (provided orelse field.default) |expression|
                try self.analyzeExpressionExpected(
                    builder,
                    expression,
                    Optionals.expectedContext(field.type, expression),
                )
            else missing: {
                if (declaration.is_class and !Visibility.memberVisible(self, structure_index, field, call.name_position)) {
                    const message = try std.fmt.allocPrint(self.allocator, "private field '{s}' requires a default or a constructor", .{field.name});
                    return self.fail(call.name_position, message);
                }
                break :missing try self.emitIntrinsic(builder, field.type, call.name_position);
            };
            if (value.type != field.type and self.canImplicitlyConvert(value.type, field.type)) {
                value = try self.coerce(builder, value, field.type, if (provided) |expression| expression.position else call.name_position);
            }
            if (value.type != field.type) {
                const message = try std.fmt.allocPrint(
                    self.allocator,
                    "field '{s}' of '{s}' expects '{s}', found '{s}'",
                    .{ field.name, structure.name, self.typeName(field.type), self.typeName(value.type) },
                );
                return self.fail(if (provided) |expression| expression.position else call.name_position, message);
            }
            try Borrowing.requireOwned(self, value, if (provided) |expression| expression.position else call.name_position, "stored");
            try field_values.append(self.allocator, value.value);
            try field_transfers.append(self.allocator, value.transferred);
            lexical_captures = lexical_captures or value.lexical_captures;
            try lexical_borrows.appendSlice(self.allocator, value.lexical_borrows);
        }
        for (self.structures[structure_index].fields, field_values.items, field_transfers.items) |field, field_value, transferred| {
            if (!Resources.requiresRetain(self, field.type)) continue;
            if (declaration.is_class) {
                try Resources.retainValueOwned(self, builder, field.type, field_value, .edge);
                if (transferred) try Resources.releaseTransferredRoot(self, builder, field.type, field_value);
            } else if (!transferred) {
                try Resources.retainValue(self, builder, field.type, field_value);
            }
        }
        const result_type = Types.Type.structure(structure_index);
        const result = try self.newValue(builder, result_type);
        try self.emit(builder, .{ .structure_init = .{
            .result = result,
            .structure = structure_index,
            .fields = try field_values.toOwnedSlice(self.allocator),
        } });
        if (declaration.is_class) {
            try Resources.retainValue(self, builder, result_type, result);
            if (constructed_base) |base|
                try Resources.releaseConstructedBase(self, builder, base.type, base.value);
        }
        return .{
            .type = result_type,
            .value = result,
            .transferred = Resources.ownsValue(self, result_type),
            .lexical_captures = lexical_captures,
            .lexical_borrows = try lexical_borrows.toOwnedSlice(self.allocator),
        };
    }

    pub fn emitIntrinsic(self: *Analyzer, builder: *FunctionBuilder, type_value: Types.Type, position: Source.Position) AnalyzeError!TypedValue {
        if (try Optionals.intrinsic(self, builder, type_value)) |value| return value;
        if (Enums.findByType(self, type_value)) |enum_index| {
            const enumeration = self.program.enums[enum_index];
            for (enumeration.variants) |variant| if (variant.associated_types.len == 0) {
                return Enums.analyzeValue(self, builder, variant.name, position, enum_index);
            };
            return self.fail(position, "an enum without a payload-free variant has no intrinsic value");
        }
        if (type_value.functionIndex() != null) {
            const result = try self.newValue(builder, type_value);
            try self.emit(builder, .{ .constant_int = .{ .result = result, .bits = 0 } });
            return .{ .type = type_value, .value = result };
        }
        if (type_value.structureIndex()) |structure_index| if (structure_index < self.structures.len) {
            if (self.structures[structure_index].collection) |collection| {
                if (collection.length == null and !collection.view) {
                    const result = try self.newValue(builder, type_value);
                    try self.emit(builder, .{ .list_init = .{ .result = result, .values = &.{} } });
                    return .{ .type = type_value, .value = result, .transferred = true };
                }
            }
        };
        return switch (type_value) {
            .int8, .int16, .int32, .int, .uint8, .uint16, .uint32, .uint => self.emitInteger(builder, 0, type_value),
            .bool => self.emitBool(builder, false),
            .float32 => self.emitFloat32(builder, 0.0),
            .float64 => self.emitFloat64(builder, 0.0),
            .str => self.emitString(builder, ""),
            else => if (type_value.structureIndex()) |structure_index|
                self.analyzeStructureInitializer(builder, .{
                    .name = self.structures[structure_index].name,
                    .name_position = position,
                    .arguments = &.{},
                }, structure_index)
            else
                self.fail(position, "this type has no intrinsic value"),
        };
    }

    pub fn analyzeCall(self: *Analyzer, builder: *FunctionBuilder, call: Ast.Expression.Call) AnalyzeError!?TypedValue {
        if (try Callbacks.call(self, builder, call)) |result| return Try.finishCall(self, builder, call, result.value);
        if (call.receiver == null and std.mem.eql(u8, call.name, "reflect")) return try Reflection.analyze(self, builder, call);
        if (call.receiver == null and std.mem.eql(u8, call.name, "map_error")) return Try.finishCall(self, builder, call, try MapError.analyze(self, builder, call));
        if (call.receiver == null and std.mem.eql(u8, call.name, "round_float")) return Try.finishCall(self, builder, call, try RoundedFloats.analyze(self, builder, call));
        if (try EmbeddedFiles.analyze(self, builder, call)) |value| {
            self.function_analysis_has_side_effects = true;
            return value;
        }
        if (call.receiver == null and std.mem.eql(u8, call.name, "C.call")) {
            return Try.finishCall(self, builder, call, try Interop.analyzeIntrinsic(self, builder, call));
        }
        if (try Interop.analyzeIntrinsic(self, builder, call)) |value| return Try.finishCall(self, builder, call, value);
        if (call.receiver) |receiver_expression| {
            if (Collections.isMutation(call.name) and Collections.receiverIsCollection(self, builder, receiver_expression)) {
                return try Collections.analyzeMutation(self, builder, call);
            }
            if (try Collections.analyzeCall(self, builder, call)) |value| return value;
            if (try GenericSyntax.qualifiedName(self.allocator, receiver_expression)) |receiver_name| {
                const nested_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ receiver_name, call.name });
                if (self.resolveStructureIndex(nested_name)) |structure_index| {
                    return try self.analyzeStructureInitializer(builder, call, structure_index);
                }
                if (StaticMembers.ownerIndex(self, receiver_name)) |structure_index| {
                    if (!Visibility.typeVisible(self, structure_index, call.name_position)) {
                        return self.fail(call.name_position, "nested type is unavailable in this context");
                    }
                    return Try.finishCall(self, builder, call, try StaticMembers.analyzeCall(self, builder, structure_index, call));
                }
                if (Enums.find(self, receiver_name)) |enum_index| {
                    return try Enums.analyzeInitializer(self, builder, call, enum_index);
                }
            }
            return Methods.analyzeCall(self, builder, call);
        }
        if (Enums.find(self, call.name) != null) {
            const message = try std.fmt.allocPrint(self.allocator, "enum '{s}' must be constructed through one of its variants", .{call.name});
            return self.fail(call.name_position, message);
        }
        if (self.resolveStructureIndex(call.name)) |structure_index| {
            return try self.analyzeStructureInitializer(builder, call, structure_index);
        }
        if (try Collections.analyzeQualifiedStaticCall(self, builder, call)) |handled| return handled.value;
        if (std.mem.endsWith(u8, call.name, ".count") and call.arguments.len == 0) {
            const receiver_name = call.name[0 .. call.name.len - ".count".len];
            if (Support.findBinding(builder.bindings.items, receiver_name)) |binding| {
                if (binding.type != .str) return self.fail(call.name_position, "count() expects 'str'");
                const value = if (binding.local) |local| load: {
                    const result = try self.newValue(builder, binding.type);
                    try self.emit(builder, .{ .local_load = .{ .result = result, .local = local } });
                    break :load result;
                } else binding.value.?;
                return try self.emitStringCount(builder, value);
            }
        }
        if (Interop.hasFunction(self, call.name)) return Try.finishCall(self, builder, call, try Interop.analyzeCall(self, builder, call));
        if (call.named_arguments.len != 0) return Try.finishCall(self, builder, call, try NamedCalls.analyzeFunction(self, builder, call));
        return Try.finishCall(self, builder, call, try self.analyzeFunctionCall(builder, call));
    }

    fn analyzeFunctionCall(self: *Analyzer, builder: *FunctionBuilder, call: Ast.Expression.Call) AnalyzeError!?TypedValue {
        var total_named: usize = 0;
        var named_count: usize = 0;
        var arity_count: usize = 0;
        for (self.program.functions) |function| {
            if (!std.mem.eql(u8, function.name, call.name)) continue;
            total_named += 1;
            if (!Support.functionVisible(self.packages, self.module_scope_roots, call, function)) continue;
            named_count += 1;
            if (Support.acceptsArity(function.parameters, call.arguments.len)) arity_count += 1;
        }
        if (total_named == 0) {
            const message = try std.fmt.allocPrint(self.allocator, "unknown function '{s}'", .{call.name});
            return self.fail(call.name_position, message);
        }
        if (named_count == 0) {
            var has_local = false;
            var has_internal = false;
            for (self.program.functions) |function| {
                if (!std.mem.eql(u8, function.name, call.name)) continue;
                has_local = has_local or function.is_local;
                has_internal = has_internal or function.is_internal;
            }
            const message = if (has_local)
                try std.fmt.allocPrint(self.allocator, "function '{s}' is local to its source file", .{call.name})
            else if (has_internal)
                try std.fmt.allocPrint(self.allocator, "function '{s}' is package-visible and unavailable outside its package", .{call.name})
            else
                try std.fmt.allocPrint(self.allocator, "function '{s}' is module-visible and unavailable outside its module", .{call.name});
            return self.fail(call.name_position, message);
        }
        if (arity_count == 0) {
            const message = if (named_count == 1) single: {
                const function = Support.findVisibleFunctionByName(self.packages, self.module_scope_roots, self.program, call).?;
                const required = Support.requiredParameterCount(function.parameters);
                break :single if (required == function.parameters.len)
                    try std.fmt.allocPrint(
                        self.allocator,
                        "function '{s}' expects {d} arguments, found {d}",
                        .{ call.name, function.parameters.len, call.arguments.len },
                    )
                else
                    try std.fmt.allocPrint(
                        self.allocator,
                        "function '{s}' expects between {d} and {d} arguments, found {d}",
                        .{ call.name, required, function.parameters.len, call.arguments.len },
                    );
            } else try std.fmt.allocPrint(
                self.allocator,
                "no overload of function '{s}' accepts {d} arguments",
                .{ call.name, call.arguments.len },
            );
            return self.fail(call.name_position, message);
        }

        var sole_candidate: ?Ir.FunctionId = null;
        if (arity_count == 1) {
            for (self.program.functions, 0..) |function, function_id| {
                if (std.mem.eql(u8, function.name, call.name) and Support.acceptsArity(function.parameters, call.arguments.len) and
                    Support.functionVisible(self.packages, self.module_scope_roots, call, function))
                {
                    sole_candidate = function_id;
                    break;
                }
            }
        }

        var arguments: std.ArrayList(TypedValue) = .empty;
        for (call.arguments, 0..) |argument, index| {
            const expected = if (sole_candidate) |candidate| expected: {
                const parameter_type = self.program.functions[candidate].parameters[index].type;
                break :expected Optionals.expectedContext(parameter_type, argument);
            } else null;
            try arguments.append(self.allocator, try self.analyzeExpressionExpected(builder, argument, expected));
        }

        var resolved: ?Ir.FunctionId = sole_candidate;
        var ambiguous = false;
        if (sole_candidate == null) {
            var viable: std.ArrayList(Ir.FunctionId) = .empty;
            for (self.program.functions, 0..) |function, function_id| {
                if (!std.mem.eql(u8, function.name, call.name) or !Support.acceptsArity(function.parameters, arguments.items.len)) continue;
                if (!Support.functionVisible(self.packages, self.module_scope_roots, call, function)) continue;
                var matches = true;
                for (function.parameters[0..arguments.items.len], arguments.items) |parameter, argument| {
                    if (conversionCost(self, argument.type, parameter.type) == null) {
                        matches = false;
                        break;
                    }
                }
                if (matches) try viable.append(self.allocator, function_id);
            }

            var nondominated: usize = 0;
            for (viable.items) |candidate_id| {
                var dominated = false;
                for (viable.items) |other_id| {
                    if (candidate_id == other_id) continue;
                    if (dominates(
                        self,
                        self.program.functions[other_id].parameters[0..arguments.items.len],
                        self.program.functions[candidate_id].parameters[0..arguments.items.len],
                        arguments.items,
                    )) {
                        dominated = true;
                        break;
                    }
                }
                if (!dominated) {
                    resolved = candidate_id;
                    nondominated += 1;
                }
            }
            ambiguous = nondominated > 1;
        }

        if (ambiguous) {
            const message = try std.fmt.allocPrint(self.allocator, "call to '{s}' is ambiguous", .{call.name});
            return self.fail(call.name_position, message);
        }

        const function_id = resolved orelse {
            if (arity_count == 1) {
                for (self.program.functions) |function| {
                    if (!std.mem.eql(u8, function.name, call.name) or !Support.acceptsArity(function.parameters, arguments.items.len)) continue;
                    if (!Support.functionVisible(self.packages, self.module_scope_roots, call, function)) continue;
                    for (function.parameters[0..arguments.items.len], arguments.items, 0..) |parameter, argument, index| {
                        if (parameter.type == argument.type) continue;
                        const message = try std.fmt.allocPrint(
                            self.allocator,
                            "argument {d} of '{s}' expects '{s}', found '{s}'",
                            .{ index + 1, call.name, self.typeName(parameter.type), self.typeName(argument.type) },
                        );
                        return self.fail(call.arguments[index].position, message);
                    }
                }
            }
            const message = try std.fmt.allocPrint(
                self.allocator,
                "no overload of function '{s}' matches the argument types",
                .{call.name},
            );
            return self.fail(call.name_position, message);
        };
        const function = self.program.functions[function_id];
        try Borrowing.validateReadArguments(self, function.parameters, call.arguments);
        var argument_ids: std.ArrayList(Ir.ValueId) = .empty;
        var read_temporaries: std.ArrayList(TypedValue) = .empty;
        const MutableArgument = struct { source: *const Ast.Expression, prepared: MutableReferences.Prepared };
        var mutable_arguments: std.ArrayList(MutableArgument) = .empty;
        for (arguments.items, function.parameters[0..arguments.items.len], 0..) |argument, parameter, index| {
            if (!self.canImplicitlyConvert(argument.type, parameter.type)) {
                const message = try std.fmt.allocPrint(
                    self.allocator,
                    "argument {d} of '{s}' expects '{s}', found '{s}'",
                    .{ index + 1, call.name, self.typeName(parameter.type), self.typeName(argument.type) },
                );
                return self.fail(call.arguments[index].position, message);
            }
            if (parameter.mode == .mutable) {
                if (Collections.isViewType(self.structures, parameter.type)) {
                    if (argument.borrowed_mode != .mutable) return self.fail(call.arguments[index].position, "mutable view parameter requires an '&T[..]' argument");
                    try argument_ids.append(self.allocator, argument.value);
                    continue;
                }
                var reused: ?Ir.ValueId = null;
                for (mutable_arguments.items) |previous| if (MutableReferences.samePlace(previous.source, call.arguments[index])) {
                    reused = previous.prepared.reference;
                    break;
                };
                if (reused) |reference| {
                    try argument_ids.append(self.allocator, reference);
                } else {
                    const prepared = try MutableReferences.prepare(self, builder, call.arguments[index], parameter.type);
                    try mutable_arguments.append(self.allocator, .{ .source = call.arguments[index], .prepared = prepared });
                    try argument_ids.append(self.allocator, prepared.reference);
                }
                continue;
            }
            if (parameter.mode != .read) try Borrowing.requireOwned(self, argument, call.arguments[index].position, "passed by value");
            const converted = try self.coerce(builder, argument, parameter.type, call.name_position);
            if (parameter.mode == .value and Resources.requiresRetain(self, parameter.type) and !converted.transferred) {
                try Resources.retainValue(self, builder, parameter.type, converted.value);
            }
            if (parameter.mode == .read and converted.transferred and Resources.ownsValue(self, converted.type)) {
                try read_temporaries.append(self.allocator, converted);
            }
            try argument_ids.append(self.allocator, converted.value);
        }
        for (function.parameters[arguments.items.len..]) |parameter| {
            const value = try self.analyzeParameterDefault(builder, parameter);
            if (parameter.mode == .read and value.transferred and Resources.ownsValue(self, value.type)) {
                try read_temporaries.append(self.allocator, value);
            }
            try argument_ids.append(self.allocator, value.value);
        }
        const result_type = Collections.loweredBorrowType(self.structures, function.return_mode, function.return_type);
        const result: ?Ir.ValueId = if (function.return_type == .void)
            null
        else result: {
            if (!function.return_type.hasRuntimeValue()) {
                const message = try std.fmt.allocPrint(
                    self.allocator,
                    "values of type '{s}' are not executable yet",
                    .{self.typeName(function.return_type)},
                );
                return self.fail(call.name_position, message);
            }
            break :result try self.newValue(builder, result_type);
        };
        try self.emit(builder, .{ .call = .{
            .result = result,
            .function = function_id,
            .arguments = try argument_ids.toOwnedSlice(self.allocator),
        } });
        for (mutable_arguments.items) |argument| try MutableReferences.writeBack(self, builder, argument.prepared);
        try Resources.emitReadTemporaryDrops(self, builder, read_temporaries.items);
        if (result == null) return null;
        if (function.return_mode == .value) return .{
            .type = function.return_type,
            .value = result.?,
            .transferred = Resources.ownsValue(self, function.return_type),
        };
        const provenance = function.return_provenance.?;
        var parameter_index: ?usize = null;
        for (function.parameters, 0..) |parameter, index| if (std.mem.eql(u8, parameter.name, provenance)) {
            parameter_index = index;
            break;
        };
        const source = arguments.items[parameter_index.?];
        const root = source.borrowed_root orelse Borrowing.rootName(call.arguments[parameter_index.?]) orelse
            return self.fail(call.name_position, "borrowed return cannot originate from a temporary");
        if (function.return_mode == .read) return .{
            .type = function.return_type,
            .value = result.?,
            .borrowed_root = root,
            .borrowed_mode = .read,
        };
        if (Collections.isViewType(self.structures, function.return_type)) return .{
            .type = function.return_type,
            .value = result.?,
            .borrowed_root = root,
            .borrowed_mode = .mutable,
        };
        const loaded = try self.newValue(builder, function.return_type);
        try self.emit(builder, .{ .reference_load = .{ .result = loaded, .reference = result.? } });
        return .{
            .type = function.return_type,
            .value = loaded,
            .borrowed_root = root,
            .borrowed_mode = .mutable,
            .reference = result.?,
        };
    }

    fn emitInteger(self: *Analyzer, builder: *FunctionBuilder, bits: u64, type_value: Types.Type) AnalyzeError!TypedValue {
        const result = try self.newValue(builder, type_value);
        try self.emit(builder, .{ .constant_int = .{ .result = result, .bits = Numeric.normalize(bits, type_value) } });
        return .{ .type = type_value, .value = result };
    }

    fn emitIntegerLiteral(
        self: *Analyzer,
        builder: *FunctionBuilder,
        lexeme: []const u8,
        negative: bool,
        target: Types.Type,
        position: Source.Position,
    ) AnalyzeError!TypedValue {
        const magnitude = try Support.parseIntegerMagnitude(self, lexeme, position);
        if (!Numeric.fitsMagnitude(magnitude, negative, target)) {
            const message = try std.fmt.allocPrint(self.allocator, "integer literal is outside the range of '{s}'", .{target.name()});
            return self.fail(position, message);
        }
        return self.emitInteger(builder, Numeric.fromMagnitude(magnitude, negative, target).bits, target);
    }

    fn emitFloatingLiteral(
        self: *Analyzer,
        builder: *FunctionBuilder,
        lexeme: []const u8,
        target: Types.Type,
        position: Source.Position,
    ) AnalyzeError!TypedValue {
        const normalized = try Support.removeSeparators(self.allocator, lexeme);
        return switch (target) {
            .float32 => self.emitFloat32(builder, std.fmt.parseFloat(f32, normalized) catch
                return self.fail(position, "floating literal is outside the range of 'float'")),
            .float64 => self.emitFloat64(builder, std.fmt.parseFloat(f64, normalized) catch
                return self.fail(position, "floating literal is outside the range of 'float64'")),
            else => unreachable,
        };
    }

    fn emitFloat32(self: *Analyzer, builder: *FunctionBuilder, value: f32) AnalyzeError!TypedValue {
        const result = try self.newValue(builder, .float32);
        try self.emit(builder, .{ .constant_float32 = .{ .result = result, .bits = @bitCast(value) } });
        return .{ .type = .float32, .value = result };
    }

    fn emitFloat64(self: *Analyzer, builder: *FunctionBuilder, value: f64) AnalyzeError!TypedValue {
        const result = try self.newValue(builder, .float64);
        try self.emit(builder, .{ .constant_float64 = .{ .result = result, .bits = @bitCast(value) } });
        return .{ .type = .float64, .value = result };
    }

    fn emitBool(self: *Analyzer, builder: *FunctionBuilder, value: bool) AnalyzeError!TypedValue {
        const result = try self.newValue(builder, .bool);
        try self.emit(builder, .{ .constant_bool = .{ .result = result, .value = value } });
        return .{ .type = .bool, .value = result };
    }

    pub fn emitString(self: *Analyzer, builder: *FunctionBuilder, value: []const u8) AnalyzeError!TypedValue {
        const result = try self.newValue(builder, .str);
        try self.emit(builder, .{ .constant_str = .{ .result = result, .value = value } });
        return .{ .type = .str, .value = result };
    }

    fn analyzePrint(self: *Analyzer, builder: *FunctionBuilder, statement: Ast.PrintStatement) AnalyzeError!void {
        const values = try self.allocator.alloc(TypedValue, statement.values.len);
        for (statement.values, 0..) |expression, index| {
            const value = try self.analyzeExpression(builder, expression);
            if (value.type != .str and !value.type.isNumeric() and value.type != .bool) {
                return self.fail(expression.position, "print expects 'str', a numeric value, or 'bool'");
            }
            values[index] = value;
        }
        for (values, 0..) |value, index| {
            try self.emit(builder, .{ .print = .{ .value = value.value, .newline = index + 1 == values.len } });
            if (value.transferred and Resources.needsDrop(self, value.type)) {
                try Resources.emitDrop(self, builder, value.type, value.value);
            }
        }
    }

    fn analyzeInterpolatedString(
        self: *Analyzer,
        builder: *FunctionBuilder,
        interpolated: Ast.Expression.InterpolatedString,
    ) AnalyzeError!TypedValue {
        var result = try self.emitString(builder, "");
        for (interpolated.parts) |part| {
            const text: TypedValue = switch (part) {
                .text => |value| try self.emitString(builder, value),
                .expression => |expression| value: {
                    const value = try self.analyzeExpression(builder, expression);
                    if (value.type != .str and !value.type.isNumeric() and value.type != .bool) {
                        return self.fail(expression.position, "string interpolation expects 'str', a numeric value, or 'bool'");
                    }
                    if (value.type == .str) break :value value;
                    const formatted = try self.newValue(builder, .str);
                    try self.emit(builder, .{ .format_value = .{ .result = formatted, .operand = value.value } });
                    break :value .{ .type = .str, .value = formatted, .transferred = true };
                },
            };
            const combined = try self.newValue(builder, .str);
            try self.emit(builder, .{ .string_concat = .{
                .result = combined,
                .left = result.value,
                .right = text.value,
            } });
            if (result.transferred) try Resources.emitDrop(self, builder, result.type, result.value);
            if (text.transferred) try Resources.emitDrop(self, builder, text.type, text.value);
            result = .{ .type = .str, .value = combined, .transferred = true };
        }
        return result;
    }

    fn analyzeAssert(self: *Analyzer, builder: *FunctionBuilder, statement: Ast.AssertStatement) AnalyzeError!void {
        const condition = try self.analyzeExpression(builder, statement.condition);
        const message = try self.analyzeExpression(builder, statement.message);
        if (condition.type != .bool) return self.fail(statement.condition.position, "assert condition expects 'bool'");
        if (message.type != .str) return self.fail(statement.message.position, "assert message expects 'str'");
        try self.emit(builder, .{ .assert = .{
            .condition = condition.value,
            .message = message.value,
            .position = statement.position,
        } });
        if (message.transferred) try Resources.emitDrop(self, builder, message.type, message.value);
    }

    fn analyzePanic(self: *Analyzer, builder: *FunctionBuilder, statement: Ast.EffectStatement) AnalyzeError!void {
        const message = try self.analyzeExpression(builder, statement.value);
        if (message.type != .str) return self.fail(statement.value.position, "panic message expects 'str'");
        self.terminate(builder, .{ .panic = .{ .message = message.value, .position = statement.position } });
    }

    fn analyzeStringCount(self: *Analyzer, builder: *FunctionBuilder, operand: *const Ast.Expression) AnalyzeError!TypedValue {
        const value = try self.analyzeExpression(builder, operand);
        if (value.type != .str) return self.fail(operand.position, "count() expects 'str'");
        const result = try self.emitStringCount(builder, value.value);
        if (value.transferred) try Resources.emitDrop(self, builder, value.type, value.value);
        return result;
    }

    pub fn emitStringCount(self: *Analyzer, builder: *FunctionBuilder, operand: Ir.ValueId) AnalyzeError!TypedValue {
        const result = try self.newValue(builder, .int);
        try self.emit(builder, .{ .string_count = .{ .result = result, .operand = operand } });
        return .{ .type = .int, .value = result };
    }

    pub fn emit(self: *Analyzer, builder: *FunctionBuilder, instruction: Ir.Instruction) Allocator.Error!void {
        try builder.blocks.items[builder.current_block].instructions.append(self.allocator, instruction);
        try builder.blocks.items[builder.current_block].instruction_positions.append(self.allocator, builder.current_position);
    }

    pub fn terminate(_: *Analyzer, builder: *FunctionBuilder, terminator: Ir.Terminator) void {
        std.debug.assert(builder.blocks.items[builder.current_block].terminator == null);
        builder.blocks.items[builder.current_block].terminator = terminator;
        builder.blocks.items[builder.current_block].terminator_position = builder.current_position;
    }

    pub fn newBlock(self: *Analyzer, builder: *FunctionBuilder) Allocator.Error!Ir.BlockId {
        const block = builder.blocks.items.len;
        try builder.blocks.append(self.allocator, .{});
        return block;
    }

    fn analyzeConversion(
        self: *Analyzer,
        builder: *FunctionBuilder,
        conversion: Ast.Expression.Conversion,
    ) AnalyzeError!TypedValue {
        const operand = try self.analyzeExpression(builder, conversion.operand);
        if (conversion.protocol_witness) {
            const concrete = conversion.target.structureIndex() orelse return error.InvalidSource;
            const value = try ProtocolValues.emitExtract(self, builder, operand.value, concrete);
            var extracted = operand;
            extracted.type = conversion.target;
            extracted.value = value;
            return extracted;
        }
        if (!operand.type.isNumeric() or !conversion.target.isNumeric()) {
            return self.fail(conversion.operator_position, "'as' requires numeric source and target types");
        }
        return self.emitConversion(builder, operand, conversion.target, conversion.operator_position, true);
    }

    pub fn coerce(
        self: *Analyzer,
        builder: *FunctionBuilder,
        value: TypedValue,
        target: Types.Type,
        position: Source.Position,
    ) AnalyzeError!TypedValue {
        return Conversions.coerce(self, builder, value, target, position);
    }

    pub fn canImplicitlyConvert(self: *Analyzer, source: Types.Type, target: Types.Type) bool {
        return Conversions.canImplicitlyConvert(self, source, target);
    }

    fn emitConversion(
        self: *Analyzer,
        builder: *FunctionBuilder,
        value: TypedValue,
        target: Types.Type,
        position: Source.Position,
        checked: bool,
    ) AnalyzeError!TypedValue {
        return Conversions.emitNumeric(self, builder, value, target, position, checked);
    }

    pub fn newValue(self: *Analyzer, builder: *FunctionBuilder, type_value: Types.Type) Allocator.Error!Ir.ValueId {
        const result = builder.value_types.items.len;
        try builder.value_types.append(self.allocator, type_value);
        return result;
    }

    pub fn fail(self: *Analyzer, position: Source.Position, message: []const u8) Source.Error {
        self.diagnostic = .{ .position = position, .message = message };
        return error.InvalidSource;
    }
};

pub fn functionMentionsName(program: Ast.Program, function: Ast.Function, name: []const u8) bool {
    for (function.parameters) |parameter| if (std.mem.eql(u8, parameter.name, name)) return false;
    return statementsMentionFreeName(program, function.statements, name, false);
}

fn statementsMentionName(program: Ast.Program, statements: []const Ast.Statement, name: []const u8) bool {
    return statementsMentionFreeName(program, statements, name, false);
}

fn statementsMentionFreeName(
    program: Ast.Program,
    statements: []const Ast.Statement,
    name: []const u8,
    initially_shadowed: bool,
) bool {
    var shadowed = initially_shadowed;
    for (statements) |statement| switch (statement) {
        .variable_declaration => |declaration| {
            if (!shadowed) if (declaration.initializer) |value| if (expressionMentionsName(program, value, name)) return true;
            if (std.mem.eql(u8, declaration.name, name)) shadowed = true;
            for (declaration.destructuring) |binding| if (std.mem.eql(u8, binding.name, name)) {
                shadowed = true;
                break;
            };
        },
        .assignment_statement => |assignment| {
            if (!shadowed) {
                if (std.mem.eql(u8, assignment.target.name, name)) return true;
                for (assignment.target.indices) |index| if (expressionMentionsName(program, index.value, name)) return true;
                if (assignment.value) |value| if (expressionMentionsName(program, value, name)) return true;
            }
        },
        .return_statement => |return_value| if (return_value.value) |value| {
            if (!shadowed and expressionMentionsName(program, value, name)) return true;
        },
        .yield_statement => |yield_value| if (yield_value.value) |value| {
            if (!shadowed and expressionMentionsName(program, value, name)) return true;
        },
        .expression_statement => |expression| if (!shadowed and expressionMentionsName(program, expression, name)) return true,
        .print_statement => |print_value| for (print_value.values) |value| {
            if (!shadowed and expressionMentionsName(program, value, name)) return true;
        },
        .assert_statement => |assertion| {
            if (!shadowed and (expressionMentionsName(program, assertion.condition, name) or expressionMentionsName(program, assertion.message, name))) return true;
        },
        .panic_statement => |panic_value| if (!shadowed and expressionMentionsName(program, panic_value.value, name)) return true,
        .if_statement => |conditional| {
            for (conditional.branches) |branch| {
                if (!shadowed and expressionMentionsName(program, branch.condition.source(), name)) return true;
                const branch_shadowed = shadowed or switch (branch.condition) {
                    .binding => |binding| std.mem.eql(u8, binding.name, name),
                    .expression => false,
                };
                if (statementsMentionFreeName(program, branch.statements, name, branch_shadowed)) return true;
            }
            if (conditional.else_statements) |alternative| if (statementsMentionFreeName(program, alternative, name, shadowed)) return true;
        },
        .while_statement => |loop| {
            if (!shadowed and expressionMentionsName(program, loop.condition.source(), name)) return true;
            const body_shadowed = shadowed or switch (loop.condition) {
                .binding => |binding| std.mem.eql(u8, binding.name, name),
                .expression => false,
            };
            if (statementsMentionFreeName(program, loop.statements, name, body_shadowed)) return true;
        },
        .for_statement => |loop| {
            if (!shadowed) switch (loop.source) {
                .collection => |collection| if (expressionMentionsName(program, collection, name)) return true,
                .range => |range| if (expressionMentionsName(program, range.start, name) or expressionMentionsName(program, range.end, name)) return true,
            };
            var body_shadowed = shadowed or std.mem.eql(u8, loop.name, name);
            if (loop.index_name) |index_name| body_shadowed = body_shadowed or std.mem.eql(u8, index_name, name);
            for (loop.bindings) |binding| if (std.mem.eql(u8, binding.name, name)) {
                body_shadowed = true;
                break;
            };
            if (statementsMentionFreeName(program, loop.statements, name, body_shadowed)) return true;
        },
        .mutex_statement => |mutex| if (statementsMentionFreeName(program, mutex.statements, name, shadowed)) return true,
        .break_statement, .continue_statement => {},
    };
    return false;
}

fn expressionMentionsName(program: Ast.Program, expression: *const Ast.Expression, name: []const u8) bool {
    return switch (expression.value) {
        .identifier => |identifier| mention: {
            if (std.mem.eql(u8, identifier, name)) break :mention true;
            for (program.functions) |nested| {
                if (nested.is_anonymous and anonymousNameMatches(nested.name, identifier)) {
                    break :mention functionMentionsName(program, nested, name);
                }
            }
            break :mention false;
        },
        .generic_reference => |reference| std.mem.eql(u8, reference.name, name),
        .call => |call| mentions: {
            if (call.receiver) |receiver| if (expressionMentionsName(program, receiver, name)) break :mentions true;
            if (std.mem.eql(u8, call.name, name)) break :mentions true;
            for (call.arguments) |argument| if (expressionMentionsName(program, argument, name)) break :mentions true;
            for (call.named_arguments) |argument| if (expressionMentionsName(program, argument.value, name)) break :mentions true;
            break :mentions false;
        },
        .cascade => |cascade| mentions: {
            if (expressionMentionsName(program, cascade.receiver, name)) break :mentions true;
            for (cascade.operations) |operation| switch (operation) {
                .method_call => |call| {
                    for (call.arguments) |argument| if (expressionMentionsName(program, argument, name)) break :mentions true;
                    for (call.named_arguments) |argument| if (expressionMentionsName(program, argument.value, name)) break :mentions true;
                },
                .field_assignment => |assignment| if (expressionMentionsName(program, assignment.value, name)) break :mentions true,
            };
            break :mentions false;
        },
        .field_access => |access| expressionMentionsName(program, access.base, name),
        .unary => |unary| expressionMentionsName(program, unary.operand, name) or
            (if (unary.try_alternative) |alternative| if (alternative.message) |message| expressionMentionsName(program, message, name) else if (alternative.statements) |statements| statementsMentionName(program, statements, name) else false else false),
        .binary => |binary| expressionMentionsName(program, binary.left, name) or expressionMentionsName(program, binary.right, name),
        .conversion => |conversion| expressionMentionsName(program, conversion.operand, name),
        .string_count => |value| expressionMentionsName(program, value, name),
        .sequence_literal => |sequence| mentions: {
            for (sequence.values) |value| if (expressionMentionsName(program, value, name)) break :mentions true;
            break :mentions false;
        },
        .tuple_literal => |tuple| mentions: {
            for (tuple.elements) |element| if (expressionMentionsName(program, element.value, name)) break :mentions true;
            break :mentions false;
        },
        .index_access => |access| expressionMentionsName(program, access.base, name) or expressionMentionsName(program, access.index, name),
        .slice_access => |access| expressionMentionsName(program, access.base, name) or expressionMentionsName(program, access.start, name) or expressionMentionsName(program, access.end, name),
        .interpolated_string => |interpolation| mentions: {
            for (interpolation.parts) |part| switch (part) {
                .expression => |value| if (expressionMentionsName(program, value, name)) break :mentions true,
                .text => {},
            };
            break :mentions false;
        },
        .match_expression => |match_value| mentions: {
            if (match_value.subject) |subject| if (expressionMentionsName(program, subject, name)) break :mentions true;
            for (match_value.branches) |branch| {
                if (branch.condition) |condition| if (expressionMentionsName(program, condition, name)) break :mentions true;
                if (branch.guard) |guard| if (expressionMentionsName(program, guard, name)) break :mentions true;
                if (branch.value) |value| if (expressionMentionsName(program, value, name)) break :mentions true;
                if (branch.statements) |statements| if (statementsMentionName(program, statements, name)) break :mentions true;
            }
            break :mentions false;
        },
        .integer, .floating, .boolean, .null_value, .string => false,
    };
}

fn anonymousNameMatches(candidate: []const u8, requested: []const u8) bool {
    if (std.mem.eql(u8, candidate, requested)) return true;
    if (!std.mem.endsWith(u8, candidate, requested) or candidate.len == requested.len) return false;
    return candidate[candidate.len - requested.len - 1] == '.';
}

fn conversionCost(self: *Analyzer, source: Types.Type, target: Types.Type) ?u8 {
    return Conversions.cost(self, source, target);
}

fn dominates(self: *Analyzer, better: []const Ast.Parameter, worse: []const Ast.Parameter, arguments: []const TypedValue) bool {
    var strictly_better = false;
    for (better, worse, arguments) |better_parameter, worse_parameter, argument| {
        const better_cost = conversionCost(self, argument.type, better_parameter.type) orelse return false;
        const worse_cost = conversionCost(self, argument.type, worse_parameter.type) orelse return false;
        if (better_cost > worse_cost) return false;
        if (better_cost < worse_cost) strictly_better = true;
    }
    return strictly_better;
}
