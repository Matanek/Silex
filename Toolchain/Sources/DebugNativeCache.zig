const std = @import("std");
const CacheBinary = @import("CacheBinary.zig");
const CompilationCache = @import("CompilationCache.zig");
const Machine = @import("Arm64/Machine.zig");
const Target = @import("Target.zig").Target;

const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const Digest = [Blake3.digest_length]u8;
const kind = "debug-prepared-machine-v1";
const max_payload_bytes = 64 * 1024 * 1024;

pub const Options = struct {
    io: std.Io,
    source_path: []const u8,
};

const Entry = struct {
    input: Digest,
    prepared: []const u8,
};

pub const Session = struct {
    allocator: Allocator,
    options: Options,
    key: Digest,
    entries: []Entry,
    previous: std.AutoHashMapUnmanaged(Digest, []const u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,

    pub fn open(allocator: Allocator, options: Options, program: Machine.Program, target: Target) !Session {
        // ARM64 allocation can recognize and place floating-point external
        // calls differently depending on the current symbol and signature.
        const context = try CacheBinary.encode(allocator, .{
            .source_path = options.source_path,
            .target = target.name(),
            .externals = program.external_functions,
        });
        const key = CompilationCache.artifactKey(kind, &.{context});
        var session: Session = .{
            .allocator = allocator,
            .options = options,
            .key = key,
            .entries = try allocator.alloc(Entry, program.functions.len),
        };
        const artifact = CompilationCache.load(allocator, options.io, key, kind) orelse return session;
        if (artifact.len < Blake3.digest_length or artifact.len > max_payload_bytes) return session;
        const encoded_entries = artifact[Blake3.digest_length..];
        const checksum = digest(encoded_entries);
        if (!std.mem.eql(u8, artifact[0..Blake3.digest_length], &checksum)) return session;
        const previous = CacheBinary.decode([]const Entry, allocator, encoded_entries) catch return session;
        try session.previous.ensureTotalCapacity(allocator, @intCast(previous.len));
        for (previous) |entry| session.previous.putAssumeCapacity(entry.input, entry.prepared);
        return session;
    }

    pub fn reuse(self: *Session, allocator: Allocator, index: usize, function: Machine.Function) !?Machine.Function {
        self.scratch.clearRetainingCapacity();
        // Positions, frame layout, and references to program tables are part
        // of the serialized input. A hit needs no index or debug relocation.
        try CacheBinary.append(self.allocator, &self.scratch, function);
        const key = digest(self.scratch.items);
        self.entries[index] = .{ .input = key, .prepared = &.{} };
        const bytes = self.previous.get(key) orelse return null;
        const prepared = CacheBinary.decode(Machine.Function, allocator, bytes) catch return null;
        self.entries[index].prepared = bytes;
        return prepared;
    }

    pub fn publish(self: *Session, functions: []const Machine.Function) void {
        var size: usize = Blake3.digest_length + @sizeOf(u32);
        for (self.entries, functions) |*entry, function| {
            if (entry.prepared.len == 0) entry.prepared = CacheBinary.encode(self.allocator, function) catch return;
            size += entry.input.len + @sizeOf(u32) + entry.prepared.len;
            if (size > max_payload_bytes) return;
        }
        var artifact = std.ArrayList(u8).initCapacity(self.allocator, size) catch return;
        artifact.appendNTimesAssumeCapacity(0, Blake3.digest_length);
        CacheBinary.append(self.allocator, &artifact, self.entries) catch return;
        const checksum = digest(artifact.items[Blake3.digest_length..]);
        @memcpy(artifact.items[0..Blake3.digest_length], &checksum);
        CompilationCache.store(self.allocator, self.options.io, self.key, kind, artifact.items);
    }
};

fn digest(bytes: []const u8) Digest {
    var value: Digest = undefined;
    Blake3.hash(bytes, &value, .{});
    return value;
}
