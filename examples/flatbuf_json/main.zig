//! A small compiler-generated FlatBuffers schema JSON becomes Zig declarations.
//! Run `zig build run-flatbuf-json`. This demonstrates zast's components;
//! it is not a FlatBuffers implementation.

const std = @import("std");
const zast = @import("zast");
pub const Schema = @import("reflection").Schema;

pub const json = @embedFile("reading.json");
pub const expected_source = @embedFile("expected.zig");

/// Borrow input until emission completes. Temporary descriptions use an arena;
/// the caller owns the returned AST buffers and its separately allocated source.
/// This lesson maps only UByte enums and objects containing UInt fields.
pub fn toAst(allocator: std.mem.Allocator, schema: Schema) !std.zig.Ast {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const descriptions = arena.allocator();
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    for (schema.enums) |schema_enum| {
        if (schema_enum.is_union or schema_enum.underlying_type.base_type != .UByte)
            return error.UnsupportedEnumBacking;
        const members = try descriptions.alloc(zast.Container.Member, schema_enum.values.len);
        for (schema_enum.values, members) |enum_value, *member| {
            const value = std.math.cast(u8, enum_value.value) orelse return error.InvalidEnumValue;
            member.* = .{ .field = .{
                .name = try zast.Identifier.escape(descriptions, enum_value.name),
                .value = try zast.Literal.uint(descriptions, value),
            } };
        }
        const declaration: zast.Container = .{
            .kind = .{ .@"enum" = .{
                .backing_type = .{ .identifier = "u8" },
                .non_exhaustive = members.len < 256,
            } },
            .members = members,
        };
        const enum_name = try zast.Identifier.escape(descriptions, schema_enum.name);
        try context.emitChecked(allocator, declaration, enum_name, .public);
    }

    for (schema.objects) |object| {
        if (object.is_struct) return error.UnsupportedObject;
        const members = try descriptions.alloc(zast.Container.Member, object.fields.len);
        for (object.fields, members) |field, *member| {
            if (field.type.base_type != .UInt or field.type.index != -1 or
                field.optional or field.deprecated or field.required or field.offset64)
                return error.UnsupportedField;
            const default_value = std.math.cast(u32, field.default_integer) orelse
                return error.InvalidDefault;
            member.* = .{ .field = .{
                .name = try zast.Identifier.escape(descriptions, field.name),
                .type_expression = .{ .identifier = "u32" },
                .value = try zast.Literal.uint(descriptions, default_value),
            } };
        }
        const declaration: zast.Container = .{ .kind = .{ .@"struct" = .{} }, .members = members };
        const object_name = try zast.Identifier.escape(descriptions, object.name);
        try context.emitChecked(allocator, declaration, object_name, .public);
    }
    return context.finish(allocator);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const parsed = try std.json.parseFromSlice(Schema, allocator, json, .{});
    defer parsed.deinit();
    var tree = try toAst(allocator, parsed.value);
    const source = tree.source;
    defer allocator.free(source);
    defer tree.deinit(allocator);
    const rendered = try tree.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
