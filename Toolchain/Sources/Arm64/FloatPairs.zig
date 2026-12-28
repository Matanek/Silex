const std = @import("std");
const Machine = @import("Machine.zig");
const MemoryResidence = @import("MemoryResidence.zig");
const ResidenceLiveness = @import("ResidenceLiveness.zig");
const VectorCost = @import("../Optimize/VectorCost.zig");
const Allocator = std.mem.Allocator;
const Interval = ResidenceLiveness.Interval;
const successorLive = ResidenceLiveness.successorLive;
const instructionUses = ResidenceLiveness.instructionUses;
const instructionDefines = ResidenceLiveness.instructionDefines;
const heavierThan = ResidenceLiveness.heavierThan;

pub fn allocate(
    allocator: Allocator,
    function: Machine.Function,
    target: VectorCost.Target,
    float_slots: []const bool,
    residences: []?Machine.FloatLaneResidence,
    registers: []const u5,
    stack_slots: ?[]const bool,
    regional_colors: bool,
) Allocator.Error!void {
    const partners = try allocator.alloc(?Machine.Slot, function.slot_count);
    defer allocator.free(partners);
    @memset(partners, null);
    const memory_slots = try allocator.alloc(bool, function.slot_count);
    defer allocator.free(memory_slots);
    if (stack_slots) |slots| @memcpy(memory_slots, slots) else @memset(memory_slots, false);
    for (function.instructions) |instruction| MemoryResidence.pinFloatLanes(instruction, memory_slots);
    for (memory_slots, 0..) |pinned, slot| if (pinned) {
        partners[slot] = @intCast(slot);
    };
    const planned = try allocator.alloc(bool, function.slot_count);
    defer allocator.free(planned);
    @memset(planned, false);
    const memory_required = MemoryResidence.required(function);

    const eligible_recurrence_slots = try allocator.alloc(bool, function.slot_count);
    defer allocator.free(eligible_recurrence_slots);
    @memset(eligible_recurrence_slots, false);
    for (function.float_lane_groups) |group| {
        if (!group.recurrence or !VectorCost.admitsFloat32Pair(target, group.priority, true, group.in_loop)) continue;
        for (0..group.width) |lane| eligible_recurrence_slots[group.slots[lane]] = true;
    }

    // Keep control-flow recurrences scalar unless they are hot loop-local
    // chains. Those chains are colored with full CFG liveness below.
    for (function.float_lane_groups) |group| {
        if (!group.recurrence) continue;
        for (0..group.width) |lane| {
            const slot = group.slots[lane];
            if (!eligible_recurrence_slots[slot]) partners[slot] = slot;
        }
    }

    // Prefer affinity discovered while scalar values still have their IR
    // identity. ARM64 consumes pairs today; XYZ remains one portable group and
    // is lowered as XY plus a scalar Z until a profitable .4s realization is
    // selected by this backend.
    const rounds: usize = if (memory_required) 2 else 1;
    for (0..rounds) |round| {
        for (function.float_lane_groups) |group| {
            if (!VectorCost.admitsFloat32Group(target, group.priority, group.recurrence, group.in_loop)) continue;
            var lane: usize = 0;
            while (lane + 1 < group.width) : (lane += 2) {
                const first = group.slots[lane];
                const second = group.slots[lane + 1];
                if (float_slots[first] and float_slots[second] and
                    ((partners[first] == null and partners[second] == null) or
                        (rounds == 2 and partners[first] == second and partners[second] == first)))
                {
                    const first_instruction = definingInstruction(function.instructions, first);
                    const second_instruction = definingInstruction(function.instructions, second);
                    if (first_instruction == null or second_instruction == null) {
                        if (!group.recurrence or !recurrenceTransfersPairable(function.instructions, first, second)) continue;
                        pairSlots(partners, first, second);
                        if (group.in_loop and group.priority >= 8) {
                            planned[first] = true;
                            planned[second] = true;
                        }
                        continue;
                    }
                    // In a memory kernel, establish arithmetic dependencies before
                    // copy-only affinities can reserve their operands differently.
                    if (rounds == 2 and round == 0 and
                        (first_instruction.? != .binary or second_instruction.? != .binary or
                            first_instruction.?.binary.type != .float32 or second_instruction.?.binary.type != .float32 or
                            first_instruction.?.binary.operator != second_instruction.?.binary.operator)) continue;
                    // A SIMD arithmetic pair has one opcode in every allocation round.
                    if (first_instruction.? == .binary and second_instruction.? == .binary and
                        first_instruction.?.binary.operator != second_instruction.?.binary.operator) continue;
                    pairSlots(partners, first, second);
                    if (group.in_loop and group.priority >= 8 and
                        (!memory_required or (group.recurrence and first_instruction.? == .binary and
                            second_instruction.? == .binary)))
                    {
                        planned[first] = true;
                        planned[second] = true;
                    }
                    pairDefinitionOperands(
                        function.instructions,
                        partners,
                        first,
                        second,
                        first_instruction.?,
                        second_instruction.?,
                    );
                }
            }
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        for (function.instructions) |instruction| switch (instruction) {
            .copy_range => |copy| {
                var leaf: usize = 0;
                while (leaf + 1 < copy.result.width) : (leaf += 2) {
                    const first_result: Machine.Slot = @intCast(@as(usize, copy.result.start) + leaf);
                    const second_result = first_result + 1;
                    const first_operand: Machine.Slot = @intCast(@as(usize, copy.operand.start) + leaf);
                    const second_operand = first_operand + 1;
                    if (partners[first_result] == null and partners[second_result] == null and
                        partners[first_operand] == second_operand)
                    {
                        pairSlots(partners, first_result, second_result);
                        changed = true;
                    }
                }
            },
            .aggregate_init => |initialization| {
                var result_offset: usize = 0;
                for (initialization.fields) |field| {
                    var leaf: usize = 0;
                    while (leaf + 1 < field.width) : (leaf += 2) {
                        const first_result: Machine.Slot = @intCast(@as(usize, initialization.result.start) + result_offset + leaf);
                        const second_result = first_result + 1;
                        const first_operand: Machine.Slot = @intCast(@as(usize, field.start) + leaf);
                        const second_operand = first_operand + 1;
                        if (partners[first_result] == null and partners[second_result] == null and
                            partners[first_operand] == second_operand)
                        {
                            pairSlots(partners, first_result, second_result);
                            changed = true;
                        }
                    }
                    result_offset += field.width;
                }
            },
            else => {},
        };
        for (function.instructions, 0..) |first_instruction, first_index| {
            const first_result = pairableResult(first_instruction) orelse continue;
            if (!float_slots[first_result] or partners[first_result] != null or
                definingInstruction(function.instructions, first_result) == null) continue;
            const end = @min(function.instructions.len, first_index + 17);
            for (function.instructions[first_index + 1 .. end], first_index + 1..) |second_instruction, second_index| {
                const second_result = pairableResult(second_instruction) orelse continue;
                if (!float_slots[second_result] or partners[second_result] != null or first_result == second_result or
                    definingInstruction(function.instructions, second_result) == null) continue;
                if (!instructionsCanPair(function.instructions, first_index, second_index, first_instruction)) continue;
                if (!definitionsFormFloatPair(first_instruction, second_instruction, partners)) continue;
                if (!binaryOperandsCanBecomeResident(function.instructions, first_instruction, second_instruction, partners)) continue;
                pairSlots(partners, first_result, second_result);
                pairBinaryOperands(function.instructions, partners, first_instruction, second_instruction);
                changed = true;
                break;
            }
        }
    }

    // Operand-tree affinity may reopen a recurrence exclusion. Memory
    // exclusions are mandatory, including when reached through such a tree.
    // Remove both halves before coloring; never let a memory emitter silently
    // read a stack home while the current value exists only in a SIMD lane.
    for (memory_slots, 0..) |pinned, slot| if (pinned) {
        if (partners[slot]) |partner| partners[partner] = null;
        partners[slot] = null;
    };
    // Delayed pair emission must preserve every original scalar use,
    // including in pure aggregate constructors without memory operations.
    pruneEarlyUses(function.instructions, partners, eligible_recurrence_slots);
    // Memory kernels plan only aligned transfer recurrences above. Exclusions
    // have already removed operands that cannot live in a lane; surviving
    // roots may be seeded from scalar snapshots by the encoder.

    var intervals: std.ArrayList(Interval) = .empty;
    defer intervals.deinit(allocator);
    for (partners, 0..) |partner, slot| {
        if (partner == null or partner.? <= slot) continue;
        var first: usize = std.math.maxInt(usize);
        var last: usize = 0;
        var weight: u64 = 0;
        for (function.instructions, 0..) |instruction, index| {
            if (instructionUses(instruction, slot) or instructionDefines(instruction, slot) or
                instructionUses(instruction, partner.?) or instructionDefines(instruction, partner.?))
            {
                first = @min(first, index);
                last = @max(last, index);
                weight += 1;
            }
        }
        if (first != std.math.maxInt(usize)) try intervals.append(allocator, .{
            .slot = @intCast(slot),
            .first = first,
            .last = last,
            .weight = weight,
        });
    }
    const leaders = try allocator.alloc(?u5, function.slot_count);
    defer allocator.free(leaders);
    @memset(leaders, null);
    try allocatePairGraph(
        allocator,
        leaders,
        intervals.items,
        registers,
        partners,
        function.instructions,
        function.slot_count,
        regional_colors,
    );
    for (intervals.items) |interval| if (leaders[interval.slot]) |register| {
        const partner = partners[interval.slot].?;
        residences[interval.slot] = .{ .register = register, .lane = 0, .partner = partner };
        residences[partner] = .{ .register = register, .lane = 1, .partner = interval.slot };
    };
    try pruneUnprofitableFloatPairs(allocator, function.instructions, residences, planned, memory_required);
}

fn recurrenceTransfersPairable(
    instructions: []const Machine.Instruction,
    first: Machine.Slot,
    second: Machine.Slot,
) bool {
    var first_definitions: usize = 0;
    var second_definitions: usize = 0;
    var first_in_block = false;
    var second_in_block = false;
    for (instructions) |instruction| {
        if (instructionDefines(instruction, first)) {
            if (first_in_block or !isPureTransferDefinition(instruction, first)) return false;
            first_in_block = true;
            first_definitions += 1;
        }
        if (instructionDefines(instruction, second)) {
            if (second_in_block or !isPureTransferDefinition(instruction, second)) return false;
            second_in_block = true;
            second_definitions += 1;
        }
        switch (instruction) {
            .jump, .branch, .return_value, .return_void => {
                if (first_in_block != second_in_block) return false;
                first_in_block = false;
                second_in_block = false;
            },
            else => {},
        }
    }
    if (first_in_block != second_in_block) return false;
    return first_definitions > 1 and first_definitions == second_definitions;
}

fn isPureTransferDefinition(instruction: Machine.Instruction, slot: Machine.Slot) bool {
    return switch (instruction) {
        .copy => |copy| copy.result == slot,
        .copy_range => |copy| slot >= copy.result.start and
            slot < @as(usize, copy.result.start) + copy.result.width,
        else => false,
    };
}

fn pruneEarlyUses(
    instructions: []const Machine.Instruction,
    partners: []?Machine.Slot,
    eligible_recurrence_slots: []const bool,
) void {
    for (partners, 0..) |maybe_partner, slot| {
        const partner = maybe_partner orelse continue;
        if (partner <= slot) continue;
        var first: ?usize = null;
        var second: ?usize = null;
        var multiple = false;
        for (instructions, 0..) |instruction, index| {
            if (instructionDefines(instruction, slot)) {
                if (first != null) multiple = true;
                first = index;
            }
            if (instructionDefines(instruction, partner)) {
                if (second != null) multiple = true;
                second = index;
            }
        }
        if (multiple and (!eligible_recurrence_slots[slot] or !eligible_recurrence_slots[partner] or
            !recurrenceTransfersPairable(instructions, @intCast(slot), partner)))
        {
            partners[slot] = null;
            partners[partner] = null;
            continue;
        }
        // Portable affinity can include scalar-only operators such as min/max.
        // Both native emitters defer paired arithmetic and require two
        // matching binary definitions, even when affinity starts at a transfer.
        const definition = if (first) |index| instructions[index] else null;
        const follower = if (second) |index| instructions[index] else null;
        const leader_is_binary = if (definition) |value| value == .binary else false;
        const follower_is_binary = if (follower) |value| value == .binary else false;
        if ((leader_is_binary or follower_is_binary) and
            (!leader_is_binary or !follower_is_binary or
                pairableResult(definition.?) == null or pairableResult(follower.?) == null or
                definition.?.binary.operator != follower.?.binary.operator))
        {
            partners[slot] = null;
            partners[partner] = null;
            continue;
        }
        if (multiple or first == null or second == null) continue;
        const leader = definition.?;
        if (leader != .binary and leader != .copy and leader != .constant_float32) continue;
        // The encoder delays the leader until the follower. A checked load,
        // store or scalar use in between must not observe that uncomputed
        // result. Portable affinity alone does not prove this ordering.
        const definitions_can_pair = first.? < second.? and
            (instructionsCanPair(instructions, first.?, second.?, leader) or
                copySnapshotsFeedDeferredPair(instructions, partners, first.?, second.?, leader));
        if (!definitions_can_pair) {
            partners[slot] = null;
            partners[partner] = null;
        }
    }
}

fn copySnapshotsFeedDeferredPair(
    instructions: []const Machine.Instruction,
    partners: []const ?Machine.Slot,
    first_index: usize,
    second_index: usize,
    definition: Machine.Instruction,
) bool {
    const copy = switch (definition) {
        .copy => |value| value,
        else => return false,
    };
    for (instructions[first_index + 1 .. second_index], first_index + 1..) |instruction, index| {
        switch (instruction) {
            .jump, .branch, .return_value, .return_void => return false,
            else => {},
        }
        if (instructionDefines(instruction, copy.operand) or instructionDefines(instruction, copy.result)) return false;
        if (instructionUses(instruction, copy.result) and
            !deferredPairLeaderUses(instructions, partners, index, second_index, copy.result)) return false;
    }
    return true;
}

fn deferredPairLeaderUses(
    instructions: []const Machine.Instruction,
    partners: []const ?Machine.Slot,
    leader_index: usize,
    after: usize,
    slot: Machine.Slot,
) bool {
    const binary = switch (instructions[leader_index]) {
        .binary => |value| value,
        else => return false,
    };
    if (!instructionUses(instructions[leader_index], slot)) return false;
    const partner = partners[binary.result] orelse return false;
    if (partner <= binary.result) return false;
    const partner_index = definingInstructionIndex(instructions, partner) orelse return false;
    return partner_index > after and
        instructionsCanPair(instructions, leader_index, partner_index, instructions[leader_index]);
}

fn definingInstructionIndex(instructions: []const Machine.Instruction, slot: Machine.Slot) ?usize {
    var result: ?usize = null;
    for (instructions, 0..) |instruction, index| if (instructionDefines(instruction, slot)) {
        if (result != null) return null;
        result = index;
    };
    return result;
}

// The encoder emits a packed operation at its second scalar definition.
// Keep the first operation's inputs alive through that real use, including
// scalar loads between the two halves. Original scalar CFG uses end too soon.
pub fn preserveDeferredOperands(
    instructions: []const Machine.Instruction,
    partners: []const ?Machine.Slot,
    live: []bool,
    slot_count: usize,
) void {
    for (partners, 0..) |maybe_partner, slot| {
        const partner = maybe_partner orelse continue;
        if (partner <= slot) continue;
        const first_index = definingInstructionIndex(instructions, @intCast(slot)) orelse continue;
        const second_index = definingInstructionIndex(instructions, partner) orelse continue;
        if (second_index <= first_index) continue;
        const instruction = instructions[first_index];
        if (instruction == .binary) {
            const value = instruction.binary;
            for (first_index + 1..second_index + 1) |index| {
                live[index * slot_count + value.left] = true;
                live[index * slot_count + value.right] = true;
            }
        } else if (transferOperand(instruction, @intCast(slot))) |operand| {
            // Scalar-to-lane snapshots are emitted immediately; only packed
            // sources can participate in a delayed paired transfer.
            if (partners[operand] == null) continue;
            for (first_index + 1..second_index + 1) |index| {
                live[index * slot_count + operand] = true;
            }
        }
    }
}

fn allocatePairGraph(
    allocator: Allocator,
    leaders: []?u5,
    intervals: []Interval,
    registers: []const u5,
    partners: []const ?Machine.Slot,
    instructions: []const Machine.Instruction,
    slot_count: usize,
    regional_colors: bool,
) Allocator.Error!void {
    // No pair can be colored without an interval. In particular, avoid the
    // instruction-by-slot liveness matrix for functions with no usable pair.
    if (intervals.len == 0) return;

    const components = try allocator.alloc(Machine.Slot, slot_count);
    defer allocator.free(components);
    for (components, 0..) |*component, slot| component.* = @intCast(slot);
    // A copy can occur on only one branch while both values are live on the
    // other. Keep pairs independent; the interference graph still reuses a
    // color when their complete CFG lifetimes do not overlap.

    var component_intervals: std.ArrayList(Interval) = .empty;
    defer component_intervals.deinit(allocator);
    for (intervals) |interval| {
        const component = findPairComponent(components, interval.slot);
        var found = false;
        for (component_intervals.items) |*existing| {
            if (existing.slot != component) continue;
            existing.first = @min(existing.first, interval.first);
            existing.last = @max(existing.last, interval.last);
            existing.weight += interval.weight;
            found = true;
            break;
        }
        if (!found) {
            try component_intervals.append(allocator, .{
                .slot = component,
                .first = interval.first,
                .last = interval.last,
                .weight = interval.weight,
            });
        }
    }
    const live = try allocator.alloc(bool, instructions.len * slot_count);
    defer allocator.free(live);
    @memset(live, false);
    var live_changed = true;
    while (live_changed) {
        live_changed = false;
        var reverse = instructions.len;
        while (reverse != 0) {
            reverse -= 1;
            for (0..slot_count) |slot| {
                // Only paired slots can contribute to a pair component or its
                // call-preservation decision. Other lanes stay false in live.
                if (partners[slot] == null) continue;
                const out = successorLive(instructions, live, slot_count, reverse, slot);
                const value = instructionUses(instructions[reverse], slot) or
                    (out and !instructionDefines(instructions[reverse], slot));
                const at = reverse * slot_count + slot;
                if (live[at] != value) {
                    live[at] = value;
                    live_changed = true;
                }
            }
        }
    }

    preserveDeferredOperands(instructions, partners, live, slot_count);

    // Pairs local to one region may borrow volatile SIMD colors. Pairs live
    // across a call remain constrained to the ABI-preserved v8...v15 bank.
    const preserved = try allocator.alloc(bool, slot_count);
    defer allocator.free(preserved);
    @memset(preserved, false);
    if (regional_colors) {
        for (instructions, 0..) |instruction, index| {
            if (instruction != .call and instruction != .external_call and !MemoryResidence.callsRuntime(instruction)) continue;
            for (0..slot_count) |slot| {
                const partner = partners[slot] orelse continue;
                if (!live[index * slot_count + slot] and
                    !successorLive(instructions, live, slot_count, index, slot)) continue;
                const leader: Machine.Slot = @intCast(@min(slot, @as(usize, partner)));
                preserved[findPairComponent(components, leader)] = true;
            }
        }
    }

    // Conflict queries revisit each instruction for every candidate color.
    // Gather component activity once instead of rescanning every slot inside
    // each query.
    const component_live = try allocator.alloc(bool, instructions.len * slot_count);
    defer allocator.free(component_live);
    const component_defined = try allocator.alloc(bool, instructions.len * slot_count);
    defer allocator.free(component_defined);
    gatherPairComponentActivity(components, partners, instructions, live, component_live, component_defined);

    const component_colors = try allocator.alloc(?u5, slot_count);
    defer allocator.free(component_colors);
    @memset(component_colors, null);
    std.mem.sort(Interval, component_intervals.items, {}, heavierThan);
    for (component_intervals.items) |interval| {
        for (registers) |register| {
            if (preserved[interval.slot] and !(register >= 8 and register < 16)) continue;
            if (pairComponentColorConflicts(
                interval.slot,
                register,
                component_colors,
                component_live,
                component_defined,
                slot_count,
            )) continue;
            component_colors[interval.slot] = register;
            break;
        }
    }
    for (intervals) |interval| leaders[interval.slot] = component_colors[findPairComponent(components, interval.slot)];
}

fn gatherPairComponentActivity(
    components: []const Machine.Slot,
    partners: []const ?Machine.Slot,
    instructions: []const Machine.Instruction,
    live: []const bool,
    component_live: []bool,
    component_defined: []bool,
) void {
    const slot_count = partners.len;
    @memset(component_live, false);
    @memset(component_defined, false);
    for (instructions, 0..) |instruction, index| {
        for (partners, 0..) |maybe_partner, slot| {
            const partner = maybe_partner orelse continue;
            const at = index * slot_count + slot;
            const is_live = live[at];
            const is_defined = instructionDefines(instruction, slot);
            if (!is_live and !is_defined) continue;
            const first = index * slot_count + findPairComponent(components, @intCast(slot));
            const second = index * slot_count + findPairComponent(components, partner);
            if (is_live) {
                component_live[first] = true;
                component_live[second] = true;
            }
            if (is_defined) {
                component_defined[first] = true;
                component_defined[second] = true;
            }
        }
    }
}

fn pairComponentColorConflicts(
    component: Machine.Slot,
    register: u5,
    colors: []const ?u5,
    component_live: []const bool,
    component_defined: []const bool,
    slot_count: usize,
) bool {
    for (colors, 0..) |color, other| {
        if (color == null or color.? != register or other == component) continue;
        for (0..component_live.len / slot_count) |index| {
            const left = index * slot_count + component;
            const right = index * slot_count + other;
            const left_live = component_live[left];
            const right_live = component_live[right];
            if (left_live and right_live) return true;
            if (component_defined[left] and right_live) return true;
            if (component_defined[right] and left_live) return true;
        }
    }
    return false;
}

test "conditional pair transfer retains the previous pair on the other branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const partners = [_]?Machine.Slot{ 1, 0, 3, 2, null, null, null };
    const instructions = [_]Machine.Instruction{
        .{ .constant_float32 = .{ .result = 0, .bits = 0 } },
        .{ .constant_float32 = .{ .result = 1, .bits = 0 } },
        .{ .constant_float32 = .{ .result = 2, .bits = 0 } },
        .{ .constant_float32 = .{ .result = 3, .bits = 0 } },
        .{ .constant_bool = .{ .result = 4, .value = false } },
        .{ .branch = .{ .condition = 4, .then_instruction = 6, .else_instruction = 8 } },
        .{ .copy = .{ .result = 0, .operand = 2 } },
        .{ .copy = .{ .result = 1, .operand = 3 } },
        .{ .binary = .{ .result = 5, .operator = .add, .left = 0, .right = 2, .type = .float32 } },
        .{ .binary = .{ .result = 6, .operator = .add, .left = 1, .right = 3, .type = .float32 } },
        .return_void,
    };
    var intervals = [_]Interval{
        .{ .slot = 0, .first = 0, .last = 8, .weight = 1 },
        .{ .slot = 2, .first = 2, .last = 9, .weight = 1 },
    };
    var leaders = [_]?u5{null} ** partners.len;
    try allocatePairGraph(allocator, &leaders, &intervals, &.{ 16, 17 }, &partners, &instructions, partners.len, false);
    try std.testing.expect(leaders[0] != null);
    try std.testing.expect(leaders[2] != null);
    try std.testing.expect(leaders[0] != leaders[2]);
}

fn findPairComponent(components: []const Machine.Slot, slot: Machine.Slot) Machine.Slot {
    var result = slot;
    while (components[result] != result) result = components[result];
    return result;
}

fn preferredPairSource(
    leader: Machine.Slot,
    follower: Machine.Slot,
    partners: []const ?Machine.Slot,
    instructions: []const Machine.Instruction,
) ?Machine.Slot {
    const first = definingInstruction(instructions, leader) orelse return null;
    const second = definingInstruction(instructions, follower) orelse return null;
    const sources = switch (first) {
        .copy => |left| switch (second) {
            .copy => |right| .{ left.operand, right.operand },
            else => return null,
        },
        .binary => |left| switch (second) {
            .binary => |right| .{ left.left, right.left },
            else => return null,
        },
        else => return null,
    };
    if (sources[0] == sources[1]) return null;
    if (partners[sources[0]] != sources[1]) return null;
    return @min(sources[0], sources[1]);
}

fn pruneUnprofitableFloatPairs(
    allocator: Allocator,
    instructions: []const Machine.Instruction,
    residences: []?Machine.FloatLaneResidence,
    planned: []const bool,
    scalar_copies: bool,
) Allocator.Error!void {
    const required = try allocator.alloc(bool, residences.len);
    defer allocator.free(required);
    @memset(required, false);
    for (planned, 0..) |keep, slot| if (keep and residences[slot] != null) {
        const residence = residences[slot].?;
        if (residence.lane == 0) markPairDependencies(
            instructions,
            residences,
            required,
            @intCast(slot),
            residence.partner,
        );
    };

    var changed = true;
    while (changed) {
        changed = false;
        for (residences, 0..) |residence, slot| {
            if (residence == null or residence.?.lane != 0) continue;
            if (required[slot] and required[residence.?.partner]) continue;
            if (pairDefinitionReady(instructions, residences, @intCast(slot), residence.?.partner, scalar_copies)) continue;
            residences[slot] = null;
            residences[residence.?.partner] = null;
            changed = true;
        }
    }

    for (residences, 0..) |residence, slot| {
        if (residence == null or residence.?.lane != 0) continue;
        const first = definingInstruction(instructions, @intCast(slot)) orelse continue;
        const second = definingInstruction(instructions, residence.?.partner) orelse continue;
        if (first == .binary and second == .binary) {
            if (scalar_copies and
                !pairHasBinaryDependency(instructions, residences, first.binary, second.binary) and
                !pairFeedsAggregateReturn(instructions, @intCast(slot), residence.?.partner)) continue;
            markPairDependencies(instructions, residences, required, @intCast(slot), residence.?.partner);
        }
    }
    for (residences, 0..) |residence, slot| if (residence != null and !required[slot]) {
        residences[slot] = null;
    };
}

fn pairHasBinaryDependency(
    instructions: []const Machine.Instruction,
    residences: []const ?Machine.FloatLaneResidence,
    first: Machine.Instruction.Binary,
    second: Machine.Instruction.Binary,
) bool {
    return pairedOperandsAreBinary(instructions, residences, first.left, second.left) or
        pairedOperandsAreBinary(instructions, residences, first.right, second.right);
}

fn pairedOperandsAreBinary(
    instructions: []const Machine.Instruction,
    residences: []const ?Machine.FloatLaneResidence,
    first: Machine.Slot,
    second: Machine.Slot,
) bool {
    if (first == second) return false;
    const left = residences[first] orelse return false;
    const right = residences[second] orelse return false;
    if (left.register != right.register or left.lane != 0 or right.lane != 1) return false;
    const left_definition = definingInstruction(instructions, first) orelse return false;
    const right_definition = definingInstruction(instructions, second) orelse return false;
    return left_definition == .binary and right_definition == .binary;
}

fn pairFeedsAggregateReturn(
    instructions: []const Machine.Instruction,
    first: Machine.Slot,
    second: Machine.Slot,
) bool {
    for (instructions) |instruction| switch (instruction) {
        .return_value => |value| if (value.aggregate and
            first >= value.start and second >= value.start and
            first < @as(usize, value.start) + value.width and
            second < @as(usize, value.start) + value.width) return true,
        else => {},
    };
    return false;
}
fn pairDefinitionReady(
    instructions: []const Machine.Instruction,
    residences: []const ?Machine.FloatLaneResidence,
    first_slot: Machine.Slot,
    second_slot: Machine.Slot,
    scalar_copies: bool,
) bool {
    const first = definingInstruction(instructions, first_slot);
    const second = definingInstruction(instructions, second_slot);
    if (first == null or second == null) return first == null and second == null;
    return switch (first.?) {
        .binary => |left| switch (second.?) {
            .binary => |right| slotsResidentInOrderOrEqual(residences, left.left, right.left) and
                slotsResidentInOrderOrEqual(residences, left.right, right.right),
            else => false,
        },
        .copy => |left| switch (second.?) {
            .copy => |right| scalar_copies or slotsResidentInOrderOrEqual(residences, left.operand, right.operand),
            else => false,
        },
        .copy_range => |left| switch (second.?) {
            .copy_range => |right| scalar_copies or slotsResidentInOrderOrEqual(
                residences,
                left.operand.start + (first_slot - left.result.start),
                right.operand.start + (second_slot - right.result.start),
            ),
            else => false,
        },
        // Aggregate construction copies each leaf immediately, just like a
        // scalar copy. Memory kernels may seed lanes from those snapshots;
        // their original operands need not already form a SIMD pair.
        .aggregate_init => scalar_copies and second.? == .aggregate_init,
        .collection_load => |left| switch (second.?) {
            .collection_load => |right| left.result.start == right.result.start and left.result.width == right.result.width,
            else => false,
        },
        .constant_float32 => |left| switch (second.?) {
            .constant_float32 => |right| left.bits == right.bits,
            else => false,
        },
        else => false,
    };
}

fn slotsResidentInOrderOrEqual(
    residences: []const ?Machine.FloatLaneResidence,
    first: Machine.Slot,
    second: Machine.Slot,
) bool {
    if (first == second) return true;
    const left = residences[first] orelse return false;
    const right = residences[second] orelse return false;
    return left.register == right.register and left.lane == 0 and right.lane == 1;
}

fn markPairDependencies(
    instructions: []const Machine.Instruction,
    residences: []const ?Machine.FloatLaneResidence,
    required: []bool,
    first_slot: Machine.Slot,
    second_slot: Machine.Slot,
) void {
    if (required[first_slot] and required[second_slot]) return;
    required[first_slot] = true;
    required[second_slot] = true;
    const first = definingInstruction(instructions, first_slot);
    const second = definingInstruction(instructions, second_slot);
    if (first == null or second == null) {
        markTransferDependencies(instructions, residences, required, first_slot, second_slot);
        return;
    }
    switch (first.?) {
        .binary => |left| switch (second.?) {
            .binary => |right| {
                markOperandDependency(instructions, residences, required, left.left, right.left);
                markOperandDependency(instructions, residences, required, left.right, right.right);
            },
            else => {},
        },
        .copy => |left| switch (second.?) {
            .copy => |right| markOperandDependency(instructions, residences, required, left.operand, right.operand),
            else => {},
        },
        .copy_range => |left| switch (second.?) {
            .copy_range => |right| markOperandDependency(
                instructions,
                residences,
                required,
                left.operand.start + (first_slot - left.result.start),
                right.operand.start + (second_slot - right.result.start),
            ),
            else => {},
        },
        else => {},
    }
}

fn markTransferDependencies(
    instructions: []const Machine.Instruction,
    residences: []const ?Machine.FloatLaneResidence,
    required: []bool,
    first_slot: Machine.Slot,
    second_slot: Machine.Slot,
) void {
    var first_operand: ?Machine.Slot = null;
    var second_operand: ?Machine.Slot = null;
    for (instructions) |instruction| {
        if (transferOperand(instruction, first_slot)) |operand| first_operand = operand;
        if (transferOperand(instruction, second_slot)) |operand| second_operand = operand;
        if (first_operand != null and second_operand != null) {
            markOperandDependency(instructions, residences, required, first_operand.?, second_operand.?);
            first_operand = null;
            second_operand = null;
        }
        switch (instruction) {
            .jump, .branch, .return_value, .return_void => {
                first_operand = null;
                second_operand = null;
            },
            else => {},
        }
    }
}

fn transferOperand(instruction: Machine.Instruction, slot: Machine.Slot) ?Machine.Slot {
    return switch (instruction) {
        .copy => |copy| if (copy.result == slot) copy.operand else null,
        .copy_range => |copy| if (slot >= copy.result.start and
            slot < @as(usize, copy.result.start) + copy.result.width)
            copy.operand.start + (slot - copy.result.start)
        else
            null,
        else => null,
    };
}

fn markOperandDependency(
    instructions: []const Machine.Instruction,
    residences: []const ?Machine.FloatLaneResidence,
    required: []bool,
    first: Machine.Slot,
    second: Machine.Slot,
) void {
    if (first == second) return;
    const left = residences[first] orelse return;
    const right = residences[second] orelse return;
    if (left.register != right.register or left.lane != 0 or right.lane != 1) return;
    markPairDependencies(instructions, residences, required, first, second);
}

fn instructionsCanPair(
    instructions: []const Machine.Instruction,
    first_index: usize,
    second_index: usize,
    first: Machine.Instruction,
) bool {
    const values = switch (first) {
        .copy => |value| [_]Machine.Slot{ value.operand, value.result, value.result },
        .constant_float32 => |value| [_]Machine.Slot{ value.result, value.result, value.result },
        .binary => |value| [_]Machine.Slot{ value.left, value.right, value.result },
        else => return false,
    };
    for (instructions[first_index + 1 .. second_index]) |instruction| {
        switch (instruction) {
            .jump, .branch, .return_value, .return_void => return false,
            else => {},
        }
        if (instructionUses(instruction, values[2])) return false;
        if (instructionDefines(instruction, values[0]) or instructionDefines(instruction, values[1])) return false;
    }
    return true;
}

fn pairableResult(instruction: Machine.Instruction) ?Machine.Slot {
    return switch (instruction) {
        .binary => |value| if (value.type == .float32 and switch (value.operator) {
            .add, .subtract, .multiply, .divide => true,
            else => false,
        }) value.result else null,
        else => null,
    };
}

fn pairBinaryOperands(
    instructions: []const Machine.Instruction,
    partners: []?Machine.Slot,
    first: Machine.Instruction,
    second: Machine.Instruction,
) void {
    const left = switch (first) {
        .binary => |value| value,
        else => return,
    };
    const right = switch (second) {
        .binary => |value| value,
        else => return,
    };
    if (left.left != right.left) pairResidentOperandTree(instructions, partners, left.left, right.left);
    if (left.right != right.right) pairResidentOperandTree(instructions, partners, left.right, right.right);
}

fn pairDefinitionOperands(
    instructions: []const Machine.Instruction,
    partners: []?Machine.Slot,
    first_slot: Machine.Slot,
    second_slot: Machine.Slot,
    first: Machine.Instruction,
    second: Machine.Instruction,
) void {
    switch (first) {
        .binary => switch (second) {
            .binary => pairBinaryOperands(instructions, partners, first, second),
            else => {},
        },
        .copy => |left| switch (second) {
            .copy => |right| if (left.operand != right.operand) {
                pairResidentOperandTree(instructions, partners, left.operand, right.operand);
            },
            else => {},
        },
        .copy_range => |left| switch (second) {
            .copy_range => |right| {
                const left_offset = first_slot - left.result.start;
                const right_offset = second_slot - right.result.start;
                pairResidentOperandTree(
                    instructions,
                    partners,
                    left.operand.start + left_offset,
                    right.operand.start + right_offset,
                );
            },
            else => {},
        },
        else => {},
    }
}

fn pairResidentOperandTree(
    instructions: []const Machine.Instruction,
    partners: []?Machine.Slot,
    first: Machine.Slot,
    second: Machine.Slot,
) void {
    if (partners[first] == first) partners[first] = null;
    if (partners[second] == second) partners[second] = null;
    pairSlots(partners, first, second);
    if (partners[first] != second or partners[second] != first) return;
    const first_definition = definingInstruction(instructions, first) orelse return;
    const second_definition = definingInstruction(instructions, second) orelse return;
    switch (first_definition) {
        .copy => |left| switch (second_definition) {
            .copy => |right| if (operandPairCanBecomeResident(instructions, left.operand, right.operand, partners)) {
                pairResidentOperandTree(instructions, partners, left.operand, right.operand);
            },
            else => {},
        },
        .copy_range => |left| switch (second_definition) {
            .copy_range => |right| {
                const left_operand = left.operand.start + (first - left.result.start);
                const right_operand = right.operand.start + (second - right.result.start);
                if (operandPairCanBecomeResident(instructions, left_operand, right_operand, partners)) {
                    pairResidentOperandTree(instructions, partners, left_operand, right_operand);
                }
            },
            else => {},
        },
        else => {},
    }
}

fn binaryOperandsCanBecomeResident(
    instructions: []const Machine.Instruction,
    first: Machine.Instruction,
    second: Machine.Instruction,
    partners: []const ?Machine.Slot,
) bool {
    const left = switch (first) {
        .binary => |value| value,
        else => return true,
    };
    const right = switch (second) {
        .binary => |value| value,
        else => return true,
    };
    return operandPairCanBecomeResident(instructions, left.left, right.left, partners) and
        operandPairCanBecomeResident(instructions, left.right, right.right, partners);
}

fn operandPairCanBecomeResident(
    instructions: []const Machine.Instruction,
    first: Machine.Slot,
    second: Machine.Slot,
    partners: []const ?Machine.Slot,
) bool {
    if (slotsPairedInOrderOrEqual(partners, first, second)) return true;
    if (first == second or partners[first] != null or partners[second] != null) return false;
    const first_definition = definingInstruction(instructions, first);
    const second_definition = definingInstruction(instructions, second);
    if (first_definition == null or second_definition == null) {
        return first_definition == null and second_definition == null and first + 1 == second;
    }
    return switch (first_definition.?) {
        .copy => switch (second_definition.?) {
            .copy => true,
            else => false,
        },
        .copy_range => |left| switch (second_definition.?) {
            .copy_range => |right| blk: {
                const left_operand = left.operand.start + (first - left.result.start);
                const right_operand = right.operand.start + (second - right.result.start);
                break :blk first + 1 == second and left_operand + 1 == right_operand;
            },
            else => false,
        },
        .collection_load => |left| switch (second_definition.?) {
            .collection_load => |right| first + 1 == second and
                left.result.start == right.result.start and left.result.width == right.result.width,
            else => false,
        },
        .constant_float32 => |left| switch (second_definition.?) {
            .constant_float32 => |right| left.bits == right.bits,
            else => false,
        },
        else => false,
    };
}

fn pairSlots(partners: []?Machine.Slot, first: Machine.Slot, second: Machine.Slot) void {
    if (partners[first] != null or partners[second] != null) return;
    partners[first] = second;
    partners[second] = first;
}

fn definingInstruction(instructions: []const Machine.Instruction, slot: Machine.Slot) ?Machine.Instruction {
    var result: ?Machine.Instruction = null;
    for (instructions) |instruction| if (instructionDefines(instruction, slot)) {
        if (result != null) return null;
        result = instruction;
    };
    return result;
}

fn definitionsFormFloatPair(
    first: Machine.Instruction,
    second: Machine.Instruction,
    partners: []const ?Machine.Slot,
) bool {
    return switch (first) {
        .constant_float32 => |left| switch (second) {
            .constant_float32 => |right| left.bits == right.bits,
            else => false,
        },
        .copy => |left| switch (second) {
            .copy => |right| slotsPairedInOrderOrEqual(partners, left.operand, right.operand),
            else => false,
        },
        .binary => |left| switch (second) {
            .binary => |right| left.type == .float32 and right.type == .float32 and
                left.operator == right.operator and
                slotsCompatibleForSlp(partners, left.left, right.left) and
                slotsCompatibleForSlp(partners, left.right, right.right),
            else => false,
        },
        else => false,
    };
}

fn slotsCompatibleForSlp(partners: []const ?Machine.Slot, first: Machine.Slot, second: Machine.Slot) bool {
    return slotsPairedInOrderOrEqual(partners, first, second) or
        (first != second and partners[first] == null and partners[second] == null);
}

fn slotsPairedInOrderOrEqual(partners: []const ?Machine.Slot, first: Machine.Slot, second: Machine.Slot) bool {
    return first == second or (first < second and partners[first] == second);
}

test "portable min max affinities retain both scalar results on each native target" {
    inline for (.{ VectorCost.Target.arm64, VectorCost.Target.x64 }) |target| {
        inline for (.{ Machine.BinaryOperator.minimum, Machine.BinaryOperator.maximum }) |operator| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            const instructions = [_]Machine.Instruction{
                .{ .constant_float32 = .{ .result = 0, .bits = @bitCast(@as(f32, 4)) } },
                .{ .constant_float32 = .{ .result = 1, .bits = @bitCast(@as(f32, 6)) } },
                .{ .constant_float32 = .{ .result = 2, .bits = @bitCast(@as(f32, 0.001)) } },
                .{ .constant_float32 = .{ .result = 3, .bits = @bitCast(@as(f32, 0.001)) } },
                .{ .binary = .{ .result = 4, .operator = operator, .left = 0, .right = 2, .type = .float32 } },
                .{ .binary = .{ .result = 5, .operator = operator, .left = 1, .right = 3, .type = .float32 } },
                .{ .binary = .{ .result = 6, .operator = .add, .left = 4, .right = 5, .type = .float32 } },
                .{ .return_value = .{ .start = 6, .width = 1 } },
            };
            const function: Machine.Function = .{
                .name = "scalar_shadow_extents",
                .parameter_count = 0,
                .return_type = .float32,
                .slot_count = 7,
                .frame_size = try Machine.frameSize(7),
                .instructions = &instructions,
                .float_lane_groups = &.{.{ .slots = .{ 4, 5, 0, 0 }, .width = 2, .priority = 16, .recurrence = false, .in_loop = false }},
            };
            const floats = [_]bool{true} ** 7;
            var lanes = [_]?Machine.FloatLaneResidence{null} ** 7;
            try allocate(allocator, function, target, &floats, &lanes, &.{ 16, 17 }, null, false);
            try std.testing.expectEqual(@as(?Machine.FloatLaneResidence, null), lanes[4]);
            try std.testing.expectEqual(@as(?Machine.FloatLaneResidence, null), lanes[5]);
        }
    }
}

test "copy range affinity computes the relative leaf before adding large slot bases" {
    const instructions = [_]Machine.Instruction{
        .{ .copy_range = .{
            .result = .{ .start = 6000, .width = 2, .aggregate = true },
            .operand = .{ .start = 5000, .width = 2, .aggregate = true },
        } },
    };
    const partners = try std.testing.allocator.alloc(?Machine.Slot, 6002);
    defer std.testing.allocator.free(partners);
    @memset(partners, null);
    try std.testing.expect(operandPairCanBecomeResident(&instructions, 6000, 6001, partners));
    try std.testing.expectEqual(@as(?Machine.Slot, 5001), transferOperand(instructions[0], 6001));
}

test "constant float pairs preserve scalar uses before their follower" {
    const instructions = [_]Machine.Instruction{
        .{ .constant_float32 = .{ .result = 0, .bits = @bitCast(@as(f32, 2)) } },
        .{ .binary = .{ .result = 2, .operator = .multiply, .left = 0, .right = 0, .type = .float32 } },
        .{ .constant_float32 = .{ .result = 1, .bits = @bitCast(@as(f32, 2)) } },
        .{ .binary = .{ .result = 3, .operator = .multiply, .left = 1, .right = 1, .type = .float32 } },
    };
    var partners = [_]?Machine.Slot{ 1, 0, null, null };
    const recurrences = [_]bool{false} ** 4;
    pruneEarlyUses(&instructions, &partners, &recurrences);
    try std.testing.expectEqual(@as(?Machine.Slot, null), partners[0]);
    try std.testing.expectEqual(@as(?Machine.Slot, null), partners[1]);

    // With no intervening use, delaying the leader remains legal.
    const adjacent = [_]Machine.Instruction{ instructions[0], instructions[2], instructions[1], instructions[3] };
    partners = .{ 1, 0, null, null };
    pruneEarlyUses(&adjacent, &partners, &recurrences);
    try std.testing.expectEqual(@as(?Machine.Slot, 1), partners[0]);
    try std.testing.expectEqual(@as(?Machine.Slot, 0), partners[1]);

    // Slot order is not definition order: the encoder still waits for lane 1.
    const reversed = [_]Machine.Instruction{ instructions[2], instructions[0], instructions[1], instructions[3] };
    partners = .{ 1, 0, null, null };
    pruneEarlyUses(&reversed, &partners, &recurrences);
    try std.testing.expectEqual(@as(?Machine.Slot, null), partners[0]);
    try std.testing.expectEqual(@as(?Machine.Slot, null), partners[1]);
}

test "Debug register placement rejects a transfer paired with arithmetic" {
    const instructions = [_]Machine.Instruction{
        .{ .copy = .{ .result = 2, .operand = 0 } },
        .{ .binary = .{ .result = 3, .operator = .add, .left = 0, .right = 1, .type = .float32 } },
        .{ .binary = .{ .result = 4, .operator = .add, .left = 0, .right = 1, .type = .float32 } },
        .{ .binary = .{ .result = 5, .operator = .add, .left = 0, .right = 1, .type = .float32 } },
    };
    var partners = [_]?Machine.Slot{ null, null, 3, 2, 5, 4 };
    const recurrences = [_]bool{false} ** partners.len;
    pruneEarlyUses(&instructions, &partners, &recurrences);
    try std.testing.expectEqualSlices(?Machine.Slot, &.{ null, null, null, null, 5, 4 }, &partners);
}

/// Only ARM64 consumes these colors. Run after pruning but before scalar
/// coloring so that the scalar allocator sees the full shared lifetime.
pub fn coalesceSnapshots(function: Machine.Function, lanes: []?Machine.FloatLaneResidence) void {
    const instructions = function.instructions;
    candidates: for (instructions, 0..) |instruction, start| {
        if (instruction != .copy) continue;
        const copy = instruction.copy;
        const target = lanes[copy.result] orelse continue;
        const source = lanes[copy.operand] orelse continue;
        if (target.lane != 0 or source.lane != 0 or source.register == target.register) continue;
        if (copy.result < function.parameter_count or target.partner < function.parameter_count) continue;
        for (function.parameters) |parameter| {
            if (ResidenceLiveness.spanContains(parameter, copy.result) or
                ResidenceLiveness.spanContains(parameter, target.partner)) continue :candidates;
        }
        if (definingInstructionIndex(instructions, copy.result) != start) continue;
        const next = definingInstructionIndex(instructions, target.partner) orelse continue;
        if (next <= start or instructions[next] != .copy or instructions[next].copy.operand != source.partner) continue;
        const first = singleBinaryUse(instructions, copy.result) orelse continue;
        const last = singleBinaryUse(instructions, target.partner) orelse continue;
        if (first <= start or last <= next or first >= last) continue;
        const left = instructions[first].binary;
        const right = instructions[last].binary;
        const output = lanes[left.result] orelse continue;
        if (output.lane != 0 or output.partner != right.result) continue;
        if (left.type != .float32 or right.type != .float32 or left.operator != right.operator) continue;
        if ((left.left == copy.result) != (right.left == target.partner) or
            (left.right == copy.result) != (right.right == target.partner)) continue;

        // Both the transfer and arithmetic are emitted at their followers.
        // Never bypass another writer of the physical source register, even
        // when its virtual slot differs. No calls or alternate entries.
        for (instructions[start + 1 .. last], start + 1..) |between, index| {
            if (index == first or index == next) continue;
            if (between != .copy) break;
            const written = lanes[between.copy.result] orelse break;
            if (written.register == source.register) break;
        } else {
            if (hasInteriorEntry(instructions, start, last)) continue;
            lanes[copy.result].?.register = source.register;
            lanes[target.partner].?.register = source.register;
        }
    }
}

fn singleBinaryUse(instructions: []const Machine.Instruction, slot: Machine.Slot) ?usize {
    var use: ?usize = null;
    for (instructions, 0..) |instruction, index| {
        if (!instructionUses(instruction, slot)) continue;
        if (use != null or instruction != .binary) return null;
        use = index;
    }
    return use;
}

fn hasInteriorEntry(instructions: []const Machine.Instruction, start: usize, last: usize) bool {
    for (instructions) |instruction| switch (instruction) {
        .jump => |target| if (target > start and target <= last) return true,
        .branch => |branch| {
            if (branch.then_instruction > start and branch.then_instruction <= last) return true;
            if (branch.else_instruction > start and branch.else_instruction <= last) return true;
        },
        else => {},
    };
    return false;
}

test "paired snapshots keep separate colors across clobbers, alternate entries and extra uses" {
    const pair = Machine.FloatLaneResidence;
    const original = [_]?pair{
        .{ .register = 16, .lane = 0, .partner = 1 },
        .{ .register = 16, .lane = 1, .partner = 0 },
        .{ .register = 17, .lane = 0, .partner = 3 },
        .{ .register = 17, .lane = 1, .partner = 2 },
        .{ .register = 18, .lane = 0, .partner = 5 },
        .{ .register = 18, .lane = 1, .partner = 4 },
        .{ .register = 19, .lane = 0, .partner = 7 },
        .{ .register = 19, .lane = 1, .partner = 6 },
    };
    var instructions = [_]Machine.Instruction{
        .{ .copy = .{ .result = 2, .operand = 0 } },
        .{ .copy = .{ .result = 3, .operand = 1 } },
        .{ .binary = .{ .result = 4, .operator = .multiply, .left = 2, .right = 2, .type = .float32 } },
        .{ .copy = .{ .result = 6, .operand = 7 } },
        .{ .binary = .{ .result = 5, .operator = .multiply, .left = 3, .right = 3, .type = .float32 } },
        .return_void,
    };
    const function = Machine.Function{
        .name = "square",
        .parameter_count = 2,
        .return_type = .void,
        .slot_count = original.len,
        .frame_size = try Machine.frameSize(original.len),
        .instructions = &instructions,
    };
    var lanes = original;
    coalesceSnapshots(function, &lanes);
    try std.testing.expectEqual(16, lanes[2].?.register);
    try std.testing.expectEqual(16, lanes[3].?.register);

    lanes = original;
    lanes[6].?.register = 16;
    lanes[7].?.register = 16;
    coalesceSnapshots(function, &lanes);
    try std.testing.expectEqual(17, lanes[2].?.register);

    lanes = original;
    instructions[5] = .{ .jump = 2 };
    coalesceSnapshots(function, &lanes);
    try std.testing.expectEqual(17, lanes[2].?.register);

    instructions[5] = .{ .return_value = .{ .start = 3, .width = 1 } };
    coalesceSnapshots(function, &lanes);
    try std.testing.expectEqual(17, lanes[2].?.register);
}
