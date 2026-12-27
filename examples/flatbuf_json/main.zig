//! A small compiler-generated FlatBuffers schema JSON becomes Zig declarations.
//! Run `zig build run-flatbuf-json`. This demonstrates zast's components;
//! it is not a FlatBuffers implementation.

const std = @import("std");
const zast = @import("zast");
pub const Schema = @import("reflection").Schema;

pub const json = @embedFile("reading.json");
pub const expected_source = @embedFile("expected.zig");

/// Borrow input until emission completes. Temporary descriptions use an arena;
/// the caller owns the returned `OwnedAst` and releases it with `deinit(allocator)`.
/// This lesson maps only UByte enums and objects containing UInt fields.
pub fn toAst(allocator: std.mem.Allocator, schema: Schema) !zast.AstContext.OwnedAst {
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    for (schema.enums) |schema_enum| {
        if (schema_enum.is_union or schema_enum.underlying_type.base_type != .UByte)
            return error.UnsupportedEnumBacking;
        var enum_desc = builder.containerBuilder(.{ .@"enum" = .{
            .backing_type = zast.Expression.ident("u8"),
            .non_exhaustive = schema_enum.values.len < 256,
        } }, null);
        for (schema_enum.values) |enum_value| {
            const value = std.math.cast(u8, enum_value.value) orelse return error.InvalidEnumValue;
            try enum_desc.enumTag(enum_value.name, value);
        }
        try context.emitChecked(
            allocator,
            try enum_desc.finish(),
            try builder.escape(schema_enum.name),
            .public,
        );
    }

    for (schema.objects) |object| {
        if (object.is_struct) return error.UnsupportedObject;
        var struct_desc = builder.containerBuilder(.{ .@"struct" = .{} }, null);
        for (object.fields) |field| {
            if (field.type.base_type != .UInt or field.type.index != -1 or
                field.optional or field.deprecated or field.required or field.offset64)
                return error.UnsupportedField;
            const default_val = std.math.cast(u32, field.default_integer) orelse
                return error.InvalidDefault;
            try struct_desc.field(field.name, zast.Expression.ident("u32"), default_val, .{});
        }
        try context.emitChecked(
            allocator,
            try struct_desc.finish(),
            try builder.escape(object.name),
            .public,
        );
    }
    return context.finishOwned(allocator);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const parsed = try std.json.parseFromSlice(Schema, allocator, json, .{});
    defer parsed.deinit();
    var owned = try toAst(allocator, parsed.value);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
