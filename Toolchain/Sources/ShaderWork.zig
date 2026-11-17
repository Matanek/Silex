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

const StageWorker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tool: []const u8,
    path: []const u8,
    include_directory: []const u8,
    jobs: []const Job,
    results: []JobResult,
    stage: Stage,
    entry: []const u8,
    spirv_path: []const u8,
    worker_count: usize = 1,

    fn run(self: *StageWorker) void {
        // Reflection and target code use the same compilation of this entry.
        // Keep only the outputs requested by the frontend in its result slots.
        if (self.invoke(.hlsl, self.path, .spirv, self.spirv_path) != null) {
            // Replay the original commands on failure so source diagnostics
            // and their priority remain the same for every requested output.
            for (self.jobs, self.results) |job, *result| {
                if (job.request.stage == self.stage) result.* = self.runDirect(job);
            }
            return;
        }
        var conversions: [max_jobs]Conversion = undefined;
        var count: usize = 0;
        for (self.jobs, self.results) |job, *result| {
            if (job.request.stage != self.stage) continue;
            if (job.request.output == .spirv) {
                result.* = self.readOutput(self.spirv_path);
            } else {
                conversions[count] = .{ .stage = self, .job = job, .result = result };
                count += 1;
            }
        }
        if (count > 1 and count <= self.worker_count) {
            Workers.run(Conversion, conversions[0..count], Conversion.run);
        } else {
            for (conversions[0..count]) |*conversion| conversion.run();
        }
    }

    const Conversion = struct {
        stage: *const StageWorker,
        job: Job,
        result: *JobResult,

        fn run(self: *Conversion) void {
            const stage = self.stage;
            const job = self.job;
            self.result.* = if (stage.invoke(.spirv, stage.spirv_path, job.request.output, job.path) == null)
                stage.readOutput(job.path)
            else
                stage.runDirect(job);
        }
    };

    const Language = enum { hlsl, spirv };

    fn invoke(self: StageWorker, language: Language, input: []const u8, output: Output, path: []const u8) ?JobResult {
        const args = [_][]const u8{
            self.tool, input,                "-s", if (language == .hlsl) "HLSL" else "SPIRV",
            "-d",      output.destination(), "-t", @tagName(self.stage),
            "-e",      self.entry,           "-o", path,
        };
        const hlsl_args = args ++ [_][]const u8{ "-I", self.include_directory };
        const result = std.process.run(self.allocator, self.io, .{
            .argv = if (language == .hlsl) &hlsl_args else &args,
        }) catch |err| return .{ .spawn_error = err };
        switch (result.term) {
            .exited => |code| if (code != 0) return .{ .failed = result.stderr },
            else => return .{ .failed = result.stderr },
        }
        return null;
    }

    fn runDirect(self: StageWorker, job: Job) JobResult {
        return self.invoke(.hlsl, self.path, job.request.output, job.path) orelse self.readOutput(job.path);
    }

    fn readOutput(self: StageWorker, path: []const u8) JobResult {
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(64 * 1024 * 1024)) catch |err| return .{ .read_error = err };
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
        var stages = std.EnumSet(Stage).initEmpty();
        var workers: [std.enums.values(Stage).len]StageWorker = undefined;
        var stage_count: usize = 0;
        for (jobs[0..self.count]) |job| {
            const stage = job.request.stage;
            if (stages.contains(stage)) continue;
            stages.insert(stage);
            const spirv_path = try std.fmt.allocPrint(self.allocator, "{s}/{t}.spv", .{ directory, stage });
            workers[stage_count] = .{
                .allocator = self.allocator,
                .io = self.io,
                .tool = self.tool,
                .path = self.path,
                .include_directory = self.include_directory,
                .jobs = jobs[0..self.count],
                .results = self.results[0..self.count],
                .stage = stage,
                .entry = job.request.entry,
                .spirv_path = spirv_path,
            };
            stage_count += 1;
        }
        const limit = @min(self.worker_count, Workers.max_count);
        if (limit >= stage_count) {
            for (workers[0..stage_count]) |*worker| worker.worker_count = limit / stage_count;
            Workers.run(StageWorker, workers[0..stage_count], StageWorker.run);
        } else {
            for (workers[0..stage_count]) |*worker| worker.run();
        }
    }
};
