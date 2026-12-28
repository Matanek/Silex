// Summarize full periods of a checked sum on a proven private scalar field.
// This runs only inside PrivateClassState, with its no-escape proof and
// write-through local. No source names or particular table sizes are required.
const std = @import("std");
const Ir = @import("../Ir.zig");
const Lists = @import("KnownCollections.zig");
const Allocator = std.mem.Allocator;
const Id = Ir.ValueId;

const Fact = union(enum) {
    unknown,
    index,
    next,
    accumulator,
    literal: i64,
    condition: bool,
    sum: i64,
    table: []const Id,
};

const Cycle = struct {
    period: i64 = 1,
    delta: i64 = 0,
    largest: u64 = 0,

    // The branch taken at residue r must be the same at r + k*period.
    // Grow the period as new reachable divisors are discovered.
    fn remainder(self: *Cycle, r: i64, d: i64) ?i64 {
        if (d <= 0 or d > 32) return null;
        const old = self.period;
        while (@rem(self.period, d) != 0) {
            self.period += old;
            if (self.period > 32) return null;
        }
        return @rem(r, d);
    }
};

const Loop = struct {
    header: Ir.BlockId,
    index: Id,
    bound: Id,
    field: usize,
    local: Ir.LocalId,
    aliases: []const bool,
    definitions: []const usize,

    fn step(self: Loop, f: Ir.Function, facts: []Fact, cycle: *Cycle, residue: i64) ?i64 {
        var block = f.blocks[self.header].terminator.branch.then_block;
        var contribution: ?i64 = null;
        var stored = false;
        var advanced = false;
        var added = false;
        var budget: usize = 96;
        while (block != self.header) {
            const b = f.blocks[block];
            if (b.instructions.len >= budget) return null;
            budget -= b.instructions.len + 1;
            for (b.instructions) |inst| {
                if (Lists.resultOf(inst)) |id| {
                    if (id == self.index) {
                        if (advanced or inst != .copy or facts[inst.copy.operand] != .next) return null;
                        advanced = true;
                        facts[id] = .unknown;
                        continue;
                    }
                    if (self.definitions[id] != 1) return null;
                    facts[id] = .unknown;
                }
                switch (inst) {
                    .constant_int => |v| {
                        if (f.value_types[v.result] != .int) return null;
                        facts[v.result] = .{ .literal = @bitCast(v.bits) };
                    },
                    .copy => |v| {
                        if (f.value_types[v.result] != .int) return null;
                        facts[v.result] = facts[v.operand];
                    },
                    .binary => |v| {
                        const l = facts[v.left];
                        const r = facts[v.right];
                        if (r != .literal or f.value_types[v.left] != .int or f.value_types[v.right] != .int) return null;
                        facts[v.result] = switch (v.operator) {
                            .remainder => if (l == .index) .{ .literal = cycle.remainder(residue, r.literal) orelse return null } else return null,
                            .equal, .not_equal => if (l == .literal) .{ .condition = (l.literal == r.literal) == (v.operator == .equal) } else return null,
                            .add => if (l == .index and r.literal == 1) .next else if (l == .accumulator and !added) sum: {
                                added = true;
                                break :sum .{ .sum = r.literal };
                            } else return null,
                            else => return null,
                        };
                    },
                    .collection_load => |v| {
                        const table = facts[v.collection];
                        const at = facts[v.index];
                        if (table != .table or at != .literal or at.literal < 0 or at.literal >= table.table.len or f.value_types[v.result] != .int) return null;
                        const item = facts[table.table[@intCast(at.literal)]];
                        if (item != .literal) return null;
                        facts[v.result] = item;
                    },
                    .local_load => |v| {
                        if (v.local == self.local and !stored) facts[v.result] = .accumulator else if (!self.aliases[v.result]) return null;
                    },
                    .field_store => |v| {
                        if (!self.aliases[v.base] or v.field != self.field or contribution != null or facts[v.replacement] != .sum) return null;
                        contribution = facts[v.replacement].sum;
                    },
                    .local_store => |v| {
                        if (v.local != self.local or stored or contribution == null or facts[v.operand] != .sum or facts[v.operand].sum != contribution.?) return null;
                        stored = true;
                    },
                    else => return null,
                }
            }
            block = switch (b.terminator) {
                .jump => |target| target,
                .branch => |br| if (facts[br.condition] == .condition) (if (facts[br.condition].condition) br.then_block else br.else_block) else return null,
                else => return null,
            };
        }
        return if (advanced and stored) contribution else null;
    }
};

pub fn optimize(a: Allocator, program: Ir.Program, f: Ir.Function, init: Ir.Instruction.StructureInit, aliases: []const bool, fields: []const ?Ir.LocalId) !Ir.Function {
    const entry = f.blocks[0];
    if (entry.terminator != .jump or f.value_types.len > 1024) return f;
    const header = entry.terminator.jump;
    const h = f.blocks[header];
    if (h.terminator != .branch or h.instructions.len != 2 or h.instructions[0] != .copy or h.instructions[1] != .binary) return f;
    const read = h.instructions[0].copy;
    const cmp = h.instructions[1].binary;
    if (cmp.operator != .less or cmp.result != h.terminator.branch.condition or cmp.left != read.result or
        cmp.right >= f.parameter_types.len or f.value_types[cmp.right] != .int or f.value_types[read.operand] != .int) return f;
    var field: ?usize = null;
    for (fields, 0..) |home, i| if (home) |id| {
        if (field != null or f.local_types[id] != .int) return f;
        field = i;
    };
    const slot = field orelse return f;
    const defs = try Lists.definitionCounts(a, f, f.blocks);
    defer a.free(defs);
    if (defs[read.operand] != 2 or defs[read.result] != 1 or defs[cmp.result] != 1) return f;
    const loop = Loop{ .header = header, .bound = cmp.right, .index = read.operand, .field = slot, .local = fields[slot].?, .aliases = aliases, .definitions = defs };
    const lengths = try Lists.privateLengths(a, program, f, defs);
    defer a.free(lengths);
    const seeds = try a.alloc(Fact, defs.len);
    defer a.free(seeds);
    @memset(seeds, .unknown);
    for (entry.instructions) |inst| switch (inst) {
        .constant_int => |v| if (defs[v.result] == 1 and f.value_types[v.result] == .int) {
            seeds[v.result] = .{ .literal = @bitCast(v.bits) };
        },
        .list_init => |v| if (lengths[v.result] != null) {
            for (v.values) |item| if (seeds[item] != .literal) return f;
            seeds[v.result] = .{ .table = v.values };
        },
        .field_store => |v| if (aliases[v.base]) return f,
        .copy => |v| if (v.result == loop.index and seeds[v.operand] == .literal and seeds[v.operand].literal == 0) {
            seeds[v.result] = .index;
        },
        else => {},
    };
    const initial = seeds[init.fields[slot]];
    if (initial != .literal or seeds[loop.index] != .index) return f;
    const facts = try a.alloc(Fact, defs.len);
    defer a.free(facts);
    var cycle = Cycle{};
    var r: i64 = 0;
    while (r < cycle.period) : (r += 1) {
        @memcpy(facts, seeds);
        facts[read.result] = .index;
        const amount = loop.step(f, facts, &cycle, r) orelse return f;
        cycle.delta = std.math.add(i64, cycle.delta, amount) catch return f;
        cycle.largest = @max(cycle.largest, @abs(amount));
    }
    // Triangle inequality covers every partial sum, not just the net
    // change. It also bounds the product in the fast path.
    const max: u64 = std.math.maxInt(i64);
    if (@abs(initial.literal) > max or cycle.largest == 0 or cycle.period == 1) return f;
    const limit: i64 = @intCast((max - @abs(initial.literal)) / cycle.largest);
    if (limit < 2 * cycle.period) return f;
    return emit(a, f, loop, cycle, initial.literal, limit);
}

const Builder = struct {
    allocator: Allocator,
    types: std.ArrayList(Ir.Type),
    instructions: std.ArrayList(Ir.Instruction) = .empty,

    fn constant(self: *Builder, n: i64) !Id {
        const id = self.types.items.len;
        try self.types.append(self.allocator, .int);
        try self.instructions.append(self.allocator, .{ .constant_int = .{ .result = id, .bits = @bitCast(n) } });
        return id;
    }
    fn binary(self: *Builder, op: Ir.BinaryOperator, l: Id, r: Id) !Id {
        const id = self.types.items.len;
        try self.types.append(self.allocator, if (op == .less or op == .greater) .bool else .int);
        try self.instructions.append(self.allocator, .{ .binary = .{ .result = id, .operator = op, .left = l, .right = r } });
        return id;
    }
    fn end(self: *Builder, term: Ir.Terminator) !Ir.Block {
        return .{ .instructions = try self.instructions.toOwnedSlice(self.allocator), .terminator = term };
    }
};

// Keep at least one full period. Thus every skipped definition is executed
// again, and the original stores synchronize the object before any observer.
// Both guard failures enter the unchanged loop with its original state.
fn emit(a: Allocator, f: Ir.Function, loop: Loop, cycle: Cycle, initial: i64, limit: i64) !Ir.Function {
    const n = f.blocks.len;
    const blocks = try a.alloc(Ir.Block, n + 3);
    @memcpy(blocks[0..n], f.blocks);
    blocks[0].terminator = .{ .jump = n };
    var b = Builder{ .allocator = a, .types = .empty };
    try b.types.appendSlice(a, f.value_types);
    const small = try b.binary(.less, loop.bound, try b.constant(2 * cycle.period));
    blocks[n] = try b.end(.{ .branch = .{ .condition = small, .then_block = loop.header, .else_block = n + 1 } });
    const large = try b.binary(.greater, loop.bound, try b.constant(limit));
    blocks[n + 1] = try b.end(.{ .branch = .{ .condition = large, .then_block = loop.header, .else_block = n + 2 } });
    const period = try b.constant(cycle.period);
    const rounds = try b.binary(.divide, loop.bound, period);
    const skipped = try b.binary(.subtract, rounds, try b.constant(1));
    const offset = try b.binary(.multiply, skipped, period);
    const change = try b.binary(.multiply, skipped, try b.constant(cycle.delta));
    const total = try b.binary(.add, change, try b.constant(initial));
    try b.instructions.append(a, .{ .local_store = .{ .local = loop.local, .operand = total } });
    try b.instructions.append(a, .{ .copy = .{ .result = loop.index, .operand = offset } });
    blocks[n + 2] = try b.end(.{ .jump = loop.header });
    var result = f;
    result.value_types = try b.types.toOwnedSlice(a);
    result.blocks = blocks;
    return result;
}
