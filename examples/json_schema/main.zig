//! Original JSON schema playground. Run with `zig build run-json-schema`.
//! This demonstrates enums, fields, and methods from a small reflection input.

const std = @import("std");
const reflection = @import("reflection");
const zast = @import("zast");

/// Generate UByte enums, a tagged union example, and structs with UInt fields.
/// Declaration descriptions use a temporary arena; returned `OwnedAst` uses allocator.
fn toAst(allocator: std.mem.Allocator, schema: reflection.Schema) !zast.AstContext.OwnedAst {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const builder_allocator = arena.allocator();

    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    {
        var enum_members: std.ArrayList(zast.Container.Member) = .empty;

        try enum_members.append(builder_allocator, .{ .field = .{
            .name = "unknown",
        } });
        try enum_members.append(builder_allocator, .{ .field = .{
            .name = "ok",
        } });

        const enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{} },
            .members = enum_members.items,
        };
        try context.emitChecked(allocator, &enum_decl, "Status", .public);
    }

    {
        const enum_members = [_]zast.Container.Member{
            .{ .field = .{ .name = "unknown" } },
            .{ .field = .{ .name = "ok" } },
        };
        const enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{} },
            .members = &enum_members,
        };
        try context.emitChecked(allocator, &enum_decl, "enumName0", .public);
    }

    {
        const literal_one: zast.Expression = .{ .integer_literal = "1" };
        const shift_amount: zast.Expression = .{ .integer_literal = "4" };
        const shifted_value: zast.Expression = .{
            .binary = .{
                .operator = .shl,
                .left = &literal_one,
                .right = &shift_amount,
            },
        };

        const enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "i16" } } },
            .members = &.{
                .{ .field = .{
                    .name = "negative",
                    .value = .{ .unary = .{ .operator = .negation, .operand = &literal_one } },
                } },
                .{ .field = .{ .name = "flag", .value = shifted_value } },
                .{ .field = .{
                    .name = "negative_flag",
                    .value = .{ .unary = .{ .operator = .negation, .operand = &shifted_value } },
                } },
            },
        };

        try context.emitChecked(allocator, &enum_decl, "ComputedStatus", .public);
    }

    {
        const enum_decl: zast.Container = .{ .kind = .{ .@"enum" = .{} } };
        try context.emitChecked(allocator, &enum_decl, "enumName1", .public);
    }

    {
        const enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{} },
            .members = &.{
                .{ .field = .{ .name = "unknown" } },
                .{ .field = .{ .name = "ok" } },
            },
        };
        try context.emitChecked(allocator, &enum_decl, "enumName", .public);
    }

    {
        const union_members = [_]zast.Container.Member{
            .{ .field = .{ .name = "none" } },
            .{ .field = .{ .name = "number", .type_expression = .{ .identifier = "u32" } } },
            .{ .field = .{ .name = "boolean", .type_expression = .{ .identifier = "bool" } } },
        };
        const union_decl: zast.Container = .{
            .kind = .{ .@"union" = .inferred },
            .members = &union_members,
        };
        try context.emitChecked(allocator, &union_decl, "Payload", .public);
    }

    for (schema.enums) |schema_enum| {
        if (schema_enum.is_union or schema_enum.underlying_type.base_type != .UByte)
            return error.UnsupportedEnum;

        var enum_members: std.ArrayList(zast.Container.Member) = .empty;
        defer enum_members.deinit(allocator);
        for (schema_enum.values) |enum_value| {
            const value_spelling = try std.fmt.allocPrint(builder_allocator, "{d}", .{enum_value.value});
            try enum_members.append(
                allocator,
                .{ .field = .{ .name = enum_value.name, .value = .{ .integer_literal = value_spelling } } },
            );
        }
        // No unnamed values remain when all 256 u8 values have names.
        const enum_decl: zast.Container = .{
            .kind = .{ .@"enum" = .{
                .backing_type = .{ .identifier = "u8" },
                .non_exhaustive = schema_enum.values.len < 256,
            } },
            .members = enum_members.items,
        };

        try context.emitChecked(allocator, &enum_decl, schema_enum.name, .public);
    }

    for (schema.objects) |object| {
        if (object.is_struct) return error.UnsupportedStructLayout;
        var struct_members: std.ArrayList(zast.Container.Member) = .empty;
        for (object.fields) |field| {
            if (field.type.base_type != .UInt or field.type.index != -1 or
                field.optional or field.deprecated or field.required or field.offset64)
                return error.UnsupportedField;
            const default_value = std.math.cast(u32, field.default_integer) orelse return error.InvalidDefault;
            const default_spelling = try std.fmt.allocPrint(builder_allocator, "{d}", .{default_value});
            try struct_members.append(builder_allocator, .{ .field = .{
                .name = field.name,
                .type_expression = .{ .identifier = "u32" },
                .value = .{ .integer_literal = default_spelling },
            } });
        }
        const method: zast.FunctionDeclaration = .{
            .return_type = .{ .identifier = "u32" },
            .body = .{ .statements = &.{.{ .return_value = .{ .integer_literal = "84" } }} },
        };
        try struct_members.append(builder_allocator, .{ .function = .{
            .name = "answerFunc",
            .declaration = &method,
            .visibility = .public,
        } });
        const struct_decl: zast.Container = .{
            .kind = .{ .@"struct" = .{} },
            .members = struct_members.items,
        };
        const object_name = try zast.Identifier.escape(builder_allocator, object.name);
        try context.emitChecked(allocator, &struct_decl, object_name, .public);
    }

    const function_decl: zast.FunctionDeclaration = .{
        .return_type = .{ .identifier = "u32" },
        .body = .{ .statements = &.{
            .{ .return_value = .{ .integer_literal = "42" } },
        } },
    };
    try context.emitChecked(allocator, &function_decl, "answer", .public);

    std.debug.print("{s}\n", .{context.source.items});
    return context.finishOwned(allocator);
}

pub fn main(init: std.process.Init) !void {
    // The arena owns every allocation in this example.
    // var arena = std.heap.ArenaAllocator.init(init.gpa);
    // defer arena.deinit();
    // const allocator = arena.allocator();
    const allocator = init.gpa;

    const json =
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
    const parsed = try std.json.parseFromSlice(
        reflection.Schema,
        allocator,
        json,
        .{},
    );

    // The parsed value owns the borrowed JSON strings and slices.
    defer parsed.deinit();

    var owned = try toAst(allocator, parsed.value);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
