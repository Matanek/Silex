const std = @import("std");
const Workers = @import("Workers.zig");

pub const stack_bytes = Workers.stack_bytes;

pub const Stage = enum { vertex, fragment, compute };
pub const Output = enum {
    reflection,
    msl,
    spirv,
    dxil,

    fn destination(self: Output) []const u8 {
        return switch (self) {
            .reflection => "JSON",
            .msl => "MSL",
            .spirv => "SPIRV",
            .dxil => "DXIL",
        };
    }

    fn extension(self: Output) []const u8 {
        return switch (self) {
            .reflection => "json",
            .msl => "msl",
            .spirv => "spv",
            .dxil => "dxil",
        };
    }
};
pub const max_jobs = 6;
pub const Request = struct { stage: Stage, entry: []const u8, output: Output };

pub const JobResult = union(enum) {
    ready: []const u8,
    failed: []const u8,
    spawn_error: anyerror,
    read_error: anyerror,
    prepare_error: anyerror,
};

const Job = struct {
    request: Request,
    path: []const u8,
};

const JobWorker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tool: []const u8,
    path: []const u8,
    include_directory: []const u8,
    jobs: []const Job,
    results: []JobResult,
    index: usize,
    stride: usize,

    fn run(self: *JobWorker) void {
        var index = self.index;
        while (index < self.jobs.len) : (index += self.stride) {
            self.results[index] = self.runJob(self.jobs[index]);
        }
    }

    fn runJob(self: JobWorker, job: Job) JobResult {
        const result = std.process.run(self.allocator, self.io, .{ .argv = &.{
            self.tool, self.path,                   "-s", "HLSL",            "-d", job.request.output.destination(),
            "-t",      @tagName(job.request.stage), "-e", job.request.entry, "-I", self.include_directory,
            "-o",      job.path,
        } }) catch |err| return .{ .spawn_error = err };
        switch (result.term) {
            .exited => |code| if (code != 0) return .{ .failed = result.stderr },
            else => return .{ .failed = result.stderr },
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, job.path, self.allocator, .limited(64 * 1024 * 1024)) catch |err| return .{ .read_error = err };
        return .{ .ready = bytes };
    }
};

// Shader batches run on the compilation's background queue. Each batch uses
// the existing worker limit and records its results in request order.
pub const Batch = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tool: []const u8,
    path: []const u8,
    include_directory: []const u8,
    worker_count: u16,
    elapsed_ns: u64 = 0,
    count: usize,
    requests: [max_jobs]Request = undefined,
    results: [max_jobs]JobResult = @splat(.{ .ready = &.{} }),
    allocation_failure: ?std.mem.Allocator.Error = null,

    pub fn run(self: *Batch) void {
        const started = std.Io.Clock.awake.now(self.io);
        defer self.elapsed_ns = @intCast(@max(0, started.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds));
        self.build() catch |err| {
            self.allocation_failure = err;
        };
    }

    fn build(self: *Batch) std.mem.Allocator.Error!void {
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        const directory = try std.fmt.allocPrint(self.allocator, ".silex/cache/shaders/work-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
        std.Io.Dir.cwd().createDirPath(self.io, directory) catch |err| {
            self.results[0] = .{ .prepare_error = err };
            return;
        };
        defer std.Io.Dir.cwd().deleteTree(self.io, directory) catch {};

        var jobs: [max_jobs]Job = undefined;
        for (self.requests[0..self.count], 0..) |request, index| {
            const name = try std.fmt.allocPrint(self.allocator, "{d}.{s}", .{ index, request.output.extension() });
            jobs[index] = .{ .request = request, .path = try std.fs.path.join(self.allocator, &.{ directory, name }) };
        }
        const count = @min(@max(1, self.worker_count), @min(self.count, Workers.max_count));
        var workers: [Workers.max_count]JobWorker = undefined;
        for (workers[0..count], 0..) |*worker, index| worker.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .tool = self.tool,
            .path = self.path,
            .include_directory = self.include_directory,
            .jobs = jobs[0..self.count],
            .results = self.results[0..self.count],
            .index = index,
            .stride = count,
        };
        Workers.run(JobWorker, workers[0..count], JobWorker.run);
    }
};
