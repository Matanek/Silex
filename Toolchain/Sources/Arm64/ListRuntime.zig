const std = @import("std");
const Ir = @import("../Ir.zig");
const Machine = @import("Machine.zig");
const A64 = @import("Instructions.zig");
const Fixups = @import("Fixups.zig");
const StringRuntime = @import("StringRuntime.zig");
const ExternalCalls = @import("ExternalCalls.zig");
const Allocation = @import("Allocation.zig");
const ResidenceLiveness = @import("ResidenceLiveness.zig");

const Allocator = std.mem.Allocator;
pub const Error = Machine.Error || Allocator.Error || Fixups.Error;
const header_size: u12 = 5 * Machine.slot_size;
const root_count_offset: u12 = Machine.slot_size;
const edge_count_offset: u12 = 2 * Machine.slot_size;
const byte_count_offset: u12 = 3 * Machine.slot_size;
const state_offset: u12 = 4 * Machine.slot_size;
const heap_initial_bytes: u64 = 128;
const linux_page_bytes: u64 = 0x1000;

fn elementStride(width: u12, encoded_stride: u12) u64 {
    return if (encoded_stride != 0) encoded_stride else @as(u64, width) * Machine.slot_size;
}

pub fn emitInit(allocator: Allocator, words: *std.ArrayList(u32), epilogue: *std.ArrayList(Fixups.Local), sites: *std.ArrayList(ExternalCalls.Site), platform: Allocation.Platform, value: Machine.Instruction.ListInit) Error!void {
    const stride = elementStride(value.element_width, value.element_stride);
    const required = header_size + @as(u64, value.values.len) * stride;
    const bytes = @max(required, minimumAllocation(platform));
    try allocate(allocator, words, sites, platform, bytes);
    const failed = words.items.len;
    try words.append(allocator, Allocation.failureBranch(platform));
    try words.append(allocator, A64.moveRegister(.x15, .x0));
    try immediate(allocator, words, .x9, value.values.len);
    try words.append(allocator, A64.store64(.x9, .x15, 0));
    try immediate(allocator, words, .x9, 1);
    try words.append(allocator, A64.store64(.x9, .x15, root_count_offset));
    try immediate(allocator, words, .x9, bytes);
    try words.append(allocator, A64.store64(.x9, .x15, byte_count_offset));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
    for (value.values) |item| {
        for (0..item.width) |leaf| {
            try words.append(allocator, A64.loadStack(.x9, @intCast(@as(usize, item.start) + leaf)));
            if (stride == @as(u64, value.element_width) * 4) {
                try words.append(allocator, A64.store32Offset(.x9, .x14, @intCast(leaf * 4)));
            } else try words.append(allocator, A64.store64(.x9, .x14, @intCast(leaf * Machine.slot_size)));
        }
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, @intCast(stride), true));
    }
    try words.append(allocator, A64.storeStack(.x15, value.result));
    const done = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch19(words.items, failed, words.items.len);
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, done, words.items.len);
}

pub fn emitBytesLiteral(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    data_fixups: *std.ArrayList(Fixups.Data),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    program: Machine.Program,
    value: Machine.Instruction.ConstantBytes,
) Error!void {
    if (value.string >= program.strings.len) return error.InvalidMachineProgram;
    const count = program.strings[value.string].len;
    const bytes = header_size + @as(u64, count) * Machine.slot_size;
    try allocate(allocator, words, sites, platform, bytes);
    const failed = words.items.len;
    try words.append(allocator, Allocation.failureBranch(platform));
    try words.append(allocator, A64.moveRegister(.x15, .x0));
    try immediate(allocator, words, .x11, count);
    try words.append(allocator, A64.store64(.x11, .x15, 0));
    try immediate(allocator, words, .x11, 1);
    try words.append(allocator, A64.store64(.x11, .x15, root_count_offset));
    try immediate(allocator, words, .x11, bytes);
    try words.append(allocator, A64.store64(.x11, .x15, byte_count_offset));
    if (count != 0) {
        try StringRuntime.emitLiteral(allocator, words, data_fixups, value.string, value.result);
        try words.append(allocator, A64.loadStack(.x10, value.result));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, Machine.slot_size, true));
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
        try immediate(allocator, words, .x12, count);
        const loop = words.items.len;
        try words.append(allocator, A64.loadByte(.x9, .x10));
        try words.append(allocator, A64.store64(.x9, .x14, 0));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, 1, true));
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, Machine.slot_size, true));
        try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, false));
        const repeat = words.items.len;
        try words.append(allocator, A64.compareBranchNonZero64(.x12));
        try Fixups.patch19(words.items, repeat, loop);
    }
    try words.append(allocator, A64.storeStack(.x15, value.result));
    const done = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch19(words.items, failed, words.items.len);
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, done, words.items.len);
}

pub fn emitCount(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    value: Machine.Instruction.CollectionCount,
) Error!void {
    if (value.view) {
        try loadValue(allocator, words, function, .x10, value.collection.start + 1);
    } else {
        try loadValue(allocator, words, function, .x9, value.collection.start);
        try words.append(allocator, A64.load64(.x10, .x9, 0));
    }
    try storeValue(allocator, words, function, .x10, value.result);
}

pub fn emitRetain(allocator: Allocator, words: *std.ArrayList(u32), value: Machine.Instruction.ListResource) Error!void {
    try words.append(allocator, A64.loadStack(.x10, value.operand));
    const count_offset: u12 = switch (value.ownership) {
        .root => root_count_offset,
        .edge => edge_count_offset,
    };
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x10, count_offset, true));
    const retry = words.items.len;
    try words.append(allocator, A64.loadAcquireExclusive64(.x9, .x14));
    try words.append(allocator, A64.addSubtractImmediate(.x9, .x9, 1, true));
    try words.append(allocator, A64.storeReleaseExclusive64(.x11, .x9, .x14));
    const conflicted = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero(.x11));
    try Fixups.patch19(words.items, conflicted, retry);
}

pub fn emitDrop(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    value: Machine.Instruction.ListResource,
) Error!void {
    _ = value.deallocate;
    return emitDropSlot(allocator, words, sites, platform, value.operand, value.ownership);
}

fn emitDropSlot(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    slot: Machine.Slot,
    ownership: @import("../Ir.zig").Ownership,
) Error!void {
    try words.append(allocator, A64.loadStack(.x10, slot));
    try emitDropPointer(allocator, words, sites, platform, ownership);
}

fn emitDropPointer(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    ownership: @import("../Ir.zig").Ownership,
) Error!void {
    const count_offset: u12 = switch (ownership) {
        .root => root_count_offset,
        .edge => edge_count_offset,
    };
    const other_offset: u12 = switch (ownership) {
        .root => edge_count_offset,
        .edge => root_count_offset,
    };
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x10, count_offset, true));
    const retry = words.items.len;
    try words.append(allocator, A64.loadAcquireExclusive64(.x9, .x14));
    const already_released = words.items.len;
    try words.append(allocator, A64.compareBranchZero64(.x9));
    try words.append(allocator, A64.addSubtractImmediate(.x9, .x9, 1, false));
    try words.append(allocator, A64.storeReleaseExclusive64(.x11, .x9, .x14));
    const conflicted = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero(.x11));
    try Fixups.patch19(words.items, conflicted, retry);
    try words.append(allocator, A64.load64(.x11, .x10, other_offset));
    try words.append(allocator, A64.addRegisters(.x9, .x9, .x11));
    const still_referenced = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x9));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x10, state_offset, true));
    const claim_retry = words.items.len;
    try words.append(allocator, A64.loadAcquireExclusive64(.x9, .x14));
    try words.append(allocator, A64.moveWideZero64(.x11, 2, 0));
    try words.append(allocator, A64.compareRegisters(.x9, .x11));
    const tracing = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.equal));
    try words.append(allocator, A64.moveWideZero64(.x11, 1, 0));
    try words.append(allocator, A64.compareRegisters(.x9, .x11));
    const already_claimed = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.equal));
    try words.append(allocator, A64.moveWideZero64(.x9, 1, 0));
    try words.append(allocator, A64.storeReleaseExclusive64(.x11, .x9, .x14));
    const claim_conflicted = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero(.x11));
    try Fixups.patch19(words.items, tracing, claim_retry);
    try Fixups.patch19(words.items, claim_conflicted, claim_retry);
    try words.append(allocator, A64.load64(.x1, .x10, byte_count_offset));
    try words.append(allocator, A64.moveRegister(.x0, .x10));
    try Allocation.emitFree(allocator, words, sites, platform);
    const done = words.items.len;
    try Fixups.patch19(words.items, already_released, done);
    try Fixups.patch19(words.items, still_referenced, done);
    try Fixups.patch19(words.items, already_claimed, done);
}

pub fn emitEdit(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    data_fixups: *std.ArrayList(Fixups.Data),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    program: Machine.Program,
    value: Machine.Instruction.ListEdit,
) Error!void {
    const stride = elementStride(value.element_width, value.element_stride);
    const compact_float32 = stride == @as(u64, value.element_width) * 4;
    try words.append(allocator, A64.loadStack(.x10, value.collection));
    try words.append(allocator, A64.load64(.x13, .x10, 0));
    var invalid: ?Bounds = null;
    switch (value.kind) {
        .take => invalid = try boundsDynamic(allocator, words, value.collection, value.index.?),
        .insert => invalid = try insertionBounds(allocator, words, value.index.?),
        .take_first => {
            try words.append(allocator, A64.moveWideZero32(.x9, 0));
            const empty = words.items.len;
            try words.append(allocator, A64.compareBranchZero64(.x13));
            invalid = .{ .negative = empty, .upper = empty };
        },
        .take_last => {
            try words.append(allocator, A64.moveWideZero64(.x9, 1, 0));
            try words.append(allocator, A64.subtractSetFlags(.x9, .x13, .x9));
            const empty = words.items.len;
            try words.append(allocator, A64.conditionalBranch(.less));
            invalid = .{ .negative = empty, .upper = empty };
        },
        else => try words.append(allocator, A64.moveWideZero32(.x9, 0)),
    }
    try words.append(allocator, A64.moveRegister(.x12, .x13));
    switch (value.kind) {
        .append, .prepend, .insert => try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, true)),
        .take, .take_first, .take_last => try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, false)),
        .clear => try words.append(allocator, A64.moveWideZero32(.x12, 0)),
        .reverse => {},
        .append_sequence => {
            if (value.argument_dynamic) {
                try words.append(allocator, A64.loadStack(.x7, value.argument.?.start));
                try words.append(allocator, A64.load64(.x6, .x7, 0));
            } else {
                try words.append(allocator, A64.moveWideZero32(.x7, 0));
                try immediate(allocator, words, .x6, value.argument_count);
            }
            try words.append(allocator, A64.addRegisters(.x12, .x12, .x6));
        },
    }

    var reused: ?usize = null;
    var shared_or_full: [2]usize = undefined;
    if (value.kind == .take_last) {
        // Extract from a unique buffer in place. Shared snapshots keep the copy path.
        try words.append(allocator, A64.load64(.x11, .x10, root_count_offset));
        try words.append(allocator, A64.load64(.x5, .x10, edge_count_offset));
        try words.append(allocator, A64.addRegisters(.x11, .x11, .x5));
        try immediate(allocator, words, .x5, 1);
        try words.append(allocator, A64.compareRegisters(.x11, .x5));
        const shared = words.items.len;
        try words.append(allocator, A64.conditionalBranch(.not_equal));
        if (value.removed) |removed| {
            try words.append(allocator, A64.addSubtractImmediate(.x14, .x10, header_size, true));
            try immediate(allocator, words, .x11, stride);
            try words.append(allocator, A64.multiply(.x5, .x9, .x11));
            try words.append(allocator, A64.addRegisters(.x14, .x14, .x5));
            for (0..removed.width) |leaf| {
                if (compact_float32) {
                    try words.append(allocator, A64.load32Offset(.x5, .x14, @intCast(leaf * 4)));
                } else try words.append(allocator, A64.load64(.x5, .x14, @intCast(leaf * Machine.slot_size)));
                try words.append(allocator, A64.storeStack(.x5, @intCast(@as(usize, removed.start) + leaf)));
            }
        }
        try words.append(allocator, A64.store64(.x12, .x10, 0));
        // The common IR drops the old collection after publishing the result.
        try emitRetain(allocator, words, .{ .operand = value.collection, .ownership = value.ownership });
        try words.append(allocator, A64.storeStack(.x10, value.result));
        reused = words.items.len;
        try words.append(allocator, A64.branch());
        try Fixups.patch19(words.items, shared, words.items.len);
    }
    if (value.kind == .append or value.kind == .clear) {
        try words.append(allocator, A64.load64(.x11, .x10, root_count_offset));
        try words.append(allocator, A64.load64(.x5, .x10, edge_count_offset));
        try words.append(allocator, A64.addRegisters(.x11, .x11, .x5));
        try immediate(allocator, words, .x5, 1);
        try words.append(allocator, A64.compareRegisters(.x11, .x5));
        shared_or_full[0] = words.items.len;
        try words.append(allocator, A64.conditionalBranch(.not_equal));
        try immediate(allocator, words, .x11, stride);
        try words.append(allocator, A64.multiply(.x5, .x12, .x11));
        try words.append(allocator, A64.addSubtractImmediate(.x5, .x5, header_size, true));
        try words.append(allocator, A64.load64(.x11, .x10, byte_count_offset));
        try words.append(allocator, A64.compareRegisters(.x5, .x11));
        shared_or_full[1] = words.items.len;
        try words.append(allocator, A64.conditionalBranch(.higher));
        if (value.kind == .append) {
            try words.append(allocator, A64.addSubtractImmediate(.x14, .x10, header_size, true));
            try immediate(allocator, words, .x11, stride);
            try words.append(allocator, A64.multiply(.x5, .x13, .x11));
            try words.append(allocator, A64.addRegisters(.x14, .x14, .x5));
            for (0..value.argument.?.width) |leaf| {
                try words.append(allocator, A64.loadStack(.x5, @intCast(@as(usize, value.argument.?.start) + leaf)));
                if (compact_float32) {
                    try words.append(allocator, A64.store32Offset(.x5, .x14, @intCast(leaf * 4)));
                } else try words.append(allocator, A64.store64(.x5, .x14, @intCast(leaf * Machine.slot_size)));
            }
        }
        try words.append(allocator, A64.store64(.x12, .x10, 0));
        try words.append(allocator, A64.storeStack(.x10, value.result));
        reused = words.items.len;
        try words.append(allocator, A64.branch());
        for (shared_or_full) |at| try Fixups.patch19(words.items, at, words.items.len);
    }

    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 48, false));
    for ([_]struct { register: A64.Register, offset: u12 }{
        .{ .register = .x10, .offset = 0 }, .{ .register = .x13, .offset = 8 },
        .{ .register = .x9, .offset = 16 }, .{ .register = .x12, .offset = 24 },
        .{ .register = .x7, .offset = 32 }, .{ .register = .x6, .offset = 40 },
    }) |saved| try words.append(allocator, A64.store64(saved.register, .zero_or_sp, saved.offset));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x1, .x12, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x1, .x1, header_size, true));
    try ensureMinimumAllocation(allocator, words, platform, .x1);
    // Keep spare capacity so append-heavy lists grow geometrically instead of
    // issuing one allocation for every element past the initial reservation.
    try words.append(allocator, A64.addRegisters(.x1, .x1, .x1));
    try allocateWithSize(allocator, words, sites, platform);
    const mmap_failed = words.items.len;
    try words.append(allocator, Allocation.failureBranch(platform));
    try words.append(allocator, A64.moveRegister(.x15, .x0));
    for ([_]struct { register: A64.Register, offset: u12 }{
        .{ .register = .x10, .offset = 0 }, .{ .register = .x13, .offset = 8 },
        .{ .register = .x9, .offset = 16 }, .{ .register = .x12, .offset = 24 },
        .{ .register = .x7, .offset = 32 }, .{ .register = .x6, .offset = 40 },
    }) |saved| try words.append(allocator, A64.load64(saved.register, .zero_or_sp, saved.offset));
    try words.append(allocator, A64.store64(.x12, .x15, 0));
    try immediate(allocator, words, .x5, 1);
    try words.append(allocator, A64.store64(.x5, .x15, switch (value.ownership) {
        .root => root_count_offset,
        .edge => edge_count_offset,
    }));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x11, .x12, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, header_size, true));
    try ensureMinimumAllocation(allocator, words, platform, .x11);
    try words.append(allocator, A64.addRegisters(.x11, .x11, .x11));
    try words.append(allocator, A64.store64(.x11, .x15, byte_count_offset));
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));

    switch (value.kind) {
        .clear => {},
        .append => {
            try copyStoredElements(allocator, words, .x13, value.element_width, compact_float32);
        },
        .prepend => {
            try immediate(allocator, words, .x11, stride);
            try words.append(allocator, A64.addRegisters(.x14, .x14, .x11));
            try copyStoredElements(allocator, words, .x13, value.element_width, compact_float32);
        },
        .append_sequence => {
            try copyStoredElements(allocator, words, .x13, value.element_width, compact_float32);
            if (value.argument_dynamic) {
                try words.append(allocator, A64.addSubtractImmediate(.x7, .x7, header_size, true));
                try words.append(allocator, A64.moveRegister(.x10, .x7));
                try copyStoredElements(allocator, words, .x6, value.element_width, compact_float32);
            }
        },
        .insert => {
            try copyStoredElements(allocator, words, .x9, value.element_width, compact_float32);
            try immediate(allocator, words, .x11, stride);
            try words.append(allocator, A64.addRegisters(.x14, .x14, .x11));
            try words.append(allocator, A64.subtractSetFlags(.x13, .x13, .x9));
            try copyStoredElements(allocator, words, .x13, value.element_width, compact_float32);
        },
        .take, .take_first, .take_last => {
            try copyStoredElements(allocator, words, .x9, value.element_width, compact_float32);
            try immediate(allocator, words, .x11, stride);
            try words.append(allocator, A64.addRegisters(.x10, .x10, .x11));
            try words.append(allocator, A64.subtractSetFlags(.x13, .x13, .x9));
            try words.append(allocator, A64.addSubtractImmediate(.x13, .x13, 1, false));
            try copyStoredElements(allocator, words, .x13, value.element_width, compact_float32);
        },
        .reverse => try reverseElements(allocator, words, value.element_width, compact_float32),
    }
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 48, true));

    if (value.kind == .append or value.kind == .prepend or value.kind == .insert) {
        if (value.kind == .prepend) try immediate(allocator, words, .x9, 0);
        if (value.kind == .append) try words.append(allocator, A64.moveRegister(.x9, .x13));
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
        try immediate(allocator, words, .x11, stride);
        try words.append(allocator, A64.multiply(.x9, .x9, .x11));
        try words.append(allocator, A64.addRegisters(.x14, .x14, .x9));
        for (0..value.argument.?.width) |leaf| {
            try words.append(allocator, A64.loadStack(.x12, @intCast(@as(usize, value.argument.?.start) + leaf)));
            if (compact_float32) {
                try words.append(allocator, A64.store32Offset(.x12, .x14, @intCast(leaf * 4)));
            } else try words.append(allocator, A64.store64(.x12, .x14, @intCast(leaf * Machine.slot_size)));
        }
    }
    if (value.kind == .append_sequence and !value.argument_dynamic) {
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
        try immediate(allocator, words, .x11, stride);
        try words.append(allocator, A64.multiply(.x9, .x13, .x11));
        try words.append(allocator, A64.addRegisters(.x14, .x14, .x9));
        for (0..value.argument.?.width) |leaf| {
            try words.append(allocator, A64.loadStack(.x12, @intCast(@as(usize, value.argument.?.start) + leaf)));
            if (compact_float32) {
                try words.append(allocator, A64.store32Offset(.x12, .x14, @intCast(leaf * 4)));
            } else try words.append(allocator, A64.store64(.x12, .x14, @intCast(leaf * Machine.slot_size)));
        }
    }
    if (value.removed) |removed| {
        try words.append(allocator, A64.loadStack(.x10, value.collection));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
        try immediate(allocator, words, .x11, stride);
        try words.append(allocator, A64.multiply(.x9, .x9, .x11));
        try words.append(allocator, A64.addRegisters(.x10, .x10, .x9));
        for (0..removed.width) |leaf| {
            if (compact_float32) {
                try words.append(allocator, A64.load32Offset(.x12, .x10, @intCast(leaf * 4)));
            } else try words.append(allocator, A64.load64(.x12, .x10, @intCast(leaf * Machine.slot_size)));
            try words.append(allocator, A64.storeStack(.x12, @intCast(@as(usize, removed.start) + leaf)));
        }
    }
    try words.append(allocator, A64.storeStack(.x15, value.result));
    if (value.kind == .append or value.kind == .clear) {
        try words.append(allocator, A64.loadStack(.x10, value.collection));
        try emitDropPointer(allocator, words, sites, platform, value.ownership);
    }
    if (value.argument_dynamic and value.argument_transferred) {
        try emitDropSlot(allocator, words, sites, platform, value.argument.?.start, .root);
    }
    const complete = words.items.len;
    if (reused) |at| try Fixups.patch26(words.items, at, complete);
    try words.append(allocator, A64.branch());

    const scratch_failure = words.items.len;
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 48, true));
    try fail(allocator, words, epilogue);
    try Fixups.patch19(words.items, mmap_failed, scratch_failure);
    if (invalid) |bounds| {
        const bounds_failure = words.items.len;
        try Fixups.patch19(words.items, bounds.negative, bounds_failure);
        if (bounds.upper != bounds.negative) try Fixups.patch19(words.items, bounds.upper, bounds_failure);
        try words.append(allocator, A64.storeStack(.x13, value.result));
        try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.header, 2);
        try emitPrintInteger(allocator, words, sites, platform, value.index orelse value.result, 2, false);
        try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.tail, 2);
        try emitPrintInteger(allocator, words, sites, platform, value.result, 2, true);
        try fail(allocator, words, epilogue);
    }
    try Fixups.patch26(words.items, complete, words.items.len);
}

pub fn emitSlice(allocator: Allocator, words: *std.ArrayList(u32), epilogue: *std.ArrayList(Fixups.Local), sites: *std.ArrayList(ExternalCalls.Site), platform: Allocation.Platform, value: Machine.Instruction.CollectionSlice) Error!void {
    const stride = elementStride(value.element_width, value.element_stride);
    const compact_float32 = stride == @as(u64, value.element_width) * 4;
    if (value.view) {
        try words.append(allocator, A64.loadStack(.x10, value.collection.start));
        try words.append(allocator, A64.loadStack(.x13, @intCast(@as(usize, value.collection.start) + 1)));
    } else if (value.dynamic) {
        try words.append(allocator, A64.loadStack(.x10, value.collection.start));
        try words.append(allocator, A64.load64(.x13, .x10, 0));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
    } else {
        try stackAddress(allocator, words, .x10, value.collection.start);
        try immediate(allocator, words, .x13, value.count);
    }
    try words.append(allocator, A64.loadStack(.x9, value.start));
    try normalizeBound(allocator, words, .x9);
    try words.append(allocator, A64.loadStack(.x8, value.end));
    try normalizeBound(allocator, words, .x8);
    try words.append(allocator, A64.moveWideZero32(.x12, 0));
    try words.append(allocator, A64.compareRegisters(.x9, .x8));
    const empty = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    try words.append(allocator, A64.subtractSetFlags(.x12, .x8, .x9));
    try Fixups.patch19(words.items, empty, words.items.len);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, false));
    try words.append(allocator, A64.store64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.store64(.x9, .zero_or_sp, 8));
    try words.append(allocator, A64.store64(.x12, .zero_or_sp, 16));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x1, .x12, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x1, .x1, header_size, true));
    try allocateWithSize(allocator, words, sites, platform);
    const mmap_failed = words.items.len;
    try words.append(allocator, Allocation.failureBranch(platform));
    try words.append(allocator, A64.moveRegister(.x15, .x0));
    try words.append(allocator, A64.load64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.load64(.x9, .zero_or_sp, 8));
    try words.append(allocator, A64.load64(.x13, .zero_or_sp, 16));
    try words.append(allocator, A64.store64(.x13, .x15, 0));
    try immediate(allocator, words, .x11, 1);
    try words.append(allocator, A64.store64(.x11, .x15, root_count_offset));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x11, .x13, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, header_size, true));
    try words.append(allocator, A64.store64(.x11, .x15, byte_count_offset));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x9, .x9, .x11));
    try words.append(allocator, A64.addRegisters(.x10, .x10, .x9));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
    try copyStoredElements(allocator, words, .x13, value.element_width, compact_float32);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    try words.append(allocator, A64.storeStack(.x15, value.result));
    const complete = words.items.len;
    try words.append(allocator, A64.branch());
    const failure = words.items.len;
    try Fixups.patch19(words.items, mmap_failed, failure);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, complete, words.items.len);
}

pub fn emitView(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    value: Machine.Instruction.CollectionView,
) Error!void {
    if (value.reference != null and value.dynamic and !value.source_view) {
        try detachDynamicRoot(
            allocator,
            words,
            epilogue,
            sites,
            platform,
            value.reference.?,
            value.element_width,
            value.element_stride,
            .root,
        );
    }
    if (value.reference) |reference| {
        try words.append(allocator, A64.loadStack(.x10, reference));
        try words.append(allocator, A64.referenceAddress(.x10, .x10));
        if (value.source_view) {
            try words.append(allocator, A64.load64(.x13, .x10, 8));
            try words.append(allocator, A64.load64(.x10, .x10, 0));
        } else if (value.dynamic) {
            try words.append(allocator, A64.load64(.x10, .x10, 0));
            try words.append(allocator, A64.load64(.x13, .x10, 0));
            try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
        } else {
            try immediate(allocator, words, .x13, value.count);
        }
    } else if (value.source_view) {
        try words.append(allocator, A64.loadStack(.x10, value.collection.start));
        try words.append(allocator, A64.loadStack(.x13, @intCast(@as(usize, value.collection.start) + 1)));
    } else if (value.dynamic) {
        try words.append(allocator, A64.loadStack(.x10, value.collection.start));
        try words.append(allocator, A64.load64(.x13, .x10, 0));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
    } else {
        try stackAddress(allocator, words, .x10, value.collection.start);
        try immediate(allocator, words, .x13, value.count);
    }
    try words.append(allocator, A64.loadStack(.x9, value.start));
    try normalizeBound(allocator, words, .x9);
    try words.append(allocator, A64.loadStack(.x8, value.end));
    try normalizeBound(allocator, words, .x8);
    try words.append(allocator, A64.moveWideZero32(.x12, 0));
    try words.append(allocator, A64.compareRegisters(.x9, .x8));
    const empty = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    try words.append(allocator, A64.subtractSetFlags(.x12, .x8, .x9));
    try Fixups.patch19(words.items, empty, words.items.len);
    try immediate(allocator, words, .x11, elementStride(value.element_width, value.element_stride));
    try words.append(allocator, A64.multiply(.x9, .x9, .x11));
    try words.append(allocator, A64.addRegisters(.x10, .x10, .x9));
    try words.append(allocator, A64.storeStack(.x10, value.result.start));
    try words.append(allocator, A64.storeStack(.x12, @intCast(@as(usize, value.result.start) + 1)));
}

fn detachDynamicRoot(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    reference: Machine.Slot,
    element_width: u12,
    element_stride: u12,
    ownership: Ir.Ownership,
) Error!void {
    _ = ownership;
    try words.append(allocator, A64.loadStack(.x10, reference));
    try words.append(allocator, A64.compareRegisters(.x10, .zero_or_sp));
    const edge = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.minus));
    try detachDynamicOwned(allocator, words, epilogue, sites, platform, reference, element_width, element_stride, .root);
    const done = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch19(words.items, edge, words.items.len);
    try detachDynamicOwned(allocator, words, epilogue, sites, platform, reference, element_width, element_stride, .edge);
    try Fixups.patch26(words.items, done, words.items.len);
}

fn detachDynamicOwned(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    reference: Machine.Slot,
    element_width: u12,
    element_stride: u12,
    ownership: Ir.Ownership,
) Error!void {
    const restart = words.items.len;
    try words.append(allocator, A64.loadStack(.x10, reference));
    try words.append(allocator, A64.referenceAddress(.x10, .x10));
    try words.append(allocator, A64.load64(.x14, .x10, 0));
    try words.append(allocator, A64.load64(.x13, .x14, 0));
    try words.append(allocator, A64.load64(.x11, .x14, root_count_offset));
    try words.append(allocator, A64.load64(.x5, .x14, edge_count_offset));
    try words.append(allocator, A64.addRegisters(.x11, .x11, .x5));
    try immediate(allocator, words, .x5, 1);
    try words.append(allocator, A64.compareRegisters(.x11, .x5));
    const unique = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.equal));
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, false));
    try words.append(allocator, A64.store64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.store64(.x14, .zero_or_sp, 8));
    try words.append(allocator, A64.store64(.x13, .zero_or_sp, 16));
    const stride = elementStride(element_width, element_stride);
    const compact_float32 = stride == @as(u64, element_width) * 4;
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x1, .x13, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x1, .x1, header_size, true));
    try allocateWithSize(allocator, words, sites, platform);
    const mmap_failed = words.items.len;
    try words.append(allocator, Allocation.failureBranch(platform));
    try words.append(allocator, A64.moveRegister(.x15, .x0));
    try words.append(allocator, A64.load64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.load64(.x14, .zero_or_sp, 8));
    try words.append(allocator, A64.load64(.x13, .zero_or_sp, 16));
    try words.append(allocator, A64.store64(.x13, .x15, 0));
    try immediate(allocator, words, .x11, 1);
    try words.append(allocator, A64.store64(.x11, .x15, switch (ownership) {
        .root => root_count_offset,
        .edge => edge_count_offset,
    }));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x11, .x13, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, header_size, true));
    try words.append(allocator, A64.store64(.x11, .x15, byte_count_offset));
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x14, header_size, true));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
    try copyStoredElements(allocator, words, .x13, element_width, compact_float32);
    try words.append(allocator, A64.load64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.load64(.x14, .zero_or_sp, 8));
    const publish_retry = words.items.len;
    try words.append(allocator, A64.loadAcquireExclusive64(.x9, .x10));
    try words.append(allocator, A64.compareRegisters(.x9, .x14));
    const publish_lost = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.not_equal));
    try words.append(allocator, A64.storeReleaseExclusive64(.x11, .x15, .x10));
    const publish_conflicted = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero(.x11));
    try Fixups.patch19(words.items, publish_conflicted, publish_retry);
    try words.append(allocator, A64.load64(.x10, .zero_or_sp, 8));
    try emitDropPointer(allocator, words, sites, platform, ownership);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    const complete = words.items.len;
    try words.append(allocator, A64.branch());
    const retry_after_loss = words.items.len;
    try Fixups.patch19(words.items, publish_lost, retry_after_loss);
    try words.append(allocator, A64.clearExclusive());
    try words.append(allocator, A64.moveRegister(.x10, .x15));
    try emitDropPointer(allocator, words, sites, platform, ownership);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    const retry_detach = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch26(words.items, retry_detach, restart);
    const failure = words.items.len;
    try Fixups.patch19(words.items, mmap_failed, failure);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, complete, words.items.len);
    try Fixups.patch19(words.items, unique, words.items.len);
}

fn normalizeBound(allocator: Allocator, words: *std.ArrayList(u32), register: A64.Register) Error!void {
    try words.append(allocator, A64.compareRegisters(register, .zero_or_sp));
    const nonnegative = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    try words.append(allocator, A64.addRegisters(register, register, .x13));
    try Fixups.patch19(words.items, nonnegative, words.items.len);
    try words.append(allocator, A64.compareRegisters(register, .zero_or_sp));
    const not_below = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    try words.append(allocator, A64.moveWideZero32(register, 0));
    try Fixups.patch19(words.items, not_below, words.items.len);
    try words.append(allocator, A64.compareRegisters(register, .x13));
    const not_above = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.less_equal));
    try words.append(allocator, A64.moveRegister(register, .x13));
    try Fixups.patch19(words.items, not_above, words.items.len);
}

fn stackAddress(allocator: Allocator, words: *std.ArrayList(u32), destination: A64.Register, slot: Machine.Slot) Error!void {
    const offset = @as(u64, slot) * Machine.slot_size;
    if (offset <= std.math.maxInt(u12)) return words.append(allocator, A64.addSubtractImmediate(destination, .zero_or_sp, @intCast(offset), true));
    try immediate(allocator, words, .x11, offset);
    try words.append(allocator, A64.addSubtractImmediate(destination, .zero_or_sp, 0, true));
    try words.append(allocator, A64.addRegisters(destination, destination, .x11));
}

fn insertionBounds(allocator: Allocator, words: *std.ArrayList(u32), index: Machine.Slot) Error!Bounds {
    try words.append(allocator, A64.loadStack(.x9, index));
    try words.append(allocator, A64.compareRegisters(.x9, .zero_or_sp));
    const nonnegative = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    try words.append(allocator, A64.addRegisters(.x9, .x9, .x13));
    try Fixups.patch19(words.items, nonnegative, words.items.len);
    try words.append(allocator, A64.compareRegisters(.x9, .zero_or_sp));
    const negative = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.less));
    try words.append(allocator, A64.compareRegisters(.x9, .x13));
    const upper = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater));
    return .{ .negative = negative, .upper = upper };
}

fn copyElements(allocator: Allocator, words: *std.ArrayList(u32), count: A64.Register, width: u12) Error!void {
    try immediate(allocator, words, .x11, width);
    try words.append(allocator, A64.multiply(.x12, count, .x11));
    const empty = words.items.len;
    try words.append(allocator, A64.compareBranchZero64(.x12));
    const loop = words.items.len;
    try words.append(allocator, A64.load64(.x11, .x10, 0));
    try words.append(allocator, A64.store64(.x11, .x14, 0));
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, 8, true));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, 8, true));
    try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, false));
    const repeat = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x12));
    try Fixups.patch19(words.items, repeat, loop);
    try Fixups.patch19(words.items, empty, words.items.len);
}

fn copyStoredElements(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    count: A64.Register,
    width: u12,
    compact_float32: bool,
) Error!void {
    if (!compact_float32) return copyElements(allocator, words, count, width);
    try immediate(allocator, words, .x11, width);
    try words.append(allocator, A64.multiply(.x12, count, .x11));
    const empty = words.items.len;
    try words.append(allocator, A64.compareBranchZero64(.x12));
    const loop = words.items.len;
    try words.append(allocator, A64.load32(.x11, .x10));
    try words.append(allocator, A64.store32(.x11, .x14));
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, 4, true));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, 4, true));
    try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, false));
    const repeat = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x12));
    try Fixups.patch19(words.items, repeat, loop);
    try Fixups.patch19(words.items, empty, words.items.len);
}

fn reverseElements(allocator: Allocator, words: *std.ArrayList(u32), width: u12, compact_float32: bool) Error!void {
    const stride = @as(u64, width) * if (compact_float32) @as(u64, 4) else Machine.slot_size;
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x9, .x13, .x11));
    try words.append(allocator, A64.addRegisters(.x10, .x10, .x9));
    const empty = words.items.len;
    try words.append(allocator, A64.compareBranchZero64(.x13));
    const outer = words.items.len;
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, @intCast(stride), false));
    for (0..width) |leaf| {
        if (compact_float32) {
            try words.append(allocator, A64.load32Offset(.x12, .x10, @intCast(leaf * 4)));
            try words.append(allocator, A64.store32Offset(.x12, .x14, @intCast(leaf * 4)));
        } else {
            try words.append(allocator, A64.load64(.x12, .x10, @intCast(leaf * Machine.slot_size)));
            try words.append(allocator, A64.store64(.x12, .x14, @intCast(leaf * Machine.slot_size)));
        }
    }
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, @intCast(stride), true));
    try words.append(allocator, A64.addSubtractImmediate(.x13, .x13, 1, false));
    const repeat = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x13));
    try Fixups.patch19(words.items, repeat, outer);
    try Fixups.patch19(words.items, empty, words.items.len);
}

pub fn emitLoad(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    data_fixups: *std.ArrayList(Fixups.Data),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    program: Machine.Program,
    function: Machine.Function,
    value: Machine.Instruction.CollectionLoad,
    leaf_count: u12,
) Error!void {
    if (!value.checked) {
        const base = if (value.view)
            try residentOrLoadedValue(allocator, words, function, .x10, value.collection.start)
        else base: {
            try loadValue(allocator, words, function, .x10, value.collection.start);
            try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
            break :base .x10;
        };
        const index = try residentOrLoadedValue(allocator, words, function, .x9, value.index);
        const stride = elementStride(value.result.width, value.element_stride);
        try emitElementAddress(allocator, words, .x10, base, index, stride);
        var leaf: usize = 0;
        if (stride == @as(u64, value.result.width) * 4) {
            leaf = try emitCompactFloatLoads(
                allocator,
                words,
                function,
                value.result,
                .x10,
                0,
                leaf_count,
            );
        } else if (allFloatResident(function, value.result)) {
            leaf = try emitResidentFloatLoads(allocator, words, function, value.result, .x10, 0, leaf_count, stride);
        } else while (leaf < leaf_count) : (leaf += 1) {
            const slot: Machine.Slot = @intCast(@as(usize, value.result.start) + leaf);
            if (!slotHasUse(function.instructions, slot)) continue;
            try words.append(allocator, A64.load64(.x12, .x10, @intCast(leaf * Machine.slot_size)));
            try storeValue(allocator, words, function, .x12, slot);
        }
        if (leaf < leaf_count) {
            const slot: Machine.Slot = @intCast(@as(usize, value.result.start) + leaf);
            if (slotHasUse(function.instructions, slot)) {
                try words.append(allocator, A64.load64(.x12, .x10, @intCast(leaf * Machine.slot_size)));
                try storeValue(allocator, words, function, .x12, slot);
            }
        }
        return;
    }
    const bounds = if (value.view)
        try boundsView(allocator, words, value.collection, value.index)
    else
        try boundsDynamic(allocator, words, value.collection.start, value.index);
    // Zero leaves preserve the checked read's failure path without touching
    // an unobserved aggregate payload. Keep the original stride and count.
    if (leaf_count != 0) {
        if (!value.view) try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
        const stride = elementStride(value.result.width, value.element_stride);
        try addElementOffset(allocator, words, .x10, .x9, stride);
        for (0..leaf_count) |leaf| {
            const slot: Machine.Slot = @intCast(@as(usize, value.result.start) + leaf);
            if (!slotHasUse(function.instructions, slot)) continue;
            if (stride == @as(u64, value.result.width) * 4) {
                try words.append(allocator, A64.load32Offset(.x12, .x10, @intCast(leaf * 4)));
            } else try words.append(allocator, A64.load64(.x12, .x10, @intCast(leaf * Machine.slot_size)));
            if (function.float_register_slots.len != 0 and function.float_register_slots[slot] != null) {
                try words.append(allocator, A64.moveGeneralToFloat(@enumFromInt(function.float_register_slots[slot].?), .x12, true));
            } else try storeValue(allocator, words, function, .x12, slot);
        }
    }
    const complete = words.items.len;
    try words.append(allocator, A64.branch());
    const failure = words.items.len;
    try Fixups.patch19(words.items, bounds.negative, failure);
    try Fixups.patch19(words.items, bounds.upper, failure);
    try words.append(allocator, A64.storeStack(.x13, value.result.start));
    try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.header, 2);
    try emitPrintInteger(allocator, words, sites, platform, value.index, 2, false);
    try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.tail, 2);
    try emitPrintInteger(allocator, words, sites, platform, value.result.start, 2, true);
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, complete, words.items.len);
}

pub fn emitCursorAddress(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    collection: Machine.Span,
    index_slot: Machine.Slot,
    stride: u8,
    cursor: A64.Register,
    end: ?A64.Register,
) Error!void {
    const base = try residentOrLoadedValue(allocator, words, function, cursor, collection.start);
    if (end) |end_register| {
        if (collection.width != 2) return error.InvalidMachineProgram;
        const count = try residentOrLoadedValue(allocator, words, function, .x9, collection.start + 1);
        try emitElementAddress(allocator, words, end_register, base, count, stride);
    }
    const index = try residentOrLoadedValue(allocator, words, function, .x9, index_slot);
    try emitElementAddress(allocator, words, cursor, base, index, stride);
}

pub fn emitCursorLoad(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    value: Machine.Instruction.CollectionLoad,
    leaf_count: u12,
    cursor: A64.Register,
) Error!void {
    const stride = elementStride(value.result.width, value.element_stride);
    if (value.checked or !value.dynamic or !value.view or leaf_count != 2 or
        stride != @as(u64, value.result.width) * 4 or stride > std.math.maxInt(i9))
        return error.InvalidMachineProgram;
    const first = function.float_lane_slots[value.result.start] orelse return error.InvalidMachineProgram;
    const second = function.float_lane_slots[value.result.start + 1] orelse return error.InvalidMachineProgram;
    if (first.register != second.register or first.lane != 0 or second.lane != 1)
        return error.InvalidMachineProgram;
    try words.append(allocator, A64.loadVector64PostIndex(
        @enumFromInt(first.register),
        cursor,
        @intCast(stride),
    ));
}

fn allFloatResident(function: Machine.Function, span: Machine.Span) bool {
    for (0..span.width) |leaf| {
        const slot: Machine.Slot = @intCast(@as(usize, span.start) + leaf);
        if (!slotHasUse(function.instructions, slot)) return false;
        const scalar = function.float_register_slots.len != 0 and function.float_register_slots[slot] != null;
        const lane = function.float_lane_slots.len != 0 and function.float_lane_slots[slot] != null;
        if (!scalar and !lane) return false;
    }
    return true;
}

fn emitCompactFloatLoads(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    span: Machine.Span,
    base: A64.Register,
    first_leaf: usize,
    end_leaf: usize,
) Error!usize {
    var leaf = first_leaf;
    while (leaf < end_leaf) {
        const slot: Machine.Slot = @intCast(@as(usize, span.start) + leaf);
        if (!slotHasUse(function.instructions, slot)) {
            leaf += 1;
            continue;
        }
        if (leaf + 1 < end_leaf and function.float_lane_slots.len != 0) {
            if (function.float_lane_slots[slot]) |first| {
                const second_slot = slot + 1;
                if (slotHasUse(function.instructions, second_slot)) {
                    if (function.float_lane_slots[second_slot]) |second| {
                        if (first.register == second.register and first.lane == 0 and second.lane == 1) {
                            try emitVector64LoadAtOffset(
                                allocator,
                                words,
                                @enumFromInt(first.register),
                                base,
                                leaf * 4,
                            );
                            leaf += 2;
                            continue;
                        }
                    }
                }
            }
        }
        try words.append(allocator, A64.load32Offset(.x12, base, @intCast(leaf * 4)));
        if (function.float_lane_slots.len != 0 and function.float_lane_slots[slot] != null) {
            const residence = function.float_lane_slots[slot].?;
            try words.append(allocator, A64.moveGeneralToFloat(.x9, .x12, false));
            try words.append(allocator, A64.insertFloat32Lane(
                @enumFromInt(residence.register),
                .x9,
                residence.lane,
            ));
        } else try storeValue(allocator, words, function, .x12, slot);
        leaf += 1;
    }
    return leaf;
}

fn slotHasUse(instructions: []const Machine.Instruction, slot: Machine.Slot) bool {
    for (instructions) |instruction| if (ResidenceLiveness.instructionUses(instruction, slot)) return true;
    return false;
}

pub fn emitDeferredLoad(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    value: Machine.Instruction.CollectionLoad,
    first_leaf: u12,
) Error!void {
    if (value.checked or !value.dynamic or first_leaf >= value.result.width) return error.InvalidMachineProgram;
    const base = if (value.view)
        try residentOrLoadedValue(allocator, words, function, .x10, value.collection.start)
    else base: {
        try loadValue(allocator, words, function, .x10, value.collection.start);
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
        break :base .x10;
    };
    const index = try residentOrLoadedValue(allocator, words, function, .x9, value.index);
    const stride = elementStride(value.result.width, value.element_stride);
    try emitElementAddress(allocator, words, .x10, base, index, stride);
    _ = try emitResidentFloatLoads(
        allocator,
        words,
        function,
        value.result,
        .x10,
        first_leaf,
        value.result.width,
        stride,
    );
}

pub fn emitCursorDeferredLoad(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    value: Machine.Instruction.CollectionLoad,
    first_leaf: u12,
    cursor: A64.Register,
) Error!void {
    const stride = elementStride(value.result.width, value.element_stride);
    if (value.checked or !value.dynamic or !value.view or
        first_leaf >= value.result.width or
        stride != @as(u64, value.result.width) * 4) return error.InvalidMachineProgram;
    var leaf: usize = first_leaf;
    while (leaf < value.result.width) {
        const slot: Machine.Slot = @intCast(@as(usize, value.result.start) + leaf);
        const byte_offset = @as(i64, @intCast(leaf)) * 4 - @as(i64, @intCast(stride));
        if (byte_offset < std.math.minInt(i9) or byte_offset > std.math.maxInt(i9))
            return error.InvalidMachineProgram;
        if (leaf + 1 < value.result.width and function.float_lane_slots.len != 0) {
            if (function.float_lane_slots[slot]) |first| {
                const second = function.float_lane_slots[slot + 1] orelse return error.InvalidMachineProgram;
                if (first.register != second.register or first.lane != 0 or second.lane != 1)
                    return error.InvalidMachineProgram;
                try words.append(allocator, A64.loadVector64Unscaled(
                    @enumFromInt(first.register),
                    cursor,
                    @intCast(byte_offset),
                ));
                leaf += 2;
                continue;
            }
        }
        if (function.float_register_slots.len == 0) return error.InvalidMachineProgram;
        const destination: A64.Register = @enumFromInt(function.float_register_slots[slot] orelse
            return error.InvalidMachineProgram);
        try words.append(allocator, A64.loadFloat32Unscaled(destination, cursor, @intCast(byte_offset)));
        leaf += 1;
    }
}

fn emitResidentFloatLoads(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    span: Machine.Span,
    base: A64.Register,
    first_leaf: usize,
    end_leaf: usize,
    stride: u64,
) Error!usize {
    var leaf = first_leaf;
    if (stride == @as(u64, span.width) * 4) {
        return emitCompactFloatLoads(allocator, words, function, span, base, first_leaf, end_leaf);
    }
    while (leaf + 1 < end_leaf) {
        const first_slot: Machine.Slot = @intCast(@as(usize, span.start) + leaf);
        const second_slot: Machine.Slot = first_slot + 1;
        if (function.float_lane_slots.len != 0 and
            (function.float_lane_slots[first_slot] != null or function.float_lane_slots[second_slot] != null)) break;
        const first: A64.Register = @enumFromInt(function.float_register_slots[first_slot].?);
        const second: A64.Register = @enumFromInt(function.float_register_slots[second_slot].?);
        const byte_offset = leaf * Machine.slot_size;
        if (first == second or byte_offset > 504) break;
        try words.append(allocator, A64.loadFloat64Pair(first, second, base, @intCast(byte_offset)));
        leaf += 2;
    }
    while (leaf < end_leaf) : (leaf += 1) {
        const slot: Machine.Slot = @intCast(@as(usize, span.start) + leaf);
        if (function.float_lane_slots.len != 0) if (function.float_lane_slots[slot]) |lane| {
            // Wide list storage still holds one float32 per eight-byte cell.
            // Load the low word and insert it without clobbering the other lane.
            try words.append(allocator, A64.load32Offset(.x12, base, @intCast(leaf * Machine.slot_size)));
            try words.append(allocator, A64.moveGeneralToFloat(.x9, .x12, false));
            try words.append(allocator, A64.insertFloat32Lane(@enumFromInt(lane.register), .x9, lane.lane));
            continue;
        };
        const destination: A64.Register = @enumFromInt(function.float_register_slots[slot].?);
        // Wide cells may contain float64. Preserve the complete cell, as the
        // paired path does; compact float32 storage is handled above.
        try words.append(allocator, A64.loadVector64(destination, base, @intCast(leaf * Machine.slot_size)));
    }
    return leaf;
}

fn emitVector64LoadAtOffset(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    destination: A64.Register,
    base: A64.Register,
    byte_offset: usize,
) Error!void {
    if (byte_offset % 8 == 0 and byte_offset <= std.math.maxInt(u15)) {
        try words.append(allocator, A64.loadVector64(destination, base, @intCast(byte_offset)));
        return;
    }
    if (byte_offset <= std.math.maxInt(i9)) {
        try words.append(allocator, A64.loadVector64Unscaled(destination, base, @intCast(byte_offset)));
        return;
    }
    try immediate(allocator, words, .x14, byte_offset);
    try words.append(allocator, A64.addRegisters(.x14, base, .x14));
    try words.append(allocator, A64.loadVector64(destination, .x14, 0));
}

fn addElementOffset(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    base: A64.Register,
    index: A64.Register,
    byte_width: u64,
) Error!void {
    if (std.math.isPowerOfTwo(byte_width)) {
        try words.append(allocator, A64.addShiftedRegisters(
            base,
            base,
            index,
            @intCast(std.math.log2_int(u64, byte_width)),
        ));
        return;
    }
    try immediate(allocator, words, .x11, byte_width);
    try words.append(allocator, A64.multiplyAdd(base, index, .x11, base));
}

fn emitElementAddress(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    destination: A64.Register,
    base: A64.Register,
    index: A64.Register,
    byte_width: u64,
) Error!void {
    if (std.math.isPowerOfTwo(byte_width)) {
        try words.append(allocator, A64.addShiftedRegisters(
            destination,
            base,
            index,
            @intCast(std.math.log2_int(u64, byte_width)),
        ));
        return;
    }
    try immediate(allocator, words, .x11, byte_width);
    try words.append(allocator, A64.multiplyAdd(destination, index, .x11, base));
}

fn residentOrLoadedValue(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    fallback: A64.Register,
    slot: Machine.Slot,
) Allocator.Error!A64.Register {
    if (function.register_slots.len != 0) if (function.register_slots[slot]) |number| {
        return @enumFromInt(number);
    };
    try words.append(allocator, A64.loadStack(fallback, slot));
    return fallback;
}

fn loadValue(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    destination: A64.Register,
    slot: Machine.Slot,
) Allocator.Error!void {
    if (function.register_slots.len != 0) if (function.register_slots[slot]) |number| {
        const source: A64.Register = @enumFromInt(number);
        if (source != destination) try words.append(allocator, A64.moveRegister(destination, source));
        return;
    };
    try words.append(allocator, A64.loadStack(destination, slot));
}

fn storeValue(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    function: Machine.Function,
    source: A64.Register,
    slot: Machine.Slot,
) Allocator.Error!void {
    // A partially resident aggregate takes this scalar fallback even when
    // individual fields share a SIMD register. Preserve its other lane.
    if (function.float_lane_slots.len != 0) if (function.float_lane_slots[slot]) |lane| {
        try words.append(allocator, A64.moveGeneralToFloat(.x9, source, false));
        try words.append(allocator, A64.insertFloat32Lane(@enumFromInt(lane.register), .x9, lane.lane));
        return;
    };
    if (function.float_register_slots.len != 0) if (function.float_register_slots[slot]) |number| {
        const destination: A64.Register = @enumFromInt(number);
        try words.append(allocator, A64.moveGeneralToFloat(destination, source, false));
        return;
    };
    if (function.register_slots.len != 0) if (function.register_slots[slot]) |number| {
        const destination: A64.Register = @enumFromInt(number);
        if (source != destination) try words.append(allocator, A64.moveRegister(destination, source));
        return;
    };
    try words.append(allocator, A64.storeStack(source, slot));
}

pub fn emitReference(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    data_fixups: *std.ArrayList(Fixups.Data),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    program: Machine.Program,
    function: Machine.Function,
    value: Machine.Instruction.CollectionReference,
    cursor: bool,
    failures: *std.ArrayList(CollectionFailure),
) Error!void {
    if (value.view) {
        if (cursor) {
            if (!value.checked) return error.InvalidMachineProgram;
            const count = try residentOrLoadedValue(allocator, words, function, .x13, value.collection.start + 1);
            const index = try residentOrLoadedValue(allocator, words, function, .x9, value.index);
            try words.append(allocator, A64.compareRegisters(index, count));
            const upper = words.items.len;
            try words.append(allocator, A64.conditionalBranch(.greater_equal));
            try failures.append(allocator, .{
                .bounds = .{ .negative = upper, .upper = upper },
                .index = value.index,
                .header = value.header,
                .tail = value.tail,
            });
            return;
        }
        const base = try residentOrLoadedValue(allocator, words, function, .x10, value.collection.start);
        const count = try residentOrLoadedValue(allocator, words, function, .x13, value.collection.start + 1);
        const resident_index: ?A64.Register = if (function.register_slots.len != 0)
            if (function.register_slots[value.index]) |number| @enumFromInt(number) else null
        else
            null;
        const resident_result: ?A64.Register = if (function.register_slots.len != 0)
            if (function.register_slots[value.result]) |number| @enumFromInt(number) else null
        else
            null;
        if (value.checked and resident_index != null and resident_result != null) {
            const index = resident_index.?;
            const destination = resident_result.?;
            try words.append(allocator, A64.compareRegisters(index, .zero_or_sp));
            const nonnegative = words.items.len;
            try words.append(allocator, A64.conditionalBranch(.greater_equal));

            try words.append(allocator, A64.addRegisters(.x9, index, count));
            const negative_bounds = try boundsWithNormalizedIndexRegister(allocator, words, count);
            try emitElementAddress(
                allocator,
                words,
                destination,
                base,
                .x9,
                elementStride(value.element_width, value.element_stride),
            );
            const complete = words.items.len;
            try words.append(allocator, A64.branch());

            try Fixups.patch19(words.items, nonnegative, words.items.len);
            try words.append(allocator, A64.compareRegisters(index, count));
            const positive_upper = words.items.len;
            try words.append(allocator, A64.conditionalBranch(.greater_equal));
            try emitElementAddress(
                allocator,
                words,
                destination,
                base,
                index,
                elementStride(value.element_width, value.element_stride),
            );
            try Fixups.patch26(words.items, complete, words.items.len);
            try failures.append(allocator, .{
                .bounds = negative_bounds,
                .index = value.index,
                .header = value.header,
                .tail = value.tail,
            });
            try failures.append(allocator, .{
                .bounds = .{ .negative = positive_upper, .upper = positive_upper },
                .index = value.index,
                .header = value.header,
                .tail = value.tail,
            });
            return;
        }
        try loadValue(allocator, words, function, .x9, value.index);
        try words.append(allocator, A64.compareRegisters(.x9, .zero_or_sp));
        const nonnegative = words.items.len;
        try words.append(allocator, A64.conditionalBranch(.greater_equal));
        try words.append(allocator, A64.addRegisters(.x9, .x9, count));
        try Fixups.patch19(words.items, nonnegative, words.items.len);
        const bounds: ?Bounds = if (value.checked)
            try boundsWithNormalizedIndexRegister(allocator, words, count)
        else
            null;
        const destination: A64.Register = if (function.register_slots.len != 0)
            if (function.register_slots[value.result]) |number| @enumFromInt(number) else .x10
        else
            .x10;
        try emitElementAddress(
            allocator,
            words,
            destination,
            base,
            .x9,
            elementStride(value.element_width, value.element_stride),
        );
        try storeValue(allocator, words, function, destination, value.result);
        if (bounds == null) return;
        try failures.append(allocator, .{
            .bounds = bounds.?,
            .index = value.index,
            .header = value.header,
            .tail = value.tail,
        });
        return;
    }
    if (value.reference != null and !value.view) {
        try detachDynamicRoot(
            allocator,
            words,
            epilogue,
            sites,
            platform,
            value.reference.?,
            value.element_width,
            value.element_stride,
            value.ownership,
        );
    }
    const bounds: ?Bounds = if (value.reference) |reference|
        try boundsDynamicReference(allocator, words, reference, value.index)
    else
        try boundsDynamic(allocator, words, value.collection.start, value.index);
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
    try immediate(allocator, words, .x11, elementStride(value.element_width, value.element_stride));
    try words.append(allocator, A64.multiply(.x9, .x9, .x11));
    try words.append(allocator, A64.addRegisters(.x10, .x10, .x9));
    if (value.reference) |reference| {
        try words.append(allocator, A64.loadStack(.x11, reference));
        try words.append(allocator, A64.compareRegisters(.x11, .zero_or_sp));
        const root = words.items.len;
        try words.append(allocator, A64.conditionalBranch(.plus));
        try words.append(allocator, A64.referenceEdge(.x10, .x10));
        try Fixups.patch19(words.items, root, words.items.len);
    } else if (value.ownership == .edge) try words.append(allocator, A64.referenceEdge(.x10, .x10));
    try words.append(allocator, A64.storeStack(.x10, value.result));
    if (bounds == null) return;
    const complete = words.items.len;
    try words.append(allocator, A64.branch());
    const failure = words.items.len;
    try Fixups.patch19(words.items, bounds.?.negative, failure);
    try Fixups.patch19(words.items, bounds.?.upper, failure);
    try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.header, 2);
    try emitPrintInteger(allocator, words, sites, platform, value.index, 2, false);
    try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.tail, 2);
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, complete, words.items.len);
}

pub fn emitReplace(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    data_fixups: *std.ArrayList(Fixups.Data),
    epilogue: *std.ArrayList(Fixups.Local),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    program: Machine.Program,
    value: Machine.Instruction.CollectionReplace,
) Error!void {
    const stride = elementStride(value.replacement.width, value.element_stride);
    const compact_float32 = stride == @as(u64, value.replacement.width) * 4;
    const bounds: ?Bounds = if (value.view) view: {
        try loadAndNormalizeViewIndex(allocator, words, value.collection, value.index);
        break :view if (value.checked) try boundsWithNormalizedIndex(allocator, words) else null;
    } else dynamic: {
        try words.append(allocator, A64.loadStack(.x10, value.collection.start));
        try words.append(allocator, A64.load64(.x13, .x10, 0));
        try normalizeWithLoadedCollection(allocator, words, value.index);
        break :dynamic if (value.checked) try boundsWithNormalizedIndex(allocator, words) else null;
    };
    if (value.view) {
        try immediate(allocator, words, .x11, stride);
        try words.append(allocator, A64.multiply(.x9, .x9, .x11));
        try words.append(allocator, A64.addRegisters(.x10, .x10, .x9));
        try copyReplacementToAddress(allocator, words, value.replacement, .x10, compact_float32);
        for (0..2) |slot| {
            try words.append(allocator, A64.loadStack(.x12, @intCast(@as(usize, value.collection.start) + slot)));
            try words.append(allocator, A64.storeStack(.x12, @intCast(@as(usize, value.result.start) + slot)));
        }
        if (bounds == null) return;
        const complete = words.items.len;
        try words.append(allocator, A64.branch());
        const failure = words.items.len;
        try Fixups.patch19(words.items, bounds.?.negative, failure);
        try Fixups.patch19(words.items, bounds.?.upper, failure);
        try words.append(allocator, A64.storeStack(.x13, value.result.start));
        try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.header, 2);
        try emitPrintInteger(allocator, words, sites, platform, value.index, 2, false);
        try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.tail, 2);
        try emitPrintInteger(allocator, words, sites, platform, value.result.start, 2, true);
        try fail(allocator, words, epilogue);
        try Fixups.patch26(words.items, complete, words.items.len);
        return;
    }

    // Preserve value semantics for shared lists, but mutate unique storage in
    // place. Indexed writes are commonly used to fill scratch buffers; copying
    // the complete list for every element turns those linear passes into O(n²).
    try words.append(allocator, A64.load64(.x11, .x10, root_count_offset));
    try words.append(allocator, A64.load64(.x5, .x10, edge_count_offset));
    try words.append(allocator, A64.addRegisters(.x11, .x11, .x5));
    try immediate(allocator, words, .x5, 1);
    try words.append(allocator, A64.compareRegisters(.x11, .x5));
    const shared = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.not_equal));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x10, header_size, true));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x5, .x9, .x11));
    try words.append(allocator, A64.addRegisters(.x14, .x14, .x5));
    try copyReplacementToAddress(allocator, words, value.replacement, .x14, compact_float32);
    try words.append(allocator, A64.storeStack(.x10, value.result.start));
    const reused = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch19(words.items, shared, words.items.len);

    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, false));
    try words.append(allocator, A64.store64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.store64(.x13, .zero_or_sp, 8));
    try words.append(allocator, A64.store64(.x9, .zero_or_sp, 16));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x1, .x13, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x1, .x1, header_size, true));
    try allocateWithSize(allocator, words, sites, platform);
    const mmap_failed = words.items.len;
    try words.append(allocator, Allocation.failureBranch(platform));
    try words.append(allocator, A64.moveRegister(.x15, .x0));
    try words.append(allocator, A64.load64(.x10, .zero_or_sp, 0));
    try words.append(allocator, A64.load64(.x13, .zero_or_sp, 8));
    try words.append(allocator, A64.load64(.x9, .zero_or_sp, 16));
    try words.append(allocator, A64.store64(.x13, .x15, 0));
    try immediate(allocator, words, .x11, 1);
    try words.append(allocator, A64.store64(.x11, .x15, switch (value.ownership) {
        .root => root_count_offset,
        .edge => edge_count_offset,
    }));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x11, .x13, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, header_size, true));
    try words.append(allocator, A64.store64(.x11, .x15, byte_count_offset));
    try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, header_size, true));
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
    try immediate(allocator, words, .x11, if (compact_float32) @as(u64, value.replacement.width) else value.replacement.width);
    try words.append(allocator, A64.multiply(.x12, .x13, .x11));
    const copy_done = words.items.len;
    try words.append(allocator, A64.compareBranchZero64(.x12));
    const copy_loop = words.items.len;
    if (compact_float32) {
        try words.append(allocator, A64.load32(.x11, .x10));
        try words.append(allocator, A64.store32(.x11, .x14));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, 4, true));
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, 4, true));
    } else {
        try words.append(allocator, A64.load64(.x11, .x10, 0));
        try words.append(allocator, A64.store64(.x11, .x14, 0));
        try words.append(allocator, A64.addSubtractImmediate(.x10, .x10, 8, true));
        try words.append(allocator, A64.addSubtractImmediate(.x14, .x14, 8, true));
    }
    try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, false));
    const repeat = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x12));
    try Fixups.patch19(words.items, repeat, copy_loop);
    try Fixups.patch19(words.items, copy_done, words.items.len);
    try words.append(allocator, A64.addSubtractImmediate(.x14, .x15, header_size, true));
    try immediate(allocator, words, .x11, stride);
    try words.append(allocator, A64.multiply(.x9, .x9, .x11));
    try words.append(allocator, A64.addRegisters(.x14, .x14, .x9));
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    try copyReplacementToAddress(allocator, words, value.replacement, .x14, compact_float32);
    try words.append(allocator, A64.storeStack(.x15, value.result.start));
    try emitDropSlot(allocator, words, sites, platform, value.collection.start, value.ownership);
    const complete = words.items.len;
    try Fixups.patch26(words.items, reused, complete);
    try words.append(allocator, A64.branch());

    const scratch_failure = words.items.len;
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
    try fail(allocator, words, epilogue);
    try Fixups.patch19(words.items, mmap_failed, scratch_failure);

    if (bounds == null) {
        try Fixups.patch26(words.items, complete, words.items.len);
        return;
    }

    const bounds_failure = words.items.len;
    try Fixups.patch19(words.items, bounds.?.negative, bounds_failure);
    try Fixups.patch19(words.items, bounds.?.upper, bounds_failure);
    try words.append(allocator, A64.storeStack(.x13, value.result.start));
    try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.header, 2);
    try emitPrintInteger(allocator, words, sites, platform, value.index, 2, false);
    try StringRuntime.emitWriteStatic(allocator, words, data_fixups, sites, platform, program, value.tail, 2);
    try emitPrintInteger(allocator, words, sites, platform, value.result.start, 2, true);
    try fail(allocator, words, epilogue);
    try Fixups.patch26(words.items, complete, words.items.len);
}

fn copyReplacementToAddress(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    replacement: Machine.Span,
    destination: A64.Register,
    compact_float32: bool,
) Error!void {
    if (compact_float32 or replacement.width > 64) {
        for (0..replacement.width) |leaf| {
            try words.append(allocator, A64.loadStack(.x12, @intCast(@as(usize, replacement.start) + leaf)));
            if (compact_float32) {
                try words.append(allocator, A64.store32Offset(.x12, destination, @intCast(leaf * 4)));
            } else try words.append(allocator, A64.store64(.x12, destination, @intCast(leaf * Machine.slot_size)));
        }
        return;
    }
    // The address has consumed the index and stride. Reuse only reserved
    // scratch x9/x11: x5/x6 may still hold live view descriptors.
    try stackAddress(allocator, words, .x12, replacement.start);
    // View replacement is compatible with register residence: x0...x8 may
    // still hold live values. Use only reserved scratch registers for copies.
    var leaf: usize = 0;
    while (leaf + 1 < replacement.width) : (leaf += 2) {
        const byte_offset: u9 = @intCast(leaf * Machine.slot_size);
        try words.append(allocator, A64.load64Pair(.x9, .x11, .x12, byte_offset));
        try words.append(allocator, A64.store64Pair(.x9, .x11, destination, byte_offset));
    }
    if (leaf < replacement.width) {
        const byte_offset: u12 = @intCast(leaf * Machine.slot_size);
        try words.append(allocator, A64.load64(.x9, .x12, byte_offset));
        try words.append(allocator, A64.store64(.x9, destination, byte_offset));
    }
}

pub const Bounds = struct { negative: usize, upper: usize };
pub const CollectionFailure = struct {
    bounds: Bounds,
    index: Machine.Slot,
    header: usize,
    tail: usize,
};
fn boundsView(allocator: Allocator, words: *std.ArrayList(u32), collection: Machine.Span, index: Machine.Slot) Error!Bounds {
    try loadAndNormalizeViewIndex(allocator, words, collection, index);
    return boundsWithNormalizedIndex(allocator, words);
}

fn loadAndNormalizeViewIndex(allocator: Allocator, words: *std.ArrayList(u32), collection: Machine.Span, index: Machine.Slot) Error!void {
    try words.append(allocator, A64.loadStack(.x10, collection.start));
    try words.append(allocator, A64.loadStack(.x13, @intCast(@as(usize, collection.start) + 1)));
    try normalizeWithLoadedCollection(allocator, words, index);
}

fn boundsDynamic(allocator: Allocator, words: *std.ArrayList(u32), collection: Machine.Slot, index: Machine.Slot) Error!Bounds {
    try words.append(allocator, A64.loadStack(.x10, collection));
    try words.append(allocator, A64.load64(.x13, .x10, 0));
    return boundsWithLoadedCollection(allocator, words, index);
}

fn boundsDynamicReference(allocator: Allocator, words: *std.ArrayList(u32), reference: Machine.Slot, index: Machine.Slot) Error!Bounds {
    try words.append(allocator, A64.loadStack(.x10, reference));
    try words.append(allocator, A64.referenceAddress(.x10, .x10));
    try words.append(allocator, A64.load64(.x10, .x10, 0));
    try words.append(allocator, A64.load64(.x13, .x10, 0));
    return boundsWithLoadedCollection(allocator, words, index);
}

fn boundsWithLoadedCollection(allocator: Allocator, words: *std.ArrayList(u32), index: Machine.Slot) Error!Bounds {
    try normalizeWithLoadedCollection(allocator, words, index);
    return boundsWithNormalizedIndex(allocator, words);
}

fn normalizeWithLoadedCollection(allocator: Allocator, words: *std.ArrayList(u32), index: Machine.Slot) Error!void {
    try words.append(allocator, A64.loadStack(.x9, index));
    try words.append(allocator, A64.compareRegisters(.x9, .zero_or_sp));
    const nonnegative = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    try words.append(allocator, A64.addRegisters(.x9, .x9, .x13));
    try Fixups.patch19(words.items, nonnegative, words.items.len);
}

fn boundsWithNormalizedIndex(allocator: Allocator, words: *std.ArrayList(u32)) Error!Bounds {
    return boundsWithNormalizedIndexRegister(allocator, words, .x13);
}

fn boundsWithNormalizedIndexRegister(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    count: A64.Register,
) Error!Bounds {
    try words.append(allocator, A64.compareRegisters(.x9, .zero_or_sp));
    const negative = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.less));
    try words.append(allocator, A64.compareRegisters(.x9, count));
    const upper = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.greater_equal));
    return .{ .negative = negative, .upper = upper };
}

fn allocate(allocator: Allocator, words: *std.ArrayList(u32), sites: *std.ArrayList(ExternalCalls.Site), platform: Allocation.Platform, bytes: u64) Error!void {
    try immediate(allocator, words, .x1, bytes);
    return allocateWithSize(allocator, words, sites, platform);
}

fn allocateWithSize(allocator: Allocator, words: *std.ArrayList(u32), sites: *std.ArrayList(ExternalCalls.Site), platform: Allocation.Platform) Error!void {
    try Allocation.emit(allocator, words, sites, platform);
}

fn fail(allocator: Allocator, words: *std.ArrayList(u32), epilogue: *std.ArrayList(Fixups.Local)) Error!void {
    try words.append(allocator, A64.moveWideZero32(.x8, @intFromEnum(Machine.Status.runtime_failure)));
    try Fixups.appendLocal(allocator, words, epilogue, A64.branch(), .imm26);
}

fn immediate(allocator: Allocator, words: *std.ArrayList(u32), register: A64.Register, value: u64) Error!void {
    try words.append(allocator, A64.moveWideZero64(register, @truncate(value), 0));
    if (value >> 16 != 0) try words.append(allocator, A64.moveWideKeep64(register, @truncate(value >> 16), 1));
    if (value >> 32 != 0) try words.append(allocator, A64.moveWideKeep64(register, @truncate(value >> 32), 2));
    if (value >> 48 != 0) try words.append(allocator, A64.moveWideKeep64(register, @truncate(value >> 48), 3));
}

fn minimumAllocation(platform: Allocation.Platform) u64 {
    return switch (platform) {
        .darwin, .windows => heap_initial_bytes,
        .linux => linux_page_bytes,
    };
}

fn ensureMinimumAllocation(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    platform: Allocation.Platform,
    register: A64.Register,
) Error!void {
    try immediate(allocator, words, .x5, minimumAllocation(platform));
    try words.append(allocator, A64.compareRegisters(register, .x5));
    const sufficient = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.carry_set));
    try words.append(allocator, A64.moveRegister(register, .x5));
    try Fixups.patch19(words.items, sufficient, words.items.len);
}

fn emitPrintInteger(
    allocator: Allocator,
    words: *std.ArrayList(u32),
    sites: *std.ArrayList(ExternalCalls.Site),
    platform: Allocation.Platform,
    slot: Machine.Slot,
    descriptor: u16,
    newline: bool,
) Error!void {
    try words.append(allocator, A64.loadStack(.x9, slot));
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, false));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .zero_or_sp, if (newline) 31 else 32, true));
    if (newline) {
        try words.append(allocator, A64.moveWideZero32(.x10, '\n'));
        try words.append(allocator, A64.storeByte(.x10, .x11));
    }
    try words.append(allocator, A64.moveWideZero32(.x12, @intFromBool(newline)));
    const nonzero = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x9));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, 1, false));
    try words.append(allocator, A64.moveWideZero32(.x10, '0'));
    try words.append(allocator, A64.storeByte(.x10, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, true));
    const zero_finished = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch19(words.items, nonzero, words.items.len);
    try words.append(allocator, A64.moveWideZero32(.x3, 0));
    try words.append(allocator, A64.compareRegisters(.x9, .zero_or_sp));
    const already_negative = words.items.len;
    try words.append(allocator, A64.conditionalBranch(.less));
    try words.append(allocator, A64.subtractSetFlags(.x9, .zero_or_sp, .x9));
    const sign_ready = words.items.len;
    try words.append(allocator, A64.branch());
    try Fixups.patch19(words.items, already_negative, words.items.len);
    try words.append(allocator, A64.moveWideZero32(.x3, 1));
    try Fixups.patch26(words.items, sign_ready, words.items.len);
    const loop = words.items.len;
    try words.append(allocator, A64.moveWideZero32(.x10, 10));
    try words.append(allocator, A64.signedDivide(.x4, .x9, .x10));
    try words.append(allocator, A64.multiplySubtract(.x5, .x4, .x10, .x9));
    try words.append(allocator, A64.moveWideZero32(.x6, '0'));
    try words.append(allocator, A64.subtractSetFlags(.x6, .x6, .x5));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, 1, false));
    try words.append(allocator, A64.storeByte(.x6, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, true));
    try words.append(allocator, A64.moveRegister(.x9, .x4));
    const repeat = words.items.len;
    try words.append(allocator, A64.compareBranchNonZero64(.x9));
    try Fixups.patch19(words.items, repeat, loop);
    const unsigned = words.items.len;
    try words.append(allocator, A64.compareBranchZero(.x3));
    try words.append(allocator, A64.addSubtractImmediate(.x11, .x11, 1, false));
    try words.append(allocator, A64.moveWideZero32(.x10, '-'));
    try words.append(allocator, A64.storeByte(.x10, .x11));
    try words.append(allocator, A64.addSubtractImmediate(.x12, .x12, 1, true));
    try Fixups.patch19(words.items, unsigned, words.items.len);
    try Fixups.patch26(words.items, zero_finished, words.items.len);
    try words.append(allocator, A64.moveWideZero32(.x0, descriptor));
    try words.append(allocator, A64.moveRegister(.x1, .x11));
    try words.append(allocator, A64.moveRegister(.x2, .x12));
    try StringRuntime.emitWrite(allocator, words, sites, platform);
    try words.append(allocator, A64.addSubtractImmediate(.zero_or_sp, .zero_or_sp, 32, true));
}

test "form fixed collection addresses beyond the immediate range from sp" {
    var words: std.ArrayList(u32) = .empty;
    defer words.deinit(std.testing.allocator);

    try stackAddress(std.testing.allocator, &words, .x10, 512);

    try std.testing.expect(words.items.len >= 3);
    try std.testing.expectEqual(
        A64.addSubtractImmediate(.x10, .zero_or_sp, 0, true),
        words.items[words.items.len - 2],
    );
    try std.testing.expectEqual(
        A64.addRegisters(.x10, .x10, .x11),
        words.items[words.items.len - 1],
    );
}

test "load compact SIMD pairs at their exact unaligned field offset" {
    var words: std.ArrayList(u32) = .empty;
    defer words.deinit(std.testing.allocator);

    try emitVector64LoadAtOffset(std.testing.allocator, &words, .x19, .x10, 12);

    try std.testing.expectEqualSlices(u32, &.{
        A64.loadVector64Unscaled(.x19, .x10, 12),
    }, words.items);
}

test "copy slot aggregates to collection storage with paired transfers" {
    var words: std.ArrayList(u32) = .empty;
    defer words.deinit(std.testing.allocator);

    try copyReplacementToAddress(
        std.testing.allocator,
        &words,
        .{ .start = 242, .width = 4, .aggregate = true },
        .x10,
        false,
    );

    try std.testing.expectEqualSlices(u32, &.{
        A64.addSubtractImmediate(.x12, .zero_or_sp, 242 * Machine.slot_size, true),
        A64.load64Pair(.x9, .x11, .x12, 0),
        A64.store64Pair(.x9, .x11, .x10, 0),
        A64.load64Pair(.x9, .x11, .x12, 2 * Machine.slot_size),
        A64.store64Pair(.x9, .x11, .x10, 2 * Machine.slot_size),
    }, words.items);
}

test "small list reservation follows the allocator rather than the host page size" {
    inline for (.{ Allocation.Platform.darwin, Allocation.Platform.windows, Allocation.Platform.linux }) |platform| {
        var words: std.ArrayList(u32) = .empty;
        defer words.deinit(std.testing.allocator);
        var epilogue: std.ArrayList(Fixups.Local) = .empty;
        defer epilogue.deinit(std.testing.allocator);
        var sites: std.ArrayList(ExternalCalls.Site) = .empty;
        defer sites.deinit(std.testing.allocator);
        try emitInit(std.testing.allocator, &words, &epilogue, &sites, platform, .{
            .result = 0,
            .element_width = 1,
            .values = &.{},
        });
        const expected: u16 = if (platform == .linux) 4096 else 128;
        try std.testing.expectEqual(A64.moveWideZero64(.x1, expected, 0), words.items[0]);
        try std.testing.expectEqual(@as(u64, expected), minimumAllocation(platform));
    }
}
