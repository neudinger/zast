//! Original JSON schema playground. Run with `zig build run-json-schema`.
//! This demonstrates enums, fields, and methods from a small reflection input.

const std = @import("std");
const reflection = @import("reflection");
const zast = @import("zast");

const demo_json =
    \\{
    \\  "objects": [{
    \\    "name": "Reading",
    \\    "fields": [{
    \\      "name": "answer",
    \\      "type": {"base_type": "UInt"},
    \\      "default_integer": 65
    \\    }]
    \\  }],
    \\  "enums": [{
    \\    "name": "Status",
    \\    "values": [
    \\      {"name": "Unknown", "value": 0},
    \\      {"name": "Ok", "value": 1},
    \\      {"name": "Warning", "value": 2}
    \\    ],
    \\    "underlying_type": {
    \\      "base_type": "UByte"
    \\    }
    \\  }]
    \\}
;

fn fieldMem(name: []const u8, typ: ?zast.Expression, val: ?zast.Expression) zast.Container.Member {
    return .{ .field = .{ .name = name, .type_expression = typ, .value = val } };
}

fn retU32Fn(comptime digits: []const u8) zast.FunctionDeclaration {
    return .{
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .expression = .{ .@"return" = &.{ .integer_literal = digits } } },
        } },
    };
}

/// Generate UByte enums, a tagged union example, and structs with UInt fields.
/// Declaration descriptions use a temporary arena; returned `OwnedAst` uses allocator.
fn toAst(allocator: std.mem.Allocator, schema: reflection.Schema) !zast.AstContext.OwnedAst {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const desc = arena.allocator();

    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    const basic_enum: zast.Container = .{
        .kind = .{ .@"enum" = .{} },
        .members = &.{ fieldMem("unknown", null, null), fieldMem("ok", null, null) },
    };
    const one: zast.Expression = .{ .integer_literal = "1" };
    const shifted: zast.Expression = .{
        .binary = .{ .operator = .shl, .left = &one, .right = &.{ .integer_literal = "4" } },
    };
    const demo_containers = [_]struct { []const u8, zast.Container }{
        .{ "Status", basic_enum },
        .{ "enumName0", basic_enum },
        .{ "ComputedStatus", .{
            .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "i16" } } },
            .members = &.{
                fieldMem("negative", null, .{
                    .unary = .{ .operator = .negation, .operand = &one },
                }),
                fieldMem("flag", null, shifted),
                fieldMem("negative_flag", null, .{
                    .unary = .{ .operator = .negation, .operand = &shifted },
                }),
            },
        } },
        .{ "enumName1", .{ .kind = .{ .@"enum" = .{} } } },
        .{ "enumName", basic_enum },
        .{ "Payload", .{
            .kind = .{ .@"union" = .inferred },
            .members = &.{
                fieldMem("none", null, null),
                fieldMem("number", .{ .identifier = "u32" }, null),
                fieldMem("boolean", .{ .identifier = "bool" }, null),
            },
        } },
    };
    for (demo_containers) |entry| try context.emitChecked(allocator, &entry[1], entry[0], .public);

    for (schema.enums) |schema_enum| {
        if (schema_enum.is_union or schema_enum.underlying_type.base_type != .UByte)
            return error.UnsupportedEnum;
        const members = try desc.alloc(zast.Container.Member, schema_enum.values.len);
        for (schema_enum.values, members) |enum_value, *member| {
            const val = std.math.cast(u8, enum_value.value) orelse return error.InvalidEnumValue;
            member.* = fieldMem(enum_value.name, null, try zast.Literal.uint(desc, .decimal, val));
        }
        // No unnamed values remain when all 256 u8 values have names.
        try context.emitChecked(allocator, zast.Container{
            .kind = .{ .@"enum" = .{
                .backing_type = .{ .identifier = "u8" },
                .non_exhaustive = members.len < 256,
            } },
            .members = members,
        }, schema_enum.name, .public);
    }

    const answer_method = comptime retU32Fn("84");
    for (schema.objects) |object| {
        if (object.is_struct) return error.UnsupportedStructLayout;
        const members = try desc.alloc(zast.Container.Member, object.fields.len + 1);
        for (object.fields, members[0..object.fields.len]) |field, *member| {
            if (field.type.base_type != .UInt or field.type.index != -1 or
                field.optional or field.deprecated or field.required or field.offset64)
                return error.UnsupportedField;
            const default_val = std.math.cast(u32, field.default_integer) orelse
                return error.InvalidDefault;
            member.* = fieldMem(
                field.name,
                .{ .identifier = "u32" },
                try zast.Literal.uint(desc, .decimal, default_val),
            );
        }
        members[object.fields.len] = .{ .function = .{
            .name = "answerFunc",
            .declaration = &answer_method,
            .visibility = .public,
        } };
        const name = try zast.Identifier.escape(desc, object.name, .{});
        try context.emitChecked(allocator, zast.Container{
            .kind = .{ .@"struct" = .{} },
            .members = members,
        }, name, .public);
    }

    try context.emitChecked(allocator, comptime retU32Fn("42"), "answer", .public);
    return context.finishOwned(allocator);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const parsed = try std.json.parseFromSlice(reflection.Schema, allocator, demo_json, .{});
    // The parsed value owns the borrowed JSON strings and slices.
    defer parsed.deinit();

    var owned = try toAst(allocator, parsed.value);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
