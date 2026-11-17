const std = @import("std");
const Cache = @import("DebugNativeCache.zig");
const Lower = @import("Arm64/Lower.zig");
const Machine = @import("Arm64/Machine.zig");
const Arm64Registers = @import("Arm64/RegisterAllocation.zig");
const X64Registers = @import("X64/RegisterAllocation.zig");
const Target = @import("Target.zig").Target;
const Workers = @import("Workers.zig");

const Allocator = std.mem.Allocator;

pub const CacheOptions = Cache.Options;
pub const Preparation = struct {
    program: Machine.Program,
    reused: usize,
};

pub fn prepare(
    allocator: Allocator,
    program: Machine.Program,
    target: Target,
    worker_count: u16,
    options: ?CacheOptions,
) Machine.Error!Preparation {
    var temporary = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer temporary.deinit();
    var cache = if (options) |value| Cache.Session.open(temporary.allocator(), value, program, target) catch null else null;
    var result = program;
    const functions = try allocator.alloc(Machine.Function, program.functions.len);
    const pending = try temporary.allocator().alloc(bool, functions.len);
    @memset(pending, true);
    var reused: usize = 0;
    for (program.functions, 0..) |function, index| {
        const session = if (cache) |*session| session else break;
        const prepared = session.reuse(allocator, index, function) catch {
            // A partial cache is still useful to this compilation, but should
            // never be published as the complete set of prepared functions.
            cache = null;
            break;
        };
        if (prepared) |value| {
            functions[index] = value;
            pending[index] = false;
            reused += 1;
        }
    }

    if (reused != functions.len) {
        const count = Workers.selectedCount(functions.len, worker_count);
        const chunk = std.math.divCeil(usize, functions.len, count) catch unreachable;
        var tasks: [Workers.max_count]Work = undefined;
        for (tasks[0..count], 0..) |*task, index| {
            const start = index * chunk;
            const end = @min(start + chunk, functions.len);
            task.* = .{
                .allocator = allocator,
                .input = program.functions[start..end],
                .output = functions[start..end],
                .pending = pending[start..end],
                .target = target,
                .externals = program.external_functions,
            };
        }
        Workers.run(Work, tasks[0..count], Work.run);
        for (tasks[0..count]) |task| if (task.failure) |err| return err;
    }
    result.functions = functions;
    try Machine.validate(result);
    if (cache) |*session| if (reused != functions.len) session.publish(functions);
    return .{ .program = result, .reused = reused };
}

const Work = struct {
    allocator: Allocator,
    input: []const Machine.Function,
    output: []Machine.Function,
    pending: []const bool,
    target: Target,
    externals: []const Machine.ExternalFunction,
    failure: ?Machine.Error = null,

    fn run(self: *Work) void {
        for (self.input, self.output, self.pending) |function, *output, pending| {
            if (!pending) continue;
            const simplified = Lower.simplifyDebugFunction(self.allocator, function) catch |err| {
                self.failure = err;
                return;
            };
            output.* = allocateFunction(self.allocator, simplified, self.target, self.externals) catch |err| {
                self.failure = err;
                return;
            };
        }
    }
};

// Register placement is independent of source-level Debug information.
// Existing target allocators pin addressed storage and values crossing calls;
// unsupported functions retain their stack form and all safety operations.
pub fn allocate(allocator: std.mem.Allocator, program: Machine.Program, target: Target) !Machine.Program {
    const functions = try allocator.alloc(Machine.Function, program.functions.len);
    for (program.functions, 0..) |function, index| {
        functions[index] = try allocateFunction(allocator, function, target, program.external_functions);
    }
    var result = program;
    result.functions = functions;
    try Machine.validate(result);
    return result;
}

fn allocateFunction(
    allocator: Allocator,
    function: Machine.Function,
    target: Target,
    externals: []const Machine.ExternalFunction,
) Machine.Error!Machine.Function {
    if (target.architecture == .x64) return X64Registers.allocateFunction(allocator, function);
    var prepared = function;
    const allocation = try Arm64Registers.allocateWithExternals(allocator, prepared, externals);
    prepared.register_slots = allocation.residences;
    prepared.float_register_slots = allocation.float_residences;
    prepared.float_lane_slots = allocation.float_lane_residences;
    prepared.frame_size = allocation.frame_size;
    return prepared;
}
