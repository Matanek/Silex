const std = @import("std");
const Ast = @import("../Ast.zig");
const CompilationCache = @import("../CompilationCache.zig");
const Modules = @import("../Modules.zig");
const Source = @import("../Source.zig");
const StaticMembers = @import("../Semantic/StaticMembers.zig");

const Blake3 = std.crypto.hash.Blake3;
pub const Digest = [Blake3.digest_length]u8;

/// Discovery covers the complete ordered graph and index. No syntax tree
/// or project body exclusions apply at this level.
pub fn discovery(graph: @import("../Packages.zig").Graph, index: Modules.Index) Digest {
    var fingerprint: Fingerprint = .{ .providers = &.{} };
    fingerprint.add(graph);
    fingerprint.add(index);
    var digest: Digest = undefined;
    fingerprint.hash.final(&digest);
    return digest;
}

pub fn compute(compiler: anytype, program: Ast.Program) Digest {
    var fingerprint: Fingerprint = .{ .providers = compiler.index.providers };
    // Keep the composed graph, including layouts, defaults, witnesses and
    // specializations. A runtime body can introduce a new specialization, so
    // this fingerprint must be computed after specialization.
    fingerprint.add(compiler.target);
    fingerprint.add(compiler.include_tests);
    fingerprint.add(compiler.packages);
    fingerprint.add(compiler.index.providers);
    fingerprint.add(compiler.module_scope_roots);
    fingerprint.add(compiler.shadercross_path);

    var declarations = program;
    declarations.functions = &.{};
    fingerprint.add(declarations);
    fingerprint.add(program.functions.len);
    for (program.functions) |function| {
        var declaration = function;
        if (function.owner == 0 and fingerprint.isProjectFile(function.position.file) and
            !function.is_anonymous and function.specialization_file == null and
            function.type_parameters.len == 0 and function.protocol_body == null and
            function.intrinsic == null and !StaticMembers.hasConstantFunctionSignature(function))
        {
            // These bodies are lowered on every build. Their signatures still
            // participate in lookup, and their synthesized declarations remain
            // part of the fingerprint.
            declaration.statements = &.{};
        }
        fingerprint.add(declaration);
    }
    var digest: Digest = undefined;
    fingerprint.hash.final(&digest);
    return CompilationCache.artifactKey("semantic-package-input", &.{&digest});
}

const Fingerprint = struct {
    hash: Blake3 = Blake3.init(.{}),
    providers: []const Modules.Provider,

    fn isProjectFile(self: *const Fingerprint, file: usize) bool {
        return file < self.providers.len and self.providers[file].owner == 0;
    }

    fn add(self: *Fingerprint, value: anytype) void {
        const T = @TypeOf(value);
        if (T == Source.Position) {
            self.add(value.file);
            // Moving a declaration within a project file affects diagnostic
            // locations, which the cache checks against that file's contents.
            if (!self.isProjectFile(value.file)) {
                self.add(value.offset);
                self.add(value.line);
                self.add(value.column);
            }
            return;
        }
        switch (@typeInfo(T)) {
            .void => {},
            .bool => self.add(@as(u8, @intFromBool(value))),
            .int, .float => self.hash.update(std.mem.asBytes(&value)),
            .@"enum" => self.add(@intFromEnum(value)),
            .optional => {
                self.add(value != null);
                if (value) |payload| self.add(payload);
            },
            .pointer => |info| switch (info.size) {
                .one => self.add(value.*),
                .slice => {
                    self.add(value.len);
                    if (info.child == u8) {
                        self.hash.update(value);
                    } else {
                        for (value) |item| self.add(item);
                    }
                },
                else => @compileError("unsupported semantic cache fingerprint pointer"),
            },
            .@"struct" => |info| inline for (info.fields) |field| {
                self.add(@field(value, field.name));
            },
            .@"union" => |info| {
                const tag = std.meta.activeTag(value);
                self.add(tag);
                inline for (info.fields) |field| {
                    if (tag == @field(@TypeOf(tag), field.name)) {
                        self.add(@field(value, field.name));
                        break;
                    }
                }
            },
            else => @compileError("unsupported semantic cache fingerprint type: " ++ @typeName(T)),
        }
    }
};
