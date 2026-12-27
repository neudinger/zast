//! Compiled behavioral, structural, determinism, and OOM tests for the computational evaluator.
//!
//! `generated_evaluator` is the actual host-captured stdout of
//! `examples/computational_evaluator.zig` compiled for the selected target by `build.zig`.
//! `Field17` below is a test-only reference field modulo 17 used solely to verify
//! generated Zig execution semantics; it is not a proof system or cryptographic library.

const std = @import("std");
const evaluator = @import("computational_evaluator");
const generated = @import("generated_evaluator");
const helpers = @import("helpers.zig");
const testing = std.testing;

const modulus: u32 = 17;

/// Local test-only prime field modulo 17 using wide `u32` intermediates.
const Field17 = struct {
    value: u8,

    pub const one: Field17 = .{ .value = 1 };

    pub fn from(raw: u32) Field17 {
        return .{ .value = @intCast(raw % modulus) };
    }

    pub fn mul(left: Field17, right: Field17) Field17 {
        return from(@as(u32, left.value) * @as(u32, right.value));
    }

    pub fn sub(left: Field17, right: Field17) Field17 {
        return from(@as(u32, left.value) + modulus - @as(u32, right.value));
    }
};

// Outside [0, modulus), so any skipped output write always fails assertions.
const sentinel: Field17 = .{ .value = 255 };

fn expectedTransition(cur_val: u8, next_val: u8) u8 {
    const sqr = (@as(u32, cur_val) * cur_val) % modulus;
    return @intCast((@as(u32, next_val) + modulus - sqr) % modulus);
}

fn expectedBit(bit_val: u8) u8 {
    return @intCast((@as(u32, bit_val) * (@as(u32, bit_val) + modulus - 1)) % modulus);
}

fn evalTransition(first: u8, bits: [8]u8, next_val: u8) [9]Field17 {
    var current: [9]Field17 = undefined;
    current[0] = Field17.from(first);
    for (bits, 0..) |bit_val, pos| current[pos + 1] = Field17.from(bit_val);
    const next = [_]Field17{Field17.from(next_val)};
    var constraints: [9]Field17 = @splat(sentinel);
    generated.evaluateTransition(Field17, &current, &next, &constraints);
    return constraints;
}

const expected_source: [:0]const u8 =
    \\pub fn evaluateTransition(comptime Field: type, current: *const [9]Field,
    \\    next: *const [1]Field, constraints: *[9]Field) void {
    \\    const state = current[0];
    \\    const next_value = next[0];
    \\    constraints[0] = Field.sub(next_value, Field.mul(state, state));
    \\    inline for (0..8) |index| {
    \\        const bit = current[index + 1];
    \\        constraints[index + 1] = Field.mul(bit, Field.sub(bit, Field.one));
    \\    }
    \\}
    \\pub fn evaluateGenericBatch(comptime Field: type, reader: anytype, output: []Field) void {
    \\    for (output, 0..) |*slot, index| {
    \\        const sample = reader.get(index);
    \\        slot.* = if (index == 0) sample else Field.sub(sample, reader.get(index - 1));
    \\    }
    \\}
;

test "evaluateTransition matches independent mod-17 reference for all 289 transition pairs" {
    const valid_bits = [_]u8{ 0, 1, 0, 1, 1, 0, 1, 0 };
    var zero_count: usize = 0;

    for (0..modulus) |cur_wide| {
        const cur_val: u8 = @intCast(cur_wide);
        for (0..modulus) |next_wide| {
            const next_val: u8 = @intCast(next_wide);
            const constraints = evalTransition(cur_val, valid_bits, next_val);

            const want = expectedTransition(cur_val, next_val);
            try testing.expectEqual(want, constraints[0].value);
            if (want == 0) {
                const expected_next: u8 = @intCast((cur_wide * cur_wide) % modulus);
                try testing.expectEqual(expected_next, next_val);
                zero_count += 1;
            }
            for (constraints[1..]) |slot| try testing.expectEqual(@as(u8, 0), slot.value);
        }
    }
    // Exactly one valid next value exists for each of the 17 current values.
    try testing.expectEqual(@as(usize, 17), zero_count);
}

test "evaluateTransition checks all 17 values across every bit position" {
    for (0..8) |bit_pos| {
        for (0..modulus) |candidate_wide| {
            const candidate: u8 = @intCast(candidate_wide);
            var bits = [_]u8{ 0, 1, 0, 1, 0, 1, 0, 1 };
            bits[bit_pos] = candidate;
            const constraints = evalTransition(4, bits, 16); // 4^2 mod 17 == 16
            try testing.expectEqual(@as(u8, 0), constraints[0].value);
            for (0..8) |slot_pos| {
                const got = constraints[slot_pos + 1].value;
                try testing.expectEqual(expectedBit(bits[slot_pos]), got);
                const want_zero = if (slot_pos == bit_pos) candidate <= 1 else true;
                try testing.expectEqual(want_zero, got == 0);
            }
        }
    }
}

test "evaluateTransition handles valid bit patterns and simultaneous multi-slot failures" {
    const valid_patterns = [_][8]u8{
        .{ 0, 0, 0, 0, 0, 0, 0, 0 }, .{ 1, 1, 1, 1, 1, 1, 1, 1 },
        .{ 0, 1, 0, 1, 0, 1, 0, 1 }, .{ 1, 0, 1, 0, 1, 0, 1, 0 },
    };
    for (valid_patterns) |pattern| {
        for (evalTransition(3, pattern, 9)) |slot| try testing.expectEqual(@as(u8, 0), slot.value);
    }
    // Simultaneous bad transition (3^2 != 7 mod 17) and multiple non-binary bits.
    const bad_bits = [_]u8{ 2, 0, 5, 1, 16, 0, 9, 1 };
    const constraints = evalTransition(3, bad_bits, 7);
    try testing.expectEqual(expectedTransition(3, 7), constraints[0].value);
    try testing.expect(constraints[0].value != 0);
    for (bad_bits, 0..) |bit_val, pos| {
        try testing.expectEqual(expectedBit(bit_val), constraints[pos + 1].value);
        try testing.expectEqual(bit_val <= 1, constraints[pos + 1].value == 0);
    }
}

test "evaluateGenericBatch executes compiled anytype reader and slice output accurately" {
    const SliceReader = struct {
        samples: []const Field17,
        pub fn get(self: @This(), index: usize) Field17 {
            return self.samples[index];
        }
    };
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "empty", &.{}, &.{} },
        .{ "single", &.{11}, &.{11} },
        .{ "multi", &.{ 5, 12, 3, 3, 16 }, &.{ 5, 7, 8, 0, 13 } },
    };
    for (cases) |case| {
        errdefer std.debug.print("Generic batch case: {s}\n", .{case[0]});
        const len = case[1].len;
        var samples: [5]Field17 = undefined;
        for (case[1], 0..) |raw, pos| samples[pos] = Field17.from(raw);
        var output: [5]Field17 = @splat(sentinel);
        const reader: SliceReader = .{ .samples = samples[0..len] };
        generated.evaluateGenericBatch(Field17, reader, output[0..len]);
        for (case[2], output[0..len]) |want, got| try testing.expectEqual(want, got.value);
        for (output[len..]) |slot| try testing.expectEqual(sentinel, slot);
    }
}

fn renderEval(allocator: std.mem.Allocator) ![]u8 {
    var owned = try evaluator.buildAst(allocator);
    defer owned.deinit(allocator);
    return owned.renderAlloc(allocator);
}

test "computational evaluator generation is deterministic and passes full AST parity" {
    const allocator = testing.allocator;
    var first_owned = try evaluator.buildAst(allocator);
    defer first_owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &first_owned.tree, expected_source);
    const first_render = try first_owned.renderAlloc(allocator);
    defer allocator.free(first_render);
    const second_render = try renderEval(allocator);
    defer allocator.free(second_render);
    try testing.expectEqualStrings(first_render, second_render);
}

fn renderEvaluatorSweep(allocator: std.mem.Allocator) !void {
    allocator.free(try renderEval(allocator));
}

test "computational evaluator generation cleans up on every allocation failure" {
    try helpers.checkAllocationFailures(renderEvaluatorSweep, .{});
}
