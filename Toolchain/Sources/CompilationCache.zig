const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Workers = @import("Workers.zig");
const Blake3 = std.crypto.hash.Blake3;
const Ir = @import("Ir.zig");
const Ast = @import("Ast.zig");
const Packages = @import("Packages.zig");
const Modules = @import("Modules.zig");

// This identity describes the on-disk schema only. Compiler implementation
// changes are covered automatically by the digest of the running executable.
pub const format = "silex-cache-v87-inputs";
const State = struct { files: []const []const u8 };

const generated_cache_roots = [_][]const u8{
    ".silex/cache/v4",
    ".silex/cache/shaders",
    ".silex/artifacts/v1",
    ".silex/run",
    ".silex/test",
    ".silex/llvm",
};

// Part03 measured a 269 MiB peak for the representative GFX working set.
// Keep modest headroom for that set while bounding retained history globally,
// rather than adding independent per-directory quotas.
const rolling_history_reserve: u64 = 320 * 1024 * 1024;

// Cache entry helpers do not carry Io through every backend layer. CLI cache
// entry points initialize this once, before any cache key is computed.
var active_compiler_identity: ?[Blake3.digest_length]u8 = null;
var active_session_started_at: ?i96 = null;
var active_statistics: Statistics = .{};

pub const Statistics = struct {
    entry_hits: usize = 0,
    entry_misses: usize = 0,
    bytes_read: usize = 0,
    bytes_written: usize = 0,
};

pub fn statistics() Statistics {
    return active_statistics;
}

const Digest = [Blake3.digest_length]u8;

// Use the same host-selected primitive for streamed file contents, source
// observations and the bytes consumed by the frontend. The outer key keeps
// its framing and includes the identity of this compiler executable.
const ContentHash = if (@import("builtin").cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(@import("builtin").cpu.features, .sha2))
    std.crypto.hash.sha2.Sha256
else
    Blake3;

pub const Observation = struct {
    path: []const u8,
    digest: Digest,

    pub fn init(path: []const u8, source: []const u8) Observation {
        var result: Observation = .{ .path = path, .digest = undefined };
        ContentHash.hash(source, &result.digest, .{});
        return result;
    }

    pub fn unchanged(self: Observation, io: Io) bool {
        const actual = fileDigest(io, self.path, 1024 * 1024) catch return false;
        return std.mem.eql(u8, &self.digest, &actual);
    }
};

pub const BackendState = struct {
    observations: []const Observation,
    discovery: [Blake3.digest_length]u8,
    files: []const []const u8,
    providers: []const Packages.BoundaryProvider,
};

const RetainedFile = struct {
    path: []const u8,
    size: u64,
    modified: i96,
    kind: enum { file, tree },
};

pub fn maintain(allocator: Allocator, io: Io, workers: u16) void {
    active_statistics = .{};
    active_session_started_at = Io.Clock.real.now(io).nanoseconds;
    const identity = ensureCompilerIdentity(io, workers) catch {
        // If the running executable cannot be identified, preserving old
        // generated code would be unsafe. Keep caching usable for this process,
        // but start it from an empty generation on every invocation.
        clearGeneratedCache(io);
        active_compiler_identity = fallbackCompilerIdentity();
        return;
    };
    synchronizeCompilerGeneration(allocator, io, ".silex", identity);

    // These locations used to retain one large object or executable per output
    // path. They are disposable compiler state and are superseded by v4 and
    // the content-addressed artifact store.
    Io.Dir.cwd().deleteTree(io, ".silex/cache/v3") catch {};
    Io.Dir.cwd().deleteTree(io, ".silex/link") catch {};

    const marker = ".silex/maintenance-v5";
    const now = Io.Clock.real.now(io).nanoseconds;
    if (Io.Dir.cwd().statFile(io, marker, .{})) |status| {
        if (now - status.mtime.nanoseconds < 24 * std.time.ns_per_hour) return;
    } else |_| {}

    deleteKind(io, ".silex/cache/v4", ".native-input-json");
    deleteKind(io, ".silex/cache/v4", ".ast-json");
    Io.Dir.cwd().createDirPath(io, ".silex") catch return;
    const file = Io.Dir.cwd().createFile(io, marker, .{}) catch return;
    file.close(io);
}

pub fn maintainAfterMutation(allocator: Allocator, io: Io) void {
    const started_at = active_session_started_at orelse Io.Clock.real.now(io).nanoseconds;
    maintainRootAfterMutation(allocator, io, ".silex", rolling_history_reserve, started_at);
}

fn deleteKind(io: Io, path: []const u8, suffix: []const u8) void {
    var directory = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer directory.close(io);
    var iterator = directory.iterateAssumeFirstIteration();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, suffix)) {
            directory.deleteFile(io, entry.name) catch {};
        }
    }
}

fn collectFiles(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    retained: *std.ArrayList(RetainedFile),
    total: *u64,
    current: *u64,
    session_started_at: i96,
) void {
    var directory = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer directory.close(io);
    var iterator = directory.iterateAssumeFirstIteration();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const status = directory.statFile(io, entry.name, .{}) catch continue;
        const entry_path = std.fs.path.join(allocator, &.{ path, entry.name }) catch return;
        retained.append(allocator, .{
            .path = entry_path,
            .size = status.size,
            .modified = status.mtime.nanoseconds,
            .kind = .file,
        }) catch return;
        total.* += status.size;
        if (status.mtime.nanoseconds >= session_started_at) current.* += status.size;
    }
}

fn collectTrees(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    retained: *std.ArrayList(RetainedFile),
    total: *u64,
    current: *u64,
    session_started_at: i96,
) void {
    var directory = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer directory.close(io);
    var iterator = directory.iterateAssumeFirstIteration();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const tree = tree: {
            var child = directory.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer child.close(io);
            var walker = child.walk(allocator) catch continue;
            defer walker.deinit();
            var bytes: u64 = 0;
            var modified: i96 = 0;
            while (walker.next(io) catch null) |nested| {
                if (nested.kind != .file) continue;
                const status = child.statFile(io, nested.path, .{}) catch continue;
                bytes += status.size;
                modified = @max(modified, status.mtime.nanoseconds);
            }
            break :tree .{ .size = bytes, .modified = modified };
        };
        const entry_path = std.fs.path.join(allocator, &.{ path, entry.name }) catch return;
        retained.append(allocator, .{
            .path = entry_path,
            .size = tree.size,
            .modified = tree.modified,
            .kind = .tree,
        }) catch return;
        total.* += tree.size;
        if (tree.modified >= session_started_at) current.* += tree.size;
    }
}

fn maintainRootAfterMutation(
    allocator: Allocator,
    io: Io,
    root: []const u8,
    history_reserve: u64,
    session_started_at: i96,
) void {
    var retained: std.ArrayList(RetainedFile) = .empty;
    var total: u64 = 0;
    var current: u64 = 0;
    const flat_roots = [_][]const u8{ "cache/v4", "artifacts/v1", "run", "test" };
    for (flat_roots) |relative| {
        const path = std.fs.path.join(allocator, &.{ root, relative }) catch continue;
        defer allocator.free(path);
        collectFiles(allocator, io, path, &retained, &total, &current, session_started_at);
    }
    const shader_root = std.fs.path.join(allocator, &.{ root, "cache/shaders" }) catch return;
    defer allocator.free(shader_root);
    collectTrees(allocator, io, shader_root, &retained, &total, &current, session_started_at);
    const llvm_root = std.fs.path.join(allocator, &.{ root, "llvm" }) catch return;
    defer allocator.free(llvm_root);
    collectTrees(allocator, io, llvm_root, &retained, &total, &current, session_started_at);

    const retained_limit = @max(history_reserve, current);
    if (total <= retained_limit) return;
    std.mem.sort(RetainedFile, retained.items, {}, oldestFirst);
    for (retained.items) |entry| {
        if (total <= retained_limit) break;
        if (entry.modified >= session_started_at) continue;
        switch (entry.kind) {
            .file => Io.Dir.cwd().deleteFile(io, entry.path) catch continue,
            .tree => Io.Dir.cwd().deleteTree(io, entry.path) catch continue,
        }
        total -= entry.size;
    }
}

fn oldestFirst(_: void, left: RetainedFile, right: RetainedFile) bool {
    if (left.modified != right.modified) return left.modified < right.modified;
    return std.mem.lessThan(u8, left.path, right.path);
}

// The four ranges are part of the cache format, independent of how many
// workers are available. Every range reads the same open executable handle.
const IdentityPart = struct {
    io: Io,
    file: Io.File,
    begin: u64,
    end: u64,
    result: ?Digest = null,

    fn run(self: *IdentityPart) void {
        var hash = ContentHash.init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var offset = self.begin;
        while (offset < self.end) {
            const size: usize = @intCast(@min(self.end - offset, buffer.len));
            const n = self.file.readPositionalAll(self.io, buffer[0..size], offset) catch return;
            if (n != size) return;
            hash.update(buffer[0..n]);
            offset += n;
        }
        var digest: Digest = undefined;
        hash.final(&digest);
        self.result = digest;
    }
};

fn executableIdentity(io: Io, file: Io.File, workers: u16) !Digest {
    const size = (try file.stat(io)).size;
    if (size == 0) return error.EmptyExecutable;
    var parts: [4]IdentityPart = undefined;
    const stride = size / parts.len;
    for (&parts, 0..) |*part, i| {
        part.* = .{ .io = io, .file = file, .begin = i * stride, .end = if (i == parts.len - 1) size else (i + 1) * stride };
    }
    const width = @max(1, @min(workers, Workers.max_count, parts.len));
    var i: usize = 0;
    while (i < parts.len) : (i += width) Workers.run(IdentityPart, parts[i..@min(i + width, parts.len)], IdentityPart.run);
    var hash = Blake3.init(.{});
    hash.update(format);
    hash.update(std.mem.asBytes(&size));
    for (&parts) |*part| {
        const digest = part.result orelse return error.ExecutableReadFailed;
        hash.update(&digest);
    }
    if ((try file.stat(io)).size != size) return error.ExecutableChanged;
    var identity: Digest = undefined;
    hash.final(&identity);
    return identity;
}

// The CLI joins this worker before maintenance or any access to a cache
// key. On failure maintain retries synchronously with its normal fallback.
pub fn precomputeIdentity(io: Io, workers: u16) void {
    _ = ensureCompilerIdentity(io, workers) catch return;
}

fn ensureCompilerIdentity(io: Io, workers: u16) !Digest {
    if (active_compiler_identity) |identity| return identity;
    const executable = try std.process.openExecutable(io, .{});
    defer executable.close(io);
    const identity = try executableIdentity(io, executable, workers);
    active_compiler_identity = identity;
    return identity;
}

fn fallbackCompilerIdentity() [Blake3.digest_length]u8 {
    var identity: [Blake3.digest_length]u8 = undefined;
    Blake3.hash(format, &identity, .{});
    return identity;
}

fn synchronizeCompilerGeneration(
    allocator: Allocator,
    io: Io,
    root: []const u8,
    identity: [Blake3.digest_length]u8,
) void {
    const marker = std.fs.path.join(allocator, &.{ root, "compiler-identity-v1" }) catch return;
    defer allocator.free(marker);
    const hex = std.fmt.bytesToHex(identity, .lower);
    const current = Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(hex.len + 1)) catch null;
    if (current) |contents| {
        defer allocator.free(contents);
        if (std.mem.eql(u8, contents, &hex)) return;
    }

    clearGeneratedCacheAt(allocator, io, root);
    Io.Dir.cwd().createDirPath(io, root) catch return;
    var atomic = Io.Dir.cwd().createFileAtomic(io, marker, .{ .make_path = true, .replace = true }) catch return;
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, &hex) catch return;
    atomic.replace(io) catch return;
}

fn clearGeneratedCache(io: Io) void {
    for (generated_cache_roots) |path| Io.Dir.cwd().deleteTree(io, path) catch {};
}

fn clearGeneratedCacheAt(allocator: Allocator, io: Io, root: []const u8) void {
    const relative_roots = [_][]const u8{ "cache/v4", "cache/shaders", "artifacts/v1", "run", "test", "llvm" };
    for (relative_roots) |relative| {
        const path = std.fs.path.join(allocator, &.{ root, relative }) catch continue;
        defer allocator.free(path);
        Io.Dir.cwd().deleteTree(io, path) catch {};
    }
}

pub fn loadIr(allocator: Allocator, io: Io, source_path: []const u8, target_name: []const u8) ?Ir.Program {
    const state_digest = artifactKey("frontend-state", &.{ source_path, target_name });
    const state_bytes = load(allocator, io, state_digest, "state") orelse return null;
    const state = std.json.parseFromSliceLeaky(State, allocator, state_bytes, .{}) catch return null;
    const digest = entryKey(allocator, io, state.files, "frontend", source_path, target_name) catch return null;
    const payload = load(allocator, io, digest, "ir-json") orelse return null;
    return std.json.parseFromSliceLeaky(Ir.Program, allocator, payload, .{}) catch null;
}

pub fn storeIr(allocator: Allocator, io: Io, source_path: []const u8, target_name: []const u8, files: []const []const u8, program: Ir.Program) void {
    const prepared = PreparedIr.init(allocator, files, program) orelse return;
    prepared.publish(allocator, io, source_path, target_name);
}

// Serialization is independent of the file readers. Leave key validation and
// every observable write until those readers have finished successfully.
pub const PreparedIr = struct {
    files: []const []const u8,
    payload: []const u8,
    state: []const u8,

    pub fn init(allocator: Allocator, files: []const []const u8, program: Ir.Program) ?PreparedIr {
        return .{
            .files = files,
            .payload = std.json.Stringify.valueAlloc(allocator, program, .{}) catch return null,
            .state = std.json.Stringify.valueAlloc(allocator, State{ .files = files }, .{}) catch return null,
        };
    }

    pub fn publish(self: PreparedIr, allocator: Allocator, io: Io, source_path: []const u8, target_name: []const u8) void {
        const digest = entryKey(allocator, io, self.files, "frontend", source_path, target_name) catch return;
        store(allocator, io, digest, "ir-json", self.payload);
        const key_digest = artifactKey("frontend-state", &.{ source_path, target_name });
        publishDependencyList(allocator, io, ".silex/cache/v4", key_digest, self.state);
    }
};

// A body edit usually leaves the dependency list unchanged. A load refreshes
// retention, and a corrupt or different list is replaced atomically.
fn publishDependencyList(allocator: Allocator, io: Io, directory: []const u8, digest: Digest, state: []const u8) void {
    if (loadAt(allocator, io, directory, digest, "state")) |old| {
        if (std.mem.eql(u8, old, state)) return;
    }
    storeAt(allocator, io, directory, digest, "state", state);
}

pub const discoveryKey = @import("Project/PackageCacheKey.zig").discovery;

// Built from live inputs in the current invocation, never deserialized.
pub const Discovery = struct {
    graph: Packages.Graph,
    index: Modules.Index,
};

pub fn loadBackendState(allocator: Allocator, io: Io, source_path: []const u8, target_name: []const u8, backend: []const u8) ?BackendState {
    const state_digest = artifactKey("backend-input-state", &.{ source_path, target_name, backend });
    const state_bytes = load(allocator, io, state_digest, "state") orelse return null;
    const state = std.json.parseFromSliceLeaky(BackendState, allocator, state_bytes, .{}) catch return null;
    return state;
}

pub fn storeBackendState(allocator: Allocator, io: Io, source_path: []const u8, target_name: []const u8, backend: []const u8, payload: []const u8) void {
    store(allocator, io, artifactKey("backend-input-state", &.{ source_path, target_name, backend }), "state", payload);
}

pub fn loadAst(allocator: Allocator, io: Io, path: []const u8, source: []const u8) ?Ast.Program {
    return loadAstAt(allocator, io, ".silex/cache/v4", path, source);
}

pub fn loadAstAt(
    allocator: Allocator,
    io: Io,
    directory: []const u8,
    path: []const u8,
    source: []const u8,
) ?Ast.Program {
    const digest = contentIdentity("module-ast", path, source);
    const payload = loadAt(allocator, io, directory, digest, "ast-json") orelse return null;
    return std.json.parseFromSliceLeaky(Ast.Program, allocator, payload, .{}) catch null;
}

pub fn storeAst(allocator: Allocator, io: Io, path: []const u8, source: []const u8, program: Ast.Program) void {
    storeAstAt(allocator, io, ".silex/cache/v4", path, source, program);
}

pub fn storeAstAt(
    allocator: Allocator,
    io: Io,
    directory: []const u8,
    path: []const u8,
    source: []const u8,
    program: Ast.Program,
) void {
    const payload = std.json.Stringify.valueAlloc(allocator, program, .{}) catch return;
    storeAt(allocator, io, directory, contentIdentity("module-ast", path, source), "ast-json", payload);
}

fn contentIdentity(namespace: []const u8, path: []const u8, source: []const u8) [Blake3.digest_length]u8 {
    var hasher = Blake3.init(.{});
    updateCompilerIdentity(&hasher);
    hasher.update(namespace);
    hasher.update(path);
    hasher.update(source);
    var digest: [Blake3.digest_length]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn artifactKey(namespace: []const u8, parts: []const []const u8) [Blake3.digest_length]u8 {
    const identity = active_compiler_identity orelse fallbackCompilerIdentity();
    return artifactKeyForCompiler(identity, namespace, parts);
}

fn artifactKeyForCompiler(
    identity: [Blake3.digest_length]u8,
    namespace: []const u8,
    parts: []const []const u8,
) [Blake3.digest_length]u8 {
    var hasher = Blake3.init(.{});
    hasher.update(format);
    hasher.update(&identity);
    hasher.update(namespace);
    for (parts) |part| hasher.update(part);
    var digest: [Blake3.digest_length]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

pub fn key(
    allocator: Allocator,
    io: Io,
    files: []const []const u8,
    command: []const u8,
    variant: []const u8,
) ![Blake3.digest_length]u8 {
    return inputKey(allocator, io, files, &.{}, command, variant, 1, 512 * 1024 * 1024, null);
}

pub fn backendKey(
    allocator: Allocator,
    io: Io,
    files: []const []const u8,
    providers: []const Packages.BoundaryProvider,
    command: []const u8,
    variant: []const u8,
) !Digest {
    return backendKeyWithWorkers(allocator, io, files, providers, command, variant, 1);
}

pub fn backendKeyWithWorkers(
    allocator: Allocator,
    io: Io,
    files: []const []const u8,
    providers: []const Packages.BoundaryProvider,
    command: []const u8,
    variant: []const u8,
    workers: u16,
) !Digest {
    return inputKey(allocator, io, files, providers, command, variant, workers, 128 * 1024 * 1024, null);
}

fn fileDigest(io: Io, path: []const u8, limit: u64) !Digest {
    return readDigest(io, path, limit, null);
}

// A reader publishes a complete, immutable fragment only after copying it.
// The frontend never waits for a slot. Large or late inputs use normal I/O.
const Fragment = struct {
    priority: bool = false,
    ready: std.atomic.Value(bool) = .init(false),
    source: []const u8 = &.{},
};

const Capture = struct {
    fragment: *Fragment,
    remaining: *[]u8,
};

fn readDigest(io: Io, path: []const u8, limit: u64, capture: ?Capture) !Digest {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hash = ContentHash.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositionalAll(io, &buffer, offset);
        offset += n;
        if (offset > limit) return error.StreamTooLong;
        hash.update(buffer[0..n]);
        if (n < buffer.len) {
            if (capture) |slot| {
                const remaining = slot.remaining.*;
                if (offset == n and n <= remaining.len) {
                    @memcpy(remaining[0..n], buffer[0..n]);
                    slot.remaining.* = remaining[n..];
                    slot.fragment.source = remaining[0..n];
                    slot.fragment.ready.store(true, .release);
                }
            }
            break;
        }
    }
    var digest: Digest = undefined;
    hash.final(&digest);
    return digest;
}

const FileBatch = struct {
    io: Io,
    paths: []const []const u8,
    digests: []Digest,
    limit: u64,
    failure: ?anyerror = null,

    fragments: []Fragment = &.{},
    remaining: []u8 = &.{},

    fn run(self: *FileBatch) void {
        // Root fragments are potential catalog inputs. Give them priority
        // without changing the order of the digests used by the key.
        if (self.fragments.len != 0) self.scan(true) catch |err| {
            self.failure = err;
            return;
        };
        self.scan(false) catch |err| {
            self.failure = err;
        };
    }

    fn scan(self: *FileBatch, first: bool) !void {
        for (self.paths, self.digests, 0..) |path, *digest, i| {
            if (self.fragments.len != 0 and self.fragments[i].priority != first) continue;
            digest.* = try readDigest(self.io, path, self.limit, if (first) .{ .fragment = &self.fragments[i], .remaining = &self.remaining } else null);
        }
    }
};

const FileLimit = 128 * 1024 * 1024;

fn readFiles(io: Io, paths: []const []const u8, digests: []Digest, count: u16, limit: u64, pending: ?*PendingSources) !void {
    var batches: [Workers.max_count]FileBatch = undefined;
    for (batches[0..count], 0..) |*batch, i| {
        const first = i * paths.len / count;
        const end = (i + 1) * paths.len / count;
        batch.* = .{ .io = io, .paths = paths[first..end], .digests = digests[first..end], .limit = limit };
        if (pending) |job| {
            batch.fragments = job.fragments[first..end];
            const size = job.storage.len / count;
            batch.remaining = job.storage[i * size ..][0..size];
        }
    }
    Workers.run(FileBatch, batches[0..count], FileBatch.run);
    for (batches[0..count]) |batch| if (batch.failure) |err| return err;
}

// Reserve half of a wide input budget for the frontend. Neither group
// exceeds the ordinary worker limit, even on a larger machine.
fn speculativeReaders(budget: u16) u16 {
    if (budget < 2) return 0;
    return @min(Workers.max_count, (budget / 2) + (budget % 2));
}

test "speculative readers share the input budget with discovery" {
    for ([_]u16{ 0, 0, 1, 2, 2, 3, 3, 4, 4, 4 }, 0..) |expected, budget| {
        try std.testing.expectEqual(expected, speculativeReaders(@intCast(budget)));
    }
}

// Only the CLI owns this job. The previous index predicts work, never
// validity. All slices outlive the thread, including on frontend errors.
pub const PendingSources = struct {
    thread: ?std.Thread = null,
    readers: u16 = 0,
    resolved_graph: ?Packages.Graph = null,
    discovery: ?Discovery = null,
    discovery_digest: ?Digest = null,
    paths: []const []const u8 = &.{},
    digests: []Digest = &.{},
    fragments: []Fragment = &.{},
    storage: []u8 = &.{},
    borrowed: usize = 0,
    read_ok: bool = false,
    accepted: bool = false,
    inconsistent: bool = false,

    pub fn start(self: *PendingSources, arena: Allocator, io: Io, paths: []const []const u8, workers: u16) void {
        const count = Workers.selectedCount(paths.len, workers);
        if (count < 2) return;
        for (paths) |path| if (!std.mem.endsWith(u8, path, ".sx")) return;
        self.paths = paths;
        self.digests = arena.alloc(Digest, paths.len) catch return;
        self.fragments = arena.alloc(Fragment, paths.len) catch return;
        // Only fragments directly under portable package roots can feed
        // catalog discovery. This hint changes read order, never membership.
        var roots: std.StringHashMapUnmanaged(void) = .empty;
        defer roots.deinit(arena);
        if (self.resolved_graph) |graph| {
            for (graph.packages) |package| {
                if (package.name == null) continue;
                for (package.module_roots) |root| {
                    if (root.origin == .portable) roots.put(arena, root.path, {}) catch {
                        self.fragments = &.{};
                        return;
                    };
                }
            }
        }
        for (paths, self.fragments) |path, *fragment| {
            fragment.* = .{ .priority = Modules.isFragmentFile(std.fs.path.basename(path)) and
                (self.resolved_graph == null or roots.contains(std.fs.path.dirname(path) orelse ".")) };
        }
        self.storage = arena.alloc(u8, 2 * 1024 * 1024) catch return;
        const readers = speculativeReaders(workers);
        self.thread = std.Thread.spawn(.{ .stack_size = Workers.stack_bytes }, run, .{ self, io, readers }) catch return;
        self.readers = readers;
    }

    fn run(self: *PendingSources, io: Io, count: u16) void {
        readFiles(io, self.paths, self.digests, count, FileLimit, self) catch return;
        self.read_ok = true;
    }

    pub fn matchesIndex(self: *const PendingSources, index: Modules.Index) bool {
        if (self.fragments.len == 0 or self.paths.len != index.providers.len) return false;
        for (self.paths, index.providers) |path, provider| {
            if (!std.mem.eql(u8, path, provider.path)) return false;
        }
        return true;
    }

    pub fn catalogSource(self: *PendingSources, module: usize, path: []const u8) ?[]const u8 {
        if (module >= self.fragments.len or !std.mem.eql(u8, self.paths[module], path)) return null;
        const fragment = &self.fragments[module];
        if (!fragment.ready.load(.acquire)) return null;
        self.borrowed += 1;
        return fragment.source;
    }

    pub fn join(self: *PendingSources) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn verify(self: *PendingSources, files: []const []const u8, units: []const @import("Project/Reexports.zig").Unit) void {
        self.join();
        self.accepted = false;
        // A borrowed source requires a complete, matching module table.
        // Additional resources follow the table and require a fresh full key.
        self.inconsistent = self.borrowed != 0;
        if (!self.read_ok or files.len < units.len or units.len != self.paths.len) return;
        for (files[0..units.len], self.paths) |path, previous| if (!std.mem.eql(u8, path, previous)) return;
        for (units, self.digests) |unit, actual| {
            const source = unit.source orelse continue;
            var expected: Digest = undefined;
            ContentHash.hash(source, &expected, .{});
            if (!std.mem.eql(u8, &actual, &expected)) {
                self.inconsistent = true;
                return;
            }
        }
        self.inconsistent = false;
        self.accepted = files.len == units.len;
    }

    // A validated graph may still miss the executable, for example after
    // an edit to an unobserved dependency. Retain the completed reads in
    // the invocation arena. Only verify() can authorize publication.
    pub fn lookupKey(self: *PendingSources, allocator: Allocator, io: Io, files: []const []const u8, providers: []const Packages.BoundaryProvider, command: []const u8, variant: []const u8, workers: u16) !Digest {
        std.debug.assert(self.thread == null and !self.read_ok and !self.accepted);
        const digests = try allocator.alloc(Digest, files.len);
        try readFiles(io, files, digests, Workers.selectedCount(files.len, workers), FileLimit, null);
        const inputs = try inputKey(allocator, io, files, providers, command, variant, workers, FileLimit, digests);
        self.paths = files;
        self.digests = digests;
        self.read_ok = true;
        return self.withDiscovery(inputs);
    }

    pub fn key(self: *const PendingSources, allocator: Allocator, io: Io, files: []const []const u8, providers: []const Packages.BoundaryProvider, command: []const u8, variant: []const u8, workers: u16) !Digest {
        if (self.inconsistent) return error.SourceChanged;
        const inputs = try inputKey(allocator, io, files, providers, command, variant, workers, FileLimit, if (self.accepted) self.digests else null);
        return self.withDiscovery(inputs);
    }

    fn withDiscovery(self: *const PendingSources, inputs: Digest) Digest {
        // A changed package mapping may preserve every path and source byte.
        const discovery = self.discovery_digest orelse return inputs;
        return artifactKey("discovered-executable", &.{ &discovery, &inputs });
    }
};

fn inputKey(
    allocator: Allocator,
    io: Io,
    files: []const []const u8,
    providers: []const Packages.BoundaryProvider,
    command: []const u8,
    variant: []const u8,
    workers: u16,
    limit: u64,
    ready: ?[]const Digest,
) !Digest {
    const order = try allocator.alloc(usize, files.len);
    defer allocator.free(order);
    for (order, 0..) |*index, i| index.* = i;
    std.mem.sort(usize, order, files, struct {
        fn before(paths: []const []const u8, l: usize, r: usize) bool {
            return std.mem.lessThan(u8, paths[l], paths[r]);
        }
    }.before);
    const scratch = try allocator.alloc(Digest, if (ready == null) files.len else 0);
    defer allocator.free(scratch);
    if (ready == null) try readFiles(io, files, scratch, Workers.selectedCount(files.len, workers), limit, null);
    const digests = ready orelse scratch;
    // Fold in path order, independently of completion order. Workers have
    // no access to the caller's allocator or the shared manifest map.
    var hasher = Blake3.init(.{});
    updateCompilerIdentity(&hasher);
    hasher.update(command);
    hasher.update(variant);
    var manifests = ManifestReads{ .allocator = allocator, .io = io };
    defer manifests.deinit();
    for (order) |index| {
        const path = files[index];
        const digest = &digests[index];
        hasher.update(std.mem.asBytes(&path.len));
        hasher.update(path);
        hasher.update(digest);
        try manifests.hashAncestors(&hasher, path);
    }
    for (providers) |provider| {
        hasher.update(provider.name);
        if (provider.archive) |archive_path| {
            hasher.update(archive_path);
            if (provider.artifact_sha256.len == 64) {
                hasher.update(provider.artifact_sha256);
                const status = try Io.Dir.cwd().statFile(io, archive_path, .{});
                hasher.update(std.mem.asBytes(&status.size));
                hasher.update(std.mem.asBytes(&status.mtime.nanoseconds));
            } else {
                const archive = try Io.Dir.cwd().readFileAlloc(io, archive_path, allocator, .limited(512 * 1024 * 1024));
                defer allocator.free(archive);
                hasher.update(archive);
            }
        }
        for (provider.frameworks) |framework| hasher.update(framework);
        for (provider.libraries) |library| hasher.update(library);
    }
    var digest: [Blake3.digest_length]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn updateCompilerIdentity(hasher: *Blake3) void {
    hasher.update(format);
    const identity = active_compiler_identity orelse fallbackCompilerIdentity();
    hasher.update(&identity);
}

pub fn executablePath(allocator: Allocator, digest: [Blake3.digest_length]u8, kind: []const u8) ![]const u8 {
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(allocator, ".silex/artifacts/v1/{s}.{s}", .{ hex, kind });
}

pub fn executableExists(allocator: Allocator, io: Io, digest: [Blake3.digest_length]u8, kind: []const u8) bool {
    const path = executablePath(allocator, digest, kind) catch return false;
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    file.setTimestampsNow(io) catch {};
    return true;
}

pub fn storeExecutableFile(
    allocator: Allocator,
    io: Io,
    digest: [Blake3.digest_length]u8,
    kind: []const u8,
    source_path: []const u8,
) void {
    const destination = executablePath(allocator, digest, kind) catch return;
    if (Io.Dir.cwd().statFile(io, destination, .{})) |_| return else |_| {}
    if (std.fs.path.dirname(destination)) |directory| Io.Dir.cwd().createDirPath(io, directory) catch return;
    copyExecutableFile(io, source_path, destination) catch return;
}

pub fn materializeExecutable(
    allocator: Allocator,
    io: Io,
    digest: [Blake3.digest_length]u8,
    kind: []const u8,
    output_path: []const u8,
) !void {
    const source = try executablePath(allocator, digest, kind);
    try ensureOutputParent(io, output_path);
    Io.Dir.cwd().deleteFile(io, output_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try copyExecutableFile(io, source, output_path);
}

fn copyExecutableFile(io: Io, source_path: []const u8, destination_path: []const u8) !void {
    try Io.Dir.cwd().copyFile(source_path, Io.Dir.cwd(), destination_path, io, .{});
}

pub fn ensureOutputParent(io: Io, output_path: []const u8) !void {
    const directory = std.fs.path.dirname(output_path) orelse return;
    try ensureDirectory(Io.Dir.cwd(), io, directory);
}

fn ensureDirectory(base: Io.Dir, io: Io, path: []const u8) !void {
    var existing = base.openDir(io, path, .{}) catch {
        try base.createDirPath(io, path);
        return;
    };
    existing.close(io);
}

fn entryKey(
    allocator: Allocator,
    io: Io,
    files: []const []const u8,
    command: []const u8,
    source_path: []const u8,
    target_name: []const u8,
) ![Blake3.digest_length]u8 {
    const variant = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ target_name, source_path });
    defer allocator.free(variant);
    return key(allocator, io, files, command, variant);
}

// A single key may cover hundreds of files sharing the same directories.
// Borrow directory slices only for this key. Replay a digest of the exact
// path and contents at each occurrence, including the final cwd manifest.
const ManifestReads = struct {
    allocator: Allocator,
    io: Io,
    entries: std.StringHashMapUnmanaged(?Digest) = .empty,

    fn deinit(self: *ManifestReads) void {
        self.entries.deinit(self.allocator);
    }

    fn hashAncestors(self: *ManifestReads, hasher: *Blake3, source_path: []const u8) !void {
        var directory = std.fs.path.dirname(source_path);
        var depth: usize = 0;
        while (directory) |current| : (depth += 1) {
            if (depth == 64) break;
            try self.hashDirectory(hasher, current);
            const parent = std.fs.path.dirname(current);
            if (parent == null or std.mem.eql(u8, parent.?, current)) break;
            directory = parent;
        }
        try self.hashDirectory(hasher, "");
    }

    fn hashDirectory(self: *ManifestReads, hasher: *Blake3, directory: []const u8) !void {
        const entry = try self.entries.getOrPut(self.allocator, directory);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            const path = try std.fs.path.join(self.allocator, &.{ directory, "Package.json" });
            const contents = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1024 * 1024)) catch |err| {
                self.allocator.free(path);
                // Keep the existing best-effort treatment of unreadable
                // manifests, but retry transient failures on the next visit.
                if (err != error.FileNotFound) _ = self.entries.remove(directory);
                return;
            };
            defer self.allocator.free(path);
            defer self.allocator.free(contents);
            var fingerprint = Blake3.init(.{});
            fingerprint.update(std.mem.asBytes(&path.len));
            fingerprint.update(path);
            fingerprint.update(contents);
            var digest: Digest = undefined;
            fingerprint.final(&digest);
            entry.value_ptr.* = digest;
        }
        if (entry.value_ptr.*) |*digest| hasher.update(digest);
    }
};

pub fn load(allocator: Allocator, io: Io, digest: [Blake3.digest_length]u8, kind: []const u8) ?[]const u8 {
    return loadAt(allocator, io, ".silex/cache/v4", digest, kind);
}

fn loadAt(
    allocator: Allocator,
    io: Io,
    directory: []const u8,
    digest: [Blake3.digest_length]u8,
    kind: []const u8,
) ?[]const u8 {
    const path = entryPathAt(allocator, directory, digest, kind) catch return null;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(128 * 1024 * 1024)) catch {
        active_statistics.entry_misses += 1;
        return null;
    };
    active_statistics.bytes_read += bytes.len;
    if (bytes.len < digest.len or !std.mem.eql(u8, bytes[0..digest.len], &digest)) {
        active_statistics.entry_misses += 1;
        return null;
    }
    if (Io.Dir.cwd().openFile(io, path, .{})) |file| {
        defer file.close(io);
        file.setTimestampsNow(io) catch {};
    } else |_| {}
    active_statistics.entry_hits += 1;
    return bytes[digest.len..];
}

pub fn store(
    allocator: Allocator,
    io: Io,
    digest: [Blake3.digest_length]u8,
    kind: []const u8,
    payload: []const u8,
) void {
    storeAt(allocator, io, ".silex/cache/v4", digest, kind, payload);
}

fn storeAt(
    allocator: Allocator,
    io: Io,
    directory: []const u8,
    digest: [Blake3.digest_length]u8,
    kind: []const u8,
    payload: []const u8,
) void {
    const path = entryPathAt(allocator, directory, digest, kind) catch return;
    var atomic = Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true }) catch return;
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, &digest) catch return;
    atomic.file.writeStreamingAll(io, payload) catch return;
    atomic.replace(io) catch return;
    active_statistics.bytes_written += digest.len + payload.len;
}

fn entryPath(allocator: Allocator, digest: [Blake3.digest_length]u8, kind: []const u8) ![]const u8 {
    return entryPathAt(allocator, ".silex/cache/v4", digest, kind);
}

fn entryPathAt(
    allocator: Allocator,
    directory: []const u8,
    digest: [Blake3.digest_length]u8,
    kind: []const u8,
) ![]const u8 {
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ directory, hex, kind });
}

test "manifest reads replay each occurrence and expire between keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "Package.json" });
    defer allocator.free(path);
    const first = try std.fs.path.join(allocator, &.{ root, "a" });
    defer allocator.free(first);
    const second = try std.fs.path.join(allocator, &.{ root, "b" });
    defer allocator.free(second);
    try temporary.dir.writeFile(io, .{ .sub_path = "a", .data = "first" });
    try temporary.dir.writeFile(io, .{ .sub_path = "b", .data = "second" });
    const files = &.{ first, second };
    const absent = try key(allocator, io, files, "compile", "release");
    try temporary.dir.writeFile(io, .{ .sub_path = "Package.json", .data = "one" });
    const present = try key(allocator, io, files, "compile", "release");
    try std.testing.expect(!std.mem.eql(u8, &absent, &present));
    try std.testing.expectEqual(present, try backendKey(allocator, io, files, &.{}, "compile", "release"));

    var reads = ManifestReads{ .allocator = allocator, .io = io };
    defer reads.deinit();
    var actual = Blake3.init(.{});
    var expected = Blake3.init(.{});
    var fingerprint = Blake3.init(.{});
    fingerprint.update(std.mem.asBytes(&path.len));
    fingerprint.update(path);
    fingerprint.update("one");
    var manifest: Digest = undefined;
    fingerprint.final(&manifest);
    for (0..2) |_| {
        try reads.hashDirectory(&actual, root);
        expected.update(&manifest);
    }
    try std.testing.expectEqual(1, reads.entries.count());
    var a: [Blake3.digest_length]u8 = undefined;
    var b: [Blake3.digest_length]u8 = undefined;
    actual.final(&a);
    expected.final(&b);
    try std.testing.expectEqual(a, b);

    try temporary.dir.writeFile(io, .{ .sub_path = "Package.json", .data = "two" });
    const changed = try backendKey(allocator, io, files, &.{}, "compile", "release");
    try std.testing.expect(!std.mem.eql(u8, &present, &changed));
    try temporary.dir.deleteFile(io, "Package.json");
    try std.testing.expectEqual(absent, try key(allocator, io, files, "compile", "release"));
}

test "cache key depends on command variant paths and exact contents" {
    const debug = try key(std.testing.allocator, std.testing.io, &.{"build.zig"}, "compile", "debug");
    const release = try key(std.testing.allocator, std.testing.io, &.{"build.zig"}, "compile", "release");
    try std.testing.expect(!std.mem.eql(u8, &debug, &release));
}

test "entry cache key distinguishes programs sharing one source set" {
    const arithmetic = try entryKey(
        std.testing.allocator,
        std.testing.io,
        &.{"build.zig"},
        "native-input",
        "Arithmetic.sx",
        "macos-arm64",
    );
    const objects = try entryKey(
        std.testing.allocator,
        std.testing.io,
        &.{"build.zig"},
        "native-input",
        "Objects.sx",
        "macos-arm64",
    );
    try std.testing.expect(!std.mem.eql(u8, &arithmetic, &objects));
}

test "artifact keys distinguish compiler executables" {
    const first: [Blake3.digest_length]u8 = @splat(0x11);
    const second: [Blake3.digest_length]u8 = @splat(0x22);
    const first_key = artifactKeyForCompiler(first, "machine", &.{"same-input"});
    const second_key = artifactKeyForCompiler(second, "machine", &.{"same-input"});
    try std.testing.expect(!std.mem.eql(u8, &first_key, &second_key));
}

test "compiler generation rotation removes old generated code only once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "cache/v4");
    try temporary.dir.createDirPath(std.testing.io, "cache/shaders/kept");
    try temporary.dir.createDirPath(std.testing.io, "artifacts/v1");
    try temporary.dir.createDirPath(std.testing.io, "run");
    try temporary.dir.createDirPath(std.testing.io, "test");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/v4/old", .data = "old" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/shaders/kept/output", .data = "shader" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "artifacts/v1/old", .data = "old" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "run/old", .data = "old" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "test/old", .data = "old" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const first: [Blake3.digest_length]u8 = @splat(0x11);
    const second: [Blake3.digest_length]u8 = @splat(0x22);

    synchronizeCompilerGeneration(allocator, std.testing.io, root, first);
    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "cache/v4/old"));
    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "cache/shaders/kept/output"));

    try temporary.dir.createDirPath(std.testing.io, "cache/v4");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/v4/current", .data = "current" });
    synchronizeCompilerGeneration(allocator, std.testing.io, root, first);
    try std.testing.expect(pathExists(temporary.dir, std.testing.io, "cache/v4/current"));

    synchronizeCompilerGeneration(allocator, std.testing.io, root, second);
    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "cache/v4/current"));
}

fn pathExists(directory: Io.Dir, io: Io, path: []const u8) bool {
    directory.access(io, path, .{}) catch return false;
    return true;
}

fn setModifiedSeconds(directory: Io.Dir, io: Io, path: []const u8, seconds: i96) !void {
    // Windows needs a writable handle for timestamps; whole seconds also
    // preserve ordering on filesystems with coarser than nanosecond precision.
    const file = try directory.openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = seconds * std.time.ns_per_s } } });
}

test "rolling retention admits an oversized current working set and evicts history first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "cache/v4");
    try temporary.dir.createDirPath(std.testing.io, "artifacts/v1");
    try temporary.dir.createDirPath(std.testing.io, "run");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/v4/history", .data = "12345678" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "artifacts/v1/history", .data = "12345678" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "run/current", .data = "123456789012" });
    try setModifiedSeconds(temporary.dir, std.testing.io, "cache/v4/history", 10);
    try setModifiedSeconds(temporary.dir, std.testing.io, "artifacts/v1/history", 20);
    try setModifiedSeconds(temporary.dir, std.testing.io, "run/current", 200);
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });

    maintainRootAfterMutation(allocator, std.testing.io, root, 10, 100 * std.time.ns_per_s);

    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "cache/v4/history"));
    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "artifacts/v1/history"));
    try std.testing.expect(pathExists(temporary.dir, std.testing.io, "run/current"));
}

test "a later small working set automatically releases an old oversized set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "artifacts/v1");
    try temporary.dir.createDirPath(std.testing.io, "cache/v4");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "artifacts/v1/previous-large", .data = "123456789012" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/v4/current-small", .data = "1234" });
    try setModifiedSeconds(temporary.dir, std.testing.io, "artifacts/v1/previous-large", 200);
    try setModifiedSeconds(temporary.dir, std.testing.io, "cache/v4/current-small", 400);
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });

    maintainRootAfterMutation(allocator, std.testing.io, root, 8, 300 * std.time.ns_per_s);

    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "artifacts/v1/previous-large"));
    try std.testing.expect(pathExists(temporary.dir, std.testing.io, "cache/v4/current-small"));
}

test "rolling retention bounds one global history across cache classes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "cache/v4");
    try temporary.dir.createDirPath(std.testing.io, "artifacts/v1");
    try temporary.dir.createDirPath(std.testing.io, "cache/shaders/group");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/v4/first", .data = "12345678" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "artifacts/v1/second", .data = "12345678" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache/shaders/group/output", .data = "12345678" });
    try setModifiedSeconds(temporary.dir, std.testing.io, "cache/v4/first", 10);
    try setModifiedSeconds(temporary.dir, std.testing.io, "artifacts/v1/second", 20);
    try setModifiedSeconds(temporary.dir, std.testing.io, "cache/shaders/group/output", 30);
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });

    maintainRootAfterMutation(allocator, std.testing.io, root, 8, 100 * std.time.ns_per_s);

    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "cache/v4/first"));
    try std.testing.expect(!pathExists(temporary.dir, std.testing.io, "artifacts/v1/second"));
    try std.testing.expect(pathExists(temporary.dir, std.testing.io, "cache/shaders/group/output"));
}

test "compact native state serialization retains linked boundary providers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const files = &.{"Main.sx"};
    const providers = &.{Packages.BoundaryProvider{
        .name = "SDL3",
        .archive = "Boundary/macos-arm64/libSDL3.a",
        .frameworks = &.{"Metal"},
        .libraries = &.{},
    }};
    const state = BackendState{ .observations = &.{Observation.init("Main.sx", "test")}, .discovery = @splat(0), .files = files, .providers = providers };
    const payload = try std.json.Stringify.valueAlloc(allocator, state, .{});
    const loaded = try std.json.parseFromSliceLeaky(BackendState, allocator, payload, .{});

    try std.testing.expectEqual(@as(usize, 1), loaded.providers.len);
    try std.testing.expectEqualStrings("SDL3", loaded.providers[0].name);
    try std.testing.expectEqualStrings("Metal", loaded.providers[0].frameworks[0]);
}

test "a corrupt cache entry is a measured safe miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "cache" });
    const digest: [Blake3.digest_length]u8 = @splat(0x44);
    storeAt(allocator, std.testing.io, directory, digest, "test", "complete");
    const path = try entryPathAt(allocator, directory, digest, "test");
    try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "truncated" });
    const before = statistics();

    try std.testing.expect(loadAt(allocator, std.testing.io, directory, digest, "test") == null);

    const after = statistics();
    try std.testing.expectEqual(before.entry_misses + 1, after.entry_misses);
}

test "materialized executable bytes do not alias their cache source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "cache", .data = "stable executable" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const cache_path = try std.fs.path.join(allocator, &.{ root, "cache" });
    const output_path = try std.fs.path.join(allocator, &.{ root, "output" });

    try copyExecutableFile(std.testing.io, cache_path, output_path);
    try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = output_path, .data = "replaced output" });
    const cached = try Io.Dir.cwd().readFileAlloc(std.testing.io, cache_path, allocator, .limited(1024));
    try std.testing.expectEqualStrings("stable executable", cached);
}

test "output parent accepts an existing symbolic link to a directory" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "target");
    try temporary.dir.symLink(std.testing.io, "target", "alias", .{ .is_directory = true });

    try ensureDirectory(temporary.dir, std.testing.io, "alias");

    var opened = try temporary.dir.openDir(std.testing.io, "alias", .{});
    opened.close(std.testing.io);
}

test "cache key observations agree with streamed contents across buffer boundaries" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const a = std.testing.allocator;
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &dir.sub_path, "Input.sx" });
    defer a.free(path);
    const block = 64 * 1024;
    const bytes = try a.alloc(u8, 2 * block + 1);
    defer a.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i);
    for ([_]usize{ 0, 1, block - 1, block, block + 1, 2 * block + 1 }) |size| {
        const source = bytes[0..size];
        try dir.dir.writeFile(io, .{ .sub_path = "Input.sx", .data = source });
        const observed = Observation.init(path, source);
        try std.testing.expect(observed.unchanged(io));
        try std.testing.expectEqual(observed.digest, try fileDigest(io, path, size));
        if (size == 0) continue;
        try std.testing.expectError(error.StreamTooLong, fileDigest(io, path, size - 1));
        source[size - 1] ^= 1;
        try dir.dir.writeFile(io, .{ .sub_path = "Input.sx", .data = source });
        try std.testing.expect(!observed.unchanged(io));
    }
}

test "backend cache key validation preserves every input across worker counts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &dir.sub_path });
    defer a.free(root);
    const one = try std.fs.path.join(a, &.{ root, "one" });
    defer a.free(one);
    const two = try std.fs.path.join(a, &.{ root, "two" });
    defer a.free(two);
    try dir.dir.writeFile(io, .{ .sub_path = "one", .data = "first" });
    try dir.dir.writeFile(io, .{ .sub_path = "two", .data = "last" });
    var files = [_][]const u8{one} ** 257;
    files[256] = two;
    const initial = try backendKeyWithWorkers(a, io, &files, &.{}, "compile", "release", 1);
    std.mem.swap([]const u8, &files[0], &files[256]);
    try std.testing.expectEqual(initial, try backendKeyWithWorkers(a, io, &files, &.{}, "compile", "release", 4));
    try dir.dir.writeFile(io, .{ .sub_path = "two", .data = "past" });
    const edited = try backendKeyWithWorkers(a, io, &files, &.{}, "compile", "release", 4);
    try std.testing.expect(!std.mem.eql(u8, &initial, &edited));
    try dir.dir.deleteFile(io, "two");
    try std.testing.expectError(error.FileNotFound, backendKeyWithWorkers(a, io, &files, &.{}, "compile", "release", 4));
}

test "cache key read ahead must match both the current index and observed source bytes" {
    const Unit = @import("Project/Reexports.zig").Unit;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &dir.sub_path, "Main.sx" });
    try dir.dir.writeFile(io, .{ .sub_path = "Main.sx", .data = "first" });
    const files = [_][]const u8{path} ** 256;
    const units = try a.alloc(Unit, files.len);
    @memset(units, .{});
    units[0].source = "first";
    var job: PendingSources = .{};
    job.start(a, io, &files, 4);
    job.verify(&files, units);
    if (!job.read_ok) return error.SkipZigTest;
    try std.testing.expect(job.accepted);
    const expected = try backendKey(a, io, &files, &.{}, "compile", "release");
    try std.testing.expectEqual(expected, try job.key(a, io, &files, &.{}, "compile", "release", 4));

    var changed = job;
    changed.accepted = false;
    units[0].source = "other";
    changed.verify(&files, units);
    try std.testing.expectError(error.SourceChanged, changed.key(a, io, &files, &.{}, "compile", "release", 4));
    var moved = job;
    moved.accepted = false;
    var other = files;
    other[0] = "Other.sx";
    moved.verify(&other, units);
    try std.testing.expect(!moved.accepted and !moved.inconsistent);
}

test "cache key lookup reads require fresh frontend agreement before publication" {
    const Unit = @import("Project/Reexports.zig").Unit;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &dir.sub_path, "Main.sx" });
    try dir.dir.writeFile(io, .{ .sub_path = "Main.sx", .data = "first" });
    const files = [_][]const u8{path};
    var units = [_]Unit{.{}};
    units[0].source = "first";
    var job: PendingSources = .{};
    const lookup = try job.lookupKey(a, io, &files, &.{}, "compile", "release", 4);
    try std.testing.expect(job.read_ok and !job.accepted);
    try std.testing.expectEqual(try backendKey(a, io, &files, &.{}, "compile", "release"), lookup);
    job.verify(&files, &units);
    try std.testing.expect(job.accepted);
    try std.testing.expectEqual(lookup, try job.key(a, io, &files, &.{}, "compile", "release", 1));
    job.verify(&.{ path, "asset.bin" }, &units);
    try std.testing.expect(!job.accepted);
    job.verify(&.{"Other.sx"}, &units);
    try std.testing.expect(!job.accepted);
    units[0].source = "other";
    job.verify(&files, &units);
    try std.testing.expectError(error.SourceChanged, job.key(a, io, &files, &.{}, "compile", "release", 1));
    try dir.dir.deleteFile(io, "Main.sx");
    var missing: PendingSources = .{};
    try std.testing.expectError(error.FileNotFound, missing.lookupKey(a, io, &files, &.{}, "compile", "release", 4));
    try std.testing.expect(!missing.read_ok and !missing.accepted);
}

test "cache key compiler identity covers all four ranges and the uneven tail" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var data = [_]u8{0} ** (4 * 65536 + 3);
    try dir.dir.writeFile(io, .{ .sub_path = "compiler", .data = &data });
    const original = try dir.dir.openFile(io, "compiler", .{});
    const expected = try executableIdentity(io, original, 1);
    for (2..5) |count| try std.testing.expectEqual(expected, try executableIdentity(io, original, @intCast(count)));
    original.close(io);
    for ([_]usize{ 0, 65536, 131072, 196608, data.len - 1 }) |index| {
        data[index] = 1;
        try dir.dir.writeFile(io, .{ .sub_path = "compiler", .data = &data });
        const edited = try dir.dir.openFile(io, "compiler", .{});
        defer edited.close(io);
        const actual = try executableIdentity(io, edited, 4);
        try std.testing.expect(!std.mem.eql(u8, &expected, &actual));
        data[index] = 0;
    }
}

test "cache key shares only complete matching fragments and never publishes conflicting reads" {
    const Unit = @import("Project/Reexports.zig").Unit;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &dir.sub_path, "@Main.sx" });
    try dir.dir.writeFile(io, .{ .sub_path = "@Main.sx", .data = "first" });
    const files = [_][]const u8{path} ** 256;
    const units = try a.alloc(Unit, files.len);
    @memset(units, .{});
    var job: PendingSources = .{};
    job.start(a, io, &files, 4);
    job.join();
    if (!job.read_ok) return error.SkipZigTest;
    try std.testing.expect(job.catalogSource(0, "Other.sx") == null);
    try std.testing.expect(job.catalogSource(files.len, path) == null);
    units[0].source = job.catalogSource(0, path);
    try std.testing.expectEqualStrings("first", units[0].source.?);
    var extra = job;
    const expanded = files ++ [_][]const u8{"asset.bin"};
    extra.verify(&expanded, units);
    try std.testing.expect(!extra.accepted and !extra.inconsistent);
    var failed = job;
    failed.read_ok = false;
    failed.verify(&files, units);
    try std.testing.expect(failed.inconsistent);
    units[1].source = "other";
    job.verify(&files, units);
    try std.testing.expect(job.inconsistent);

    var slot: Fragment = .{};
    var small: [4]u8 = undefined;
    var remaining: []u8 = &small;
    _ = try readDigest(io, path, FileLimit, .{ .fragment = &slot, .remaining = &remaining });
    try std.testing.expect(!slot.ready.load(.acquire));
}

test "cache key includes the ordered discovery graph even with identical file contents" {
    const graph = Packages.Graph{ .packages = &.{}, .explicit = false };
    const index = Modules.Index{ .providers = &.{} };
    var job = PendingSources{ .discovery_digest = discoveryKey(graph, index) };
    const first = try job.key(std.testing.allocator, std.testing.io, &.{}, &.{}, "compile", "release", 1);
    var changed = graph;
    changed.explicit = true;
    job.discovery_digest = discoveryKey(changed, index);
    const second = try job.key(std.testing.allocator, std.testing.io, &.{}, &.{}, "compile", "release", 1);
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
}

test "cache key publication skips only identical dependency lists and repairs corrupt entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &dir.sub_path, "nested" });
    const digest = artifactKey("frontend-state", &.{ "Main.sx", "test" });
    publishDependencyList(a, io, root, digest, "first");
    const written = statistics().bytes_written;
    try std.testing.expectEqualStrings("first", loadAt(a, io, root, digest, "state").?);
    publishDependencyList(a, io, root, digest, "first");
    try std.testing.expectEqual(written, statistics().bytes_written);
    publishDependencyList(a, io, root, digest, "other");
    try std.testing.expectEqualStrings("other", loadAt(a, io, root, digest, "state").?);
    const path = try entryPathAt(a, root, digest, "state");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "broken" });
    publishDependencyList(a, io, root, digest, "other");
    try std.testing.expectEqualStrings("other", loadAt(a, io, root, digest, "state").?);
}
