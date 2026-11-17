const std = @import("std");
const Ir = @import("../Ir.zig");
const Types = @import("../Types.zig");
const Ast = @import("../Ast.zig");

pub const LexicalBorrow = struct {
    root: []const u8,
    mode: Ast.Parameter.Mode,
};

pub const Binding = struct {
    borrow_lifetime: ?usize = null,
    nominal_receiver: bool = false,
    owned_receiver: bool = false,
    name: []const u8,
    type: Types.Type,
    value: ?Ir.ValueId = null,
    local: ?Ir.LocalId = null,
    global: ?usize = null,
    reference: ?Ir.ValueId = null,
    mutable: bool = false,
    parameter: bool = false,
    parameter_mode: Ast.Parameter.Mode = .value,
    borrowed_root: ?[]const u8 = null,
    borrowed_mode: Ast.Parameter.Mode = .value,
    available: bool = true,
    refined_type: ?Types.Type = null,
    refined_value: ?Ir.ValueId = null,
    lexical_captures: bool = false,
    lexical_borrows: []const LexicalBorrow = &.{},
};

pub const TypedValue = struct {
    type: Types.Type,
    value: Ir.ValueId,
    transferred: bool = false,
    borrowed_root: ?[]const u8 = null,
    borrowed_mode: Ast.Parameter.Mode = .value,
    reference: ?Ir.ValueId = null,
    lexical_captures: bool = false,
    lexical_borrows: []const LexicalBorrow = &.{},
};

pub const ConstantSlot = struct {
    emitted: bool = false,
    instruction: ?*Ir.Instruction = null,
};

pub const BlockBuilder = struct {
    instructions: std.ArrayList(Ir.Instruction) = .empty,
    instruction_positions: std.ArrayList(?@import("../Source.zig").Position) = .empty,
    terminator: ?Ir.Terminator = null,
    terminator_position: ?@import("../Source.zig").Position = null,
    deferred_constants: std.ArrayList(DeferredConstant) = .empty,

    const DeferredConstant = struct {
        index: usize,
        slot: *ConstantSlot,
    };

    pub fn deferConstant(self: *BlockBuilder, allocator: std.mem.Allocator, index: usize, slot: *ConstantSlot) !void {
        try self.deferred_constants.append(allocator, .{ .index = index, .slot = slot });
        slot.emitted = true;
    }

    pub fn finishInstructions(self: *BlockBuilder, allocator: std.mem.Allocator) ![]Ir.Instruction {
        const instructions = try self.instructions.toOwnedSlice(allocator);
        for (self.deferred_constants.items) |constant| constant.slot.instruction = &instructions[constant.index];
        self.deferred_constants.deinit(allocator);
        return instructions;
    }
};

test "deferred constants refer to final instruction storage" {
    const allocator = std.testing.allocator;
    var block: BlockBuilder = .{};
    var slot: ConstantSlot = .{};
    try block.instructions.append(allocator, .{ .constant_str = .{ .result = 0, .value = "" } });
    try block.deferConstant(allocator, 0, &slot);
    for (1..64) |index| {
        try block.instructions.append(allocator, .{ .constant_int = .{ .result = index, .bits = index } });
    }
    const instructions = try block.finishInstructions(allocator);
    defer allocator.free(instructions);
    try std.testing.expect(slot.emitted);
    slot.instruction.?.constant_str.value = "resolved";
    try std.testing.expectEqualStrings("resolved", instructions[0].constant_str.value);
}

pub const LoopContext = struct {
    continue_block: Ir.BlockId,
    break_block: Ir.BlockId,
    availability_count: usize = 0,
    drop_binding_count: usize = 0,
    header_availability: []const bool = &.{},
    break_availabilities: std.ArrayList([]const bool) = .empty,
    mutex_depth: usize = 0,
};

pub const MutatingReturnContext = struct {
    structure_index: usize,
    flat: usize,
    self_local: Ir.LocalId,
};

pub const FunctionBuilder = struct {
    next_borrow_lifetime: usize = 0,
    borrow_origins: std.ArrayList(Ir.BorrowOrigin) = .empty,
    borrow_ends: std.ArrayList(Ir.BorrowEnd) = .empty,
    return_type: ?Types.Type = null,
    mutating_return: ?MutatingReturnContext = null,
    value_types: std.ArrayList(Types.Type) = .empty,
    local_types: std.ArrayList(Types.Type) = .empty,
    blocks: std.ArrayList(BlockBuilder) = .empty,
    current_block: Ir.BlockId = 0,
    bindings: std.ArrayList(Binding) = .empty,
    loops: std.ArrayList(LoopContext) = .empty,
    mutex_depth: usize = 0,
    current_position: ?@import("../Source.zig").Position = null,
};
