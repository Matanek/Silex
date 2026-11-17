const std = @import("std");
const Machine = @import("Arm64/Machine.zig");
const Arm64Registers = @import("Arm64/RegisterAllocation.zig");
const X64Registers = @import("X64/RegisterAllocation.zig");
const Target = @import("Target.zig").Target;
const StackCopyForwarding = @import("Arm64/StackCopyForwarding.zig");
const DeadCopyLeaves = @import("Arm64/DeadCopyLeaves.zig");
const Workers = @import("Workers.zig");

const Allocator = std.mem.Allocator;

pub fn simplifyFunction(allocator: Allocator, function: Machine.Function) Machine.Error!Machine.Function {
    const forwarded = try StackCopyForwarding.optimize(allocator, function);
    return DeadCopyLeaves.optimize(allocator, forwarded);
}

pub fn preparePending(
    allocator: Allocator,
    functions: []Machine.Function,
    pending: []const bool,
    target: Target,
    externals: []const Machine.ExternalFunction,
    worker_count: u16,
) Machine.Error!void {
    const count = Workers.selectedCount(functions.len, worker_count);
    const chunk = std.math.divCeil(usize, functions.len, count) catch unreachable;
    var tasks: [Workers.max_count]Work = undefined;
    for (tasks[0..count], 0..) |*task, index| {
        const start = index * chunk;
        const end = @min(start + chunk, functions.len);
        task.* = .{
            .allocator = allocator,
            .functions = functions[start..end],
            .pending = pending[start..end],
            .target = target,
            .externals = externals,
        };
    }
    Workers.run(Work, tasks[0..count], Work.run);
    for (tasks[0..count]) |task| if (task.failure) |err| return err;
}

const Work = struct {
    allocator: Allocator,
    functions: []Machine.Function,
    pending: []const bool,
    target: Target,
    externals: []const Machine.ExternalFunction,
    failure: ?Machine.Error = null,

    fn run(self: *Work) void {
        for (self.functions, self.pending) |*function, pending| {
            if (!pending) continue;
            function.* = prepareFunction(self.allocator, function.*, self.target, self.externals) catch |err| {
                self.failure = err;
                return;
            };
        }
    }
};

fn prepareFunction(
    allocator: Allocator,
    function: Machine.Function,
    target: Target,
    externals: []const Machine.ExternalFunction,
) Machine.Error!Machine.Function {
    return allocateFunction(allocator, try simplifyFunction(allocator, function), target, externals);
}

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
