const std = @import("std");
const CacheBinary = @import("CacheBinary.zig");
const CompilationCache = @import("CompilationCache.zig");
const Machine = @import("Arm64/Machine.zig");
const Ir = @import("Ir.zig");
const Target = @import("Target.zig").Target;

const Allocator = std.mem.Allocator;
pub const Blake3 = std.crypto.hash.Blake3;
pub const Digest = [Blake3.digest_length]u8;
const kind = "debug-prepared-machine-v2";
const max_payload_bytes = 64 * 1024 * 1024;

pub const Options = struct {
    io: std.Io,
    source_path: []const u8,
};

const Entry = struct {
    input: Digest,
    machine_input: Digest,
    prepared: []const u8,
};

pub const Session = struct {
    allocator: Allocator,
    options: Options,
    key: Digest,
    context: Digest,
    abi: Digest,
    entries: []Entry,
    previous: std.AutoHashMapUnmanaged(Digest, Entry) = .empty,
    lowered: std.AutoHashMapUnmanaged(Digest, []const u8) = .empty,
    scratch: std.ArrayList(u8) = .empty,

    pub fn open(
        allocator: Allocator,
        options: Options,
        target: Target,
        function_count: usize,
        externals: []const Machine.ExternalFunction,
        dependencies: anytype,
    ) !Session {
        const entry_key = try CacheBinary.encode(allocator, .{
            .source_path = options.source_path,
            .target = target.name(),
        });
        const key = CompilationCache.artifactKey(kind, &.{entry_key});
        const context = digest(try CacheBinary.encode(allocator, dependencies));
        const abi = digest(try CacheBinary.encode(allocator, externals));
        var session: Session = .{
            .allocator = allocator,
            .options = options,
            .key = key,
            .context = context,
            .abi = abi,
            .entries = try allocator.alloc(Entry, function_count),
        };
        const artifact = CompilationCache.load(allocator, options.io, key, kind) orelse return session;
        const header_size = Blake3.digest_length * 3;
        if (artifact.len < header_size or artifact.len > max_payload_bytes) return session;
        if (!std.mem.eql(u8, artifact[Blake3.digest_length * 2 .. header_size], &abi)) return session;
        const encoded_entries = artifact[Blake3.digest_length..];
        const checksum = digest(encoded_entries);
        if (!std.mem.eql(u8, artifact[0..Blake3.digest_length], &checksum)) return session;
        const previous = CacheBinary.decode([]const Entry, allocator, artifact[header_size..]) catch return session;
        if (std.mem.eql(u8, artifact[Blake3.digest_length .. Blake3.digest_length * 2], &context)) {
            try session.previous.ensureTotalCapacity(allocator, @intCast(previous.len));
            for (previous) |entry| session.previous.putAssumeCapacity(entry.input, entry);
        }
        try session.lowered.ensureTotalCapacity(allocator, @intCast(previous.len));
        for (previous) |entry| session.lowered.putAssumeCapacity(entry.machine_input, entry.prepared);
        return session;
    }

    pub fn reuse(self: *Session, allocator: Allocator, index: usize, function: Ir.Function, string_indices: Digest) !?Machine.Function {
        self.scratch.clearRetainingCapacity();
        try self.scratch.appendSlice(self.allocator, &string_indices);
        try CacheBinary.append(self.allocator, &self.scratch, function);
        const key = digest(self.scratch.items);
        self.entries[index] = .{ .input = key, .machine_input = undefined, .prepared = &.{} };
        const entry = self.previous.get(key) orelse return null;
        const prepared = CacheBinary.decode(Machine.Function, allocator, entry.prepared) catch return null;
        self.entries[index] = entry;
        return prepared;
    }

    pub fn reuseLowered(self: *Session, allocator: Allocator, index: usize, function: Machine.Function) !?Machine.Function {
        self.scratch.clearRetainingCapacity();
        try CacheBinary.append(self.allocator, &self.scratch, function);
        const key = digest(self.scratch.items);
        self.entries[index].machine_input = key;
        const bytes = self.lowered.get(key) orelse return null;
        const prepared = CacheBinary.decode(Machine.Function, allocator, bytes) catch return null;
        self.entries[index].prepared = bytes;
        return prepared;
    }

    pub fn publish(self: *Session, functions: []const Machine.Function) void {
        var size: usize = Blake3.digest_length * 3 + @sizeOf(u32);
        for (self.entries, functions) |*entry, function| {
            if (entry.prepared.len == 0) entry.prepared = CacheBinary.encode(self.allocator, function) catch return;
            size += entry.input.len + entry.machine_input.len + @sizeOf(u32) + entry.prepared.len;
            if (size > max_payload_bytes) return;
        }
        var artifact = std.ArrayList(u8).initCapacity(self.allocator, size) catch return;
        artifact.appendNTimesAssumeCapacity(0, Blake3.digest_length);
        artifact.appendSliceAssumeCapacity(&self.context);
        artifact.appendSliceAssumeCapacity(&self.abi);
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
