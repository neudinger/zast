//! Small JSON-to-Zig example: rendering, escaping, and compiled declarations.
//! `generated_reading` is the example's actual stdout supplied by the build graph.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const example = @import("flatbuf_json");
const generated = @import("generated_reading");
const reflection = @import("reflection");
const helpers = @import("helpers.zig");

fn parseDemoSchema(allocator: Allocator) !std.json.Parsed(example.Schema) {
    return std.json.parseFromSlice(example.Schema, allocator, example.json, .{});
}

fn enumSchema(comptime base: reflection.BaseType, comptime val: ?i64) example.Schema {
    return comptime .{ .objects = &.{}, .enums = &.{.{
        .name = "Status",
        .values = if (val) |num| &.{.{ .name = "Value", .value = num }} else &.{},
        .underlying_type = &.{ .base_type = base },
    }} };
}

fn objSchema(comptime base: reflection.BaseType, comptime default_int: i64) example.Schema {
    return comptime .{ .enums = &.{}, .objects = &.{.{
        .name = "Reading",
        .fields = &.{.{
            .name = "answer",
            .type = &.{ .base_type = base },
            .default_integer = default_int,
        }},
    }} };
}

test "compiler-generated JSON renders the expected enum and struct" {
    const parsed = try parseDemoSchema(testing.allocator);
    defer parsed.deinit();
    try testing.expectEqualStrings("Reading", parsed.value.root_table.?.name);
    try testing.expectEqualStrings("//reading.fbs", parsed.value.fbs_files.?[0].filename);
    try testing.expectEqual(@as(u16, 4), parsed.value.objects[0].fields[0].offset);
    try expectRendering(testing.allocator, parsed.value, example.expected_source);
}

test "generated example declarations compile and preserve defaults and enum values" {
    const reading: generated.Reading = .{};
    try testing.expectEqual(u32, @FieldType(generated.Reading, "answer"));
    try testing.expectEqual(@as(u32, 65), reading.answer);
    try testing.expectEqual(@as(u8, 0), @backingInt(generated.Status.Unknown));
    try testing.expectEqual(@as(u8, 1), @backingInt(generated.Status.Ok));
    try testing.expectEqual(@as(u8, 2), @backingInt(generated.Status.Warning));
    const unnamed: generated.Status = @fromBackingInt(@intCast(255));
    try testing.expectEqual(@as(u8, 255), @backingInt(unnamed));
}

test "JSON example escapes names before creating identifier tokens" {
    try expectRendering(
        testing.allocator,
        .{
            .enums = &.{.{
                .name = "enum",
                .values = &.{.{ .name = "a-b", .value = 1 }},
                .underlying_type = &.{ .base_type = .UByte },
            }},
            .objects = &.{.{
                .name = "struct",
                .fields = &.{.{ .name = "const", .type = &.{ .base_type = .UInt } }},
            }},
        },
        \\pub const @"enum" = enum(u8) { @"a-b" = 1, _, };
        \\pub const @"struct" = struct { @"const": u32 = 0, };
        ,
    );
}

test "JSON example rejects unsupported scalar mappings and out-of-range numbers" {
    const cases = [_]struct { []const u8, anyerror, example.Schema }{
        .{ "unsupported enum backing", error.UnsupportedEnumBacking, enumSchema(.UInt, null) },
        .{ "unsupported field type", error.UnsupportedField, objSchema(.UByte, 0) },
        .{ "enum value -1", error.InvalidEnumValue, enumSchema(.UByte, -1) },
        .{ "enum value 256", error.InvalidEnumValue, enumSchema(.UByte, 256) },
        .{ "default -1", error.InvalidDefault, objSchema(.UInt, -1) },
        .{ "default 2^32", error.InvalidDefault, objSchema(.UInt, 4294967296) },
    };
    for (cases) |case| {
        errdefer std.debug.print("Schema rejection case: {s}\n", .{case[0]});
        try testing.expectError(case[1], example.toAst(testing.allocator, case[2]));
    }
}

test "JSON generation releases every allocation on failure" {
    const parsed = try parseDemoSchema(testing.allocator);
    defer parsed.deinit();
    try helpers.checkAllocationFailures(
        expectRendering,
        .{ parsed.value, example.expected_source },
    );
}

test "empty JSON description emits an empty file" {
    try expectRendering(testing.allocator, .{ .objects = &.{}, .enums = &.{} }, "");
}

fn expectRendering(allocator: Allocator, schema: example.Schema, expected: [:0]const u8) !void {
    var owned = try example.toAst(allocator, schema);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected);
}
