//! Unified container tests covering structs, enums, unions, fields, and nested tests.
//!
//! ## Coverage
//!
//! - Shared member-count boundaries (0..3 members) across structs, enums, and unions.
//! - Borrowed slices, pointer identity, deferred assignment, and alias mutations.
//! - Struct layouts (`automatic`, `extern`, `packed`), explicit `packed struct(T)` backing
//!   types, `container_decl_arg*` tags, escaped identifiers, and `Builder.create`.
//! - Enum inferred/backed forms, computed values, qualified backing expressions, methods,
//!   and schema-derived non-exhaustive 255/256 boundaries.
//! - Union tag syntaxes (untagged, inferred, backed, named enum) and pre-write validation.
//! - Nested `Container.Member.@"test"` members, field `comptime`/`align` qualifiers,
//!   union/enum `NonContiguousFields`, and default-precedence `struct(T)`/`enum(T)` backing.
//! - Allocation-failure cleanup across container, method, and packed-struct emission.
//!
//! Expected Zig is independently parsed and formatted for comparison with
//! generated output. These assertions do not compile the generated containers.
//!
//! Run the component tests with the full suite from `zast/`:
//!
//! ```sh
//! zig build test
//! ```

const std = @import("std");
const zast = @import("zast");
const reflection = @import("reflection");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ast = std.zig.Ast;
const AstContext = zast.AstContext;
const Builder = zast.Builder;
const Container = zast.Container;
const Decl = zast.Declaration;
const Diagnostics = zast.Diagnostics;
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Member = Container.Member;

const u8_ty = dsl.u8_ty;
const u16_ty = dsl.u16_ty;
const u32_ty = dsl.u32_ty;
const u64_ty = dsl.u64_ty;
const fieldMem = dsl.fieldMem;
const tagMem = dsl.tagMem;
const structOf = dsl.structOf;
const enumOf = dsl.enumOf;
const unionOf = dsl.unionOf;

fn expectRawContainerRejected(declaration: Container, expected_error: anyerror) !void {
    const alloc = testing.allocator;
    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    try testing.expectError(expected_error, context.emitChild(alloc, .type_expr, declaration));
    try testing.expectError(
        expected_error,
        helpers.emitUncheckedDecl(alloc, &context, declaration, "Invalid", .public),
    );
    try helpers.expectUntouchedContext(&context);
}

fn expectOwnedTagged(desc: anytype, name: []const u8, tag: Ast.Node.Tag, want: [:0]const u8) !void {
    const alloc = testing.allocator;
    var owned = try helpers.emitOwnedDeclaration(alloc, desc, name, .public);
    defer owned.deinit(alloc);
    try testing.expectEqual(tag, owned.tree.nodeTag(helpers.rootInitNode(&owned.tree)));
    try helpers.expectConstructedAst(alloc, &owned.tree, want);
}

fn buildEnumMembers(alloc: Allocator, values: []const reflection.EnumVal) ![]Member {
    const members = try alloc.alloc(Member, values.len);
    for (values, members) |enum_val, *slot| {
        const digits = try std.fmt.allocPrint(alloc, "{d}", .{enum_val.value});
        slot.* = fieldMem(enum_val.name, null, .{ .integer_literal = digits });
    }
    return members;
}

test "enum, union, and struct bodies preserve source across zero through three members" {
    const alloc = testing.allocator;
    const tag_members = [_]Member{ tagMem("first"), tagMem("second"), tagMem("third") };
    const expected_bodies = [_][]const u8{
        "{};\n",
        "{\n    first,\n};\n",
        "{\n    first,\n    second,\n};\n",
        "{\n    first,\n    second,\n    third,\n};\n",
    };
    const tag_kinds = [_]struct { Container.Kind, []const u8 }{
        .{ .{ .@"enum" = .{} }, "enum" },
        .{ .{ .@"union" = .inferred }, "union(enum)" },
    };
    for (tag_kinds) |spec| {
        for (expected_bodies, 0..) |expected_body, count| {
            const desc: Container = .{ .kind = spec[0], .members = tag_members[0..count] };
            const rendered = try helpers.renderDescription(alloc, &desc);
            defer alloc.free(rendered);
            const expected = try std.fmt.allocPrint(
                alloc,
                "pub const Generated = {s} {s}",
                .{ spec[1], expected_body },
            );
            defer alloc.free(expected);
            try testing.expectEqualStrings(expected, rendered);
            var parsed = try helpers.parseActual(alloc, rendered);
            defer parsed.deinit(alloc);
        }
    }

    const struct_members = [_]Member{
        fieldMem("first", u32_ty, null),
        fieldMem("second", u16_ty, null),
        fieldMem("third", u8_ty, null),
    };
    const struct_expected = [_][:0]const u8{
        "pub const Generated = struct {};",
        "pub const Generated = struct { first: u32, };",
        "pub const Generated = struct { first: u32, second: u16, };",
        "pub const Generated = struct { first: u32, second: u16, third: u8, };",
    };
    for (struct_expected, 0..) |expected_source, count| {
        const desc = structOf(struct_members[0..count]);
        try helpers.expectRendered(&desc, expected_source);
    }
}

test "struct declaration borrows members, supports deferred assignment, and escapes names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var members: std.ArrayList(Member) = .empty;
    try members.append(arena.allocator(), fieldMem("count", u32_ty, null));
    const fixed = structOf(members.items);
    try testing.expect(fixed.members.ptr == members.items.ptr);
    members.items[0].field.name = "changed";
    try helpers.expectRendered(&fixed, "pub const Generated = struct { changed: u32, };");

    var deferred = structOf(&.{});
    deferred.members = members.items;
    try helpers.expectRendered(&deferred, "pub const Generated = struct { changed: u32, };");
    try helpers.expectRendered(structOf(&.{}), "pub const Generated = struct {};");

    const escaped = structOf(&.{fieldMem("@\"error\"", u32_ty, dsl.one)});
    try helpers.expectRenderedNamed(
        &escaped,
        "@\"struct\"",
        .public,
        "pub const @\"struct\" = struct { @\"error\": u32 = 1, };",
    );
}

test "struct fields compose types, layouts, declarations, and methods" {
    const composed = structOf(&.{
        fieldMem("message", dsl.sliceType(u8_ty, true, null), dsl.strLit("\"hello\"")),
        fieldMem("count_ptr", dsl.optType(dsl.singlePtr(u32_ty, true)), dsl.ident("null")),
    });
    try helpers.expectRendered(
        &composed,
        "pub const Generated = struct { message: []const u8 = \"hello\", " ++
            "count_ptr: ?*const u32 = null, };",
    );

    const layout_members = [_]Member{fieldMem("value", u8_ty, null)};
    const layout_cases = [_]struct { Container.Layout, [:0]const u8 }{
        .{ .automatic, "pub const Generated = struct { value: u8, };" },
        .{ .@"extern", "pub const Generated = extern struct { value: u8, };" },
        .{ .@"packed", "pub const Generated = packed struct { value: u8, };" },
    };
    for (layout_cases) |case| {
        const desc: Container = .{
            .kind = .{ .@"struct" = .{ .layout = case[0] } },
            .members = &layout_members,
        };
        try helpers.expectRendered(&desc, case[1]);
    }

    const default_decl: Decl = .{ .type_expression = u32_ty, .value = dsl.intLit("7") };
    const counter_decl: Decl = .{ .kind = .variable, .type_expression = u32_ty, .value = dsl.zero };
    const surrounded = structOf(&.{
        dsl.declMem("default_count", .public, &default_decl),
        fieldMem("count", u32_ty, dsl.ident("default_count")),
        dsl.declMem("counter", .public, &counter_decl),
    });
    try helpers.expectRendered(
        &surrounded,
        "pub const Generated = struct { pub const default_count: u32 = 7; " ++
            "count: u32 = default_count, pub var counter: u32 = 0; };",
    );

    const version_fn: FnDecl = .{
        .return_type = u32_ty,
        .body = .{ .statements = &.{dsl.retStmt(dsl.one)} },
    };
    const fn_before_field = structOf(&.{
        dsl.fnMem("version", &version_fn, .public),
        fieldMem("value", u8_ty, null),
    });
    try helpers.expectRendered(
        &fn_before_field,
        "pub const Generated = struct { pub fn version() u32 { return 1; } value: u8, };",
    );
}

test "emitChild(.type_expr) returns an unregistered struct expression for another construct" {
    const declaration = structOf(&.{fieldMem("count", u32_ty, null)});
    try helpers.expectRenderedNamed(
        helpers.AnonTypeEmitter(Container){ .declaration = &declaration },
        "Alias",
        .public,
        "pub const Alias = struct { count: u32, };",
    );
}

test "struct errors are rejected before any AST writes even through borrowed aliases" {
    var parameters = [_]FnDecl.Parameter{dsl.param("value", u32_ty)};
    const method: FnDecl = .{ .parameters = &parameters };
    const invalid_cases = [_]struct { []const u8, Container, anyerror }{
        .{ "missing field type", structOf(&.{tagMem("missing")}), error.MissingFieldType },
        .{
            "split struct fields",
            structOf(&.{
                fieldMem("first", u32_ty, null),
                dsl.declMem("answer", .private, &.{ .value = dsl.intLit("42") }),
                fieldMem("second", u32_ty, null),
            }),
            error.NonContiguousFields,
        },
        .{
            "borrowed unnamed param",
            structOf(&.{dsl.fnMem("invalid", &method, .private)}),
            error.MissingParameterName,
        },
    };
    parameters[0].name = null;
    for (invalid_cases) |case| {
        errdefer std.debug.print("Invalid struct case: {s}\n", .{case[0]});
        try expectRawContainerRejected(case[1], case[2]);
    }
}

test "packed structs with explicit backing types match parser and container_decl_arg tags" {
    const bitcast_self = comptime dsl.builtinCall("@bitCast", &.{dsl.ident("self")});
    const as_raw: FnDecl = .{
        .parameters = &.{dsl.param("self", dsl.builtinCall("@This", &.{}))},
        .return_type = u64_ty,
        .body = .{ .statements = &.{dsl.retStmt(bitcast_self)} },
    };
    const cases = [_]struct { Container, []const u8, Ast.Node.Tag, [:0]const u8 }{
        .{
            dsl.packedStruct(u32_ty, &.{}),
            "EmptyWord",
            .container_decl_arg,
            "pub const EmptyWord = packed struct(u32) {};",
        },
        .{
            dsl.packedStruct(u64_ty, &.{}),
            "EmptyWide",
            .container_decl_arg,
            "pub const EmptyWide = packed struct(u64) {};",
        },
        .{
            dsl.packedStruct(u32_ty, &.{
                fieldMem("version", u8_ty, null),
                fieldMem("flags", u8_ty, null),
                fieldMem("length", u16_ty, null),
            }),
            "Header",
            .container_decl_arg_trailing,
            "pub const Header = packed struct(u32) { version: u8, flags: u8, length: u16, };",
        },
        .{
            dsl.packedStruct(u64_ty, &.{
                fieldMem("low", u32_ty, null),
                fieldMem("high", u32_ty, null),
                dsl.fnMem("toInt", &as_raw, .public),
            }),
            "WideWord",
            .container_decl_arg,
            "pub const WideWord = packed struct(u64) { low: u32, high: u32, " ++
                "pub fn toInt(self: @This()) u64 { return @bitCast(self); } };",
        },
        .{
            dsl.packedStruct(u64_ty, &.{
                fieldMem("low", u32_ty, null),
                fieldMem("high", u32_ty, null),
                dsl.declMem("bit_width", .public, &.{
                    .type_expression = u8_ty,
                    .value = dsl.intLit("64"),
                }),
            }),
            "TaggedWord",
            .container_decl_arg_trailing,
            "pub const TaggedWord = packed struct(u64) { low: u32, high: u32, " ++
                "pub const bit_width: u8 = 64; };",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Packed struct case: {s}\n", .{case[1]});
        try expectOwnedTagged(&case[0], case[1], case[2], case[3]);
    }

    const anon_packed = dsl.packedStruct(u32_ty, &.{fieldMem("value", u32_ty, null)});
    try expectOwnedTagged(
        Decl{ .value = Expr.fromType(&anon_packed) },
        "Alias",
        .container_decl_arg_trailing,
        "pub const Alias = packed struct(u32) { value: u32, };",
    );
}

test "Builder.create builds packed structs with explicit backing types" {
    var builder = Builder.init(testing.allocator);
    defer builder.deinit();

    const byte_ty = try builder.identRaw("u8");
    const half_ty = try builder.identRaw("u16");
    const word_ty = try builder.identRaw("u32");
    const wide_ty = try builder.identRaw("u64");

    var backing_buf = "u32".*;
    const empty_packed = try builder.create(
        Container,
        dsl.packedStruct(.{ .identifier = &backing_buf }, &.{}),
    );
    @memcpy(&backing_buf, "u64");
    try expectOwnedTagged(
        empty_packed,
        "EmptyBits",
        .container_decl_arg,
        "pub const EmptyBits = packed struct(u32) {};",
    );

    const header = try builder.create(Container, dsl.packedStruct(word_ty.*, &.{
        fieldMem("version", byte_ty.*, null),
        fieldMem("flags", byte_ty.*, null),
        fieldMem("length", half_ty.*, null),
    }));
    try expectOwnedTagged(
        header,
        "PacketHeader",
        .container_decl_arg_trailing,
        "pub const PacketHeader = packed struct(u32) { version: u8, flags: u8, length: u16, };",
    );

    const self_type = try builder.builtinCall("@This", .{});
    const self_low = try builder.field(Expr.ident("self"), "low");
    var wide_builder = builder.containerBuilder(.{ .@"struct" = .{
        .layout = .@"packed",
        .backing_type = wide_ty.*,
    } }, null);
    try wide_builder.field("low", word_ty, null, .{});
    try wide_builder.field("high", word_ty, null, .{});
    try wide_builder.method(
        .public,
        "getLow",
        &.{try builder.param("self", self_type, .{})},
        word_ty,
        .{try builder.stmtReturn(self_low)},
        .{},
    );
    const wide_with_method = try wide_builder.finish();
    try expectOwnedTagged(
        wide_with_method,
        "SplitWord",
        .container_decl_arg,
        "pub const SplitWord = packed struct(u64) { low: u32, high: u32, " ++
            "pub fn getLow(self: @This()) u32 { return self.low; } };",
    );
}

test "backing_type on automatic or extern structs fails pre-write with Validation parity" {
    for ([_]Container.Layout{ .automatic, .@"extern" }) |layout| {
        const invalid: Container = .{
            .kind = .{ .@"struct" = .{ .layout = layout, .backing_type = u32_ty } },
            .members = &.{fieldMem("value", u32_ty, null)},
        };
        try expectRawContainerRejected(invalid, error.UnexpectedBackingType);
        try helpers.expectRejectedBoth(
            .{ .container = &invalid },
            &invalid,
            "Invalid",
            error.UnexpectedBackingType,
            .invalid_descriptor,
            "backing_type",
        );
    }
}

test "enum descriptors borrow fields, compute values, and support qualified backing and methods" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list_members: std.ArrayList(Member) = .empty;
    try list_members.appendSlice(arena.allocator(), &.{ tagMem("unknown"), tagMem("ok") });

    const list_enum = enumOf(null, list_members.items);
    try testing.expect(list_enum.members.ptr == list_members.items.ptr);
    try helpers.expectRenderedNamed(
        &list_enum,
        "Status",
        .public,
        "pub const Status = enum { unknown, ok, };",
    );

    list_members.items[0].field.name = "changed";
    try helpers.expectRendered(&list_enum, "pub const Generated = enum { changed, ok, };");

    const array_members = [_]Member{ tagMem("unknown"), tagMem("ok") };
    const array_enum = enumOf(null, &array_members);
    try testing.expect(array_enum.members.ptr == array_members[0..].ptr);
    try testing.expectEqualStrings("unknown", array_enum.members[0].field.name);
    try helpers.expectRenderedNamed(
        &array_enum,
        "enumName0",
        .public,
        "pub const enumName0 = enum { unknown, ok, };",
    );

    const empty_enum = enumOf(null, &.{});
    try testing.expectEqual(@as(usize, 0), empty_enum.members.len);
    try helpers.expectRenderedNamed(
        &empty_enum,
        "enumName1",
        .public,
        "pub const enumName1 = enum {};",
    );

    var deferred_enum = enumOf(null, &.{});
    deferred_enum.members = &array_members;
    try helpers.expectRenderedNamed(
        &deferred_enum,
        "enumName",
        .public,
        "pub const enumName = enum { unknown, ok, };",
    );

    const shifted = comptime dsl.bin(.shl, dsl.one, dsl.four);
    var computed = enumOf(dsl.ident("i16"), &.{});
    computed.members = &.{
        fieldMem("negative", null, dsl.unr(.negation, dsl.one)),
        fieldMem("flag", null, shifted),
        fieldMem("negative_flag", null, dsl.unr(.negation, shifted)),
    };
    try helpers.expectRenderedNamed(
        &computed,
        "ComputedStatus",
        .public,
        "pub const ComputedStatus = enum(i16) { negative = -1, flag = 1 << 4, " ++
            "negative_flag = -(1 << 4), };",
    );

    const self_is_ok = comptime dsl.bin(.equal_equal, dsl.ident("self"), dsl.enumLit("ok"));
    const is_ok: FnDecl = .{
        .parameters = &.{dsl.param("self", dsl.builtinCall("@This", &.{}))},
        .return_type = dsl.bool_ty,
        .body = .{ .statements = &.{dsl.retStmt(self_is_ok)} },
    };
    const method_enum = enumOf(dsl.field(dsl.ident("tags"), "Raw"), &.{
        fieldMem("ok", null, dsl.zero),
        dsl.declMem("default_status", .public, &.{ .value = dsl.enumLit("ok") }),
        dsl.fnMem("isOk", &is_ok, .public),
    });
    try helpers.expectRenderedNamed(
        &method_enum,
        "Status",
        .public,
        "pub const Status = enum(tags.Raw) { ok = 0, pub const default_status = .ok; " ++
            "pub fn isOk(self: @This()) bool { return self == .ok; } };",
    );
}

test "JSON schema enum generation handles explicit values and 255/256 catch-all boundary" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const builder_alloc = arena.allocator();
    const json =
        \\{"objects":[],"enums":[{"name":"Status","values":[
        \\  {"name":"Unknown","value":0},{"name":"Ok","value":1},{"name":"Warning","value":2}
        \\],"underlying_type":{"base_type":"UByte"}}]}
    ;
    const parsed = try std.json.parseFromSlice(reflection.Schema, allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.enums.len);

    for (parsed.value.enums) |schema_enum| {
        const enum_decl: Container = .{
            .kind = .{ .@"enum" = .{
                .backing_type = u8_ty,
                .non_exhaustive = schema_enum.values.len < 256,
            } },
            .members = try buildEnumMembers(builder_alloc, schema_enum.values),
        };
        try helpers.expectRenderedNamed(
            &enum_decl,
            schema_enum.name,
            .public,
            "pub const Status = enum(u8) { Unknown = 0, Ok = 1, Warning = 2, _, };",
        );
    }

    var schema_values: [256]reflection.EnumVal = undefined;
    for (&schema_values, 0..) |*enum_val, idx| {
        enum_val.* = .{
            .name = try std.fmt.allocPrint(builder_alloc, "value_{d}", .{idx}),
            .value = @intCast(idx),
        };
    }
    for ([_]usize{ 255, 256 }) |value_count| {
        const members = try buildEnumMembers(builder_alloc, schema_values[0..value_count]);
        var expected: std.ArrayList(u8) = .empty;
        try expected.appendSlice(builder_alloc, "pub const BoundaryStatus = enum(u8) {");
        for (schema_values[0..value_count]) |enum_val| {
            const piece = try std.fmt.allocPrint(
                builder_alloc,
                "{s} = {d},",
                .{ enum_val.name, enum_val.value },
            );
            try expected.appendSlice(builder_alloc, piece);
        }
        if (value_count == 255) try expected.appendSlice(builder_alloc, "_,");
        try expected.appendSlice(builder_alloc, "};");
        const enum_decl: Container = .{
            .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = value_count < 256 } },
            .members = members,
        };
        const expected_z = try builder_alloc.dupeSentinel(u8, expected.items, 0);
        try helpers.expectRenderedNamed(&enum_decl, "BoundaryStatus", .public, expected_z);
    }
}

test "enum validation rejects invalid inferred types before emitting any syntax" {
    for (0..3) |invalid_case| {
        const invalid_members = [_]Member{fieldMem(
            if (invalid_case == 2) "_" else "value",
            null,
            if (invalid_case == 1) dsl.zero else null,
        )};
        const description: Container = .{
            .kind = .{ .@"enum" = .{ .non_exhaustive = invalid_case == 0 } },
            .members = &invalid_members,
        };
        try expectRawContainerRejected(description, error.MissingBackingType);
    }
}

test "union descriptors borrow fields, support all four tag syntaxes, and validate untagged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list_members: std.ArrayList(Member) = .empty;
    const init_members = [_]Member{ tagMem("none"), fieldMem("number", u32_ty, null) };
    try list_members.appendSlice(arena.allocator(), &init_members);
    const list_union = unionOf(.inferred, list_members.items);
    try testing.expect(list_union.members.ptr == list_members.items.ptr);
    list_members.items[0].field.name = "changed";
    try helpers.expectRendered(
        &list_union,
        "pub const Generated = union(enum) { changed, number: u32, };",
    );

    const fixed_members = [_]Member{
        tagMem("none"),
        fieldMem("number", u32_ty, null),
        fieldMem("boolean", dsl.bool_ty, null),
    };
    const fixed_union = unionOf(.inferred, &fixed_members);
    try testing.expect(fixed_union.members.ptr == fixed_members[0..].ptr);
    try helpers.expectRendered(
        &fixed_union,
        "pub const Generated = union(enum) { none, number: u32, boolean: bool, };",
    );

    var deferred_union = unionOf(.inferred, &.{});
    deferred_union.members = fixed_members[0..2];
    try helpers.expectRendered(
        &deferred_union,
        "pub const Generated = union(enum) { none, number: u32, };",
    );
    try helpers.expectRendered(unionOf(.inferred, &.{}), "pub const Generated = union(enum) {};");

    const typed_members = [_]Member{
        fieldMem("none", dsl.void_ty, null),
        fieldMem("number", u32_ty, null),
    };
    const tag_cases = [_]struct { Container.UnionTag, [:0]const u8 }{
        .{ .untagged, "pub const Generated = union { none: void, number: u32, };" },
        .{ .inferred, "pub const Generated = union(enum) { none: void, number: u32, };" },
        .{
            .{ .backing_type = u8_ty },
            "pub const Generated = union(enum(u8)) { none: void, number: u32, };",
        },
        .{
            .{ .enum_type = dsl.field(dsl.ident("tags"), "Kind") },
            "pub const Generated = union(tags.Kind) { none: void, number: u32, };",
        },
    };
    for (tag_cases) |case| {
        const union_decl = unionOf(case[0], &typed_members);
        try helpers.expectRendered(&union_decl, case[1]);
    }

    var live_members = [_]Member{fieldMem("number", u32_ty, null)};
    const untagged = unionOf(.untagged, &live_members);
    try helpers.expectRendered(&untagged, "pub const Generated = union { number: u32, };");
    live_members[0].field.type_expression = null;
    try expectRawContainerRejected(untagged, error.MissingFieldType);
}

test "nested container test members preserve trailing layout and reject invalid cases" {
    const allocator = testing.allocator;
    const named_test: Decl.Test = .{
        .name = .{ .string = "\"adds values\"" },
        .body = .{ .statements = &.{
            dsl.constDecl("sum", null, dsl.bin(.add, dsl.one, dsl.two)),
            dsl.setStmt(dsl.ident("_"), dsl.ident("sum")),
        } },
    };
    const doctest: Decl.Test = .{
        .name = .{ .identifier = "myFunc" },
        .body = .{ .statements = &.{dsl.setStmt(dsl.ident("_"), dsl.ident("myFunc"))} },
    };

    const suite_last = structOf(&.{ fieldMem("value", u32_ty, null), .{ .@"test" = named_test } });
    var owned_suite = try helpers.emitOwnedDeclaration(allocator, suite_last, "Suite", .public);
    defer owned_suite.deinit(allocator);
    try testing.expect(helpers.hasNodeTag(&owned_suite.tree, .container_decl));
    try testing.expect(!helpers.hasNodeTag(&owned_suite.tree, .container_decl_trailing));
    try helpers.expectConstructedAst(
        allocator,
        &owned_suite.tree,
        "pub const Suite = struct { value: u32, " ++
            "test \"adds values\" { const sum = 1 + 2; _ = sum; } };",
    );

    const suite_middle = structOf(&.{
        fieldMem("value", u32_ty, null),
        .{ .@"test" = doctest },
        dsl.declMem("sentinel", .private, &.{ .value = dsl.one }),
    });
    try helpers.expectRenderedNamed(
        &suite_middle,
        "SuiteMiddle",
        .public,
        "pub const SuiteMiddle = struct { value: u32, " ++
            "test myFunc { _ = myFunc; } const sentinel = 1; };",
    );

    const labeled_suite = structOf(&.{.{
        .@"test" = .{ .name = .{ .string = "\"labeled\"" }, .body = .{ .label = "bad_lbl" } },
    }});
    try helpers.expectRejectedBoth(
        .{ .container = &labeled_suite },
        &labeled_suite,
        "BadSuite",
        error.InvalidDeclaration,
        .invalid_descriptor,
        "members[0] -> body.label",
    );

    const split_by_test = structOf(&.{
        fieldMem("first", u32_ty, null),
        .{ .@"test" = .{} },
        fieldMem("second", u32_ty, null),
    });
    try helpers.expectRejectedBoth(
        .{ .container = &split_by_test },
        &split_by_test,
        "SplitFields",
        error.NonContiguousFields,
        .invalid_descriptor,
        "members[2]",
    );
}

test "field comptime and align qualifiers emit all container_field tags and validate" {
    const allocator = testing.allocator;
    try testing.expectEqual(
        Diagnostics.Code.invalid_descriptor,
        Diagnostics.codeFromError(error.InvalidFieldQualifier),
    );
    try testing.expect(Diagnostics.errorDetail(error.InvalidFieldQualifier).len > 0);

    const record = structOf(&.{
        .{ .field = .{
            .is_comptime = true,
            .name = "tag",
            .type_expression = u8_ty,
            .value = dsl.one,
        } },
        .{ .field = .{
            .name = "aligned",
            .type_expression = u32_ty,
            .alignment = Expr.intPtr(8),
        } },
        .{ .field = .{
            .name = "both",
            .type_expression = u64_ty,
            .alignment = Expr.intPtr(16),
            .value = dsl.intLit("42"),
        } },
    });
    var owned = try helpers.emitOwnedDeclaration(allocator, record, "AlignedRecord", .public);
    defer owned.deinit(allocator);
    try testing.expect(helpers.hasNodeTag(&owned.tree, .container_field_init));
    try testing.expect(helpers.hasNodeTag(&owned.tree, .container_field_align));
    try testing.expect(helpers.hasNodeTag(&owned.tree, .container_field));
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        "pub const AlignedRecord = struct { comptime tag: u8 = 1, " ++
            "aligned: u32 align(8), both: u64 align(16) = 42, };",
    );

    const aligned_union = unionOf(.inferred, &.{
        tagMem("none"),
        .{ .field = .{ .name = "wide", .type_expression = u64_ty, .alignment = Expr.intPtr(8) } },
    });
    try helpers.expectRenderedNamed(
        &aligned_union,
        "AlignedUnion",
        .public,
        "pub const AlignedUnion = union(enum) { none, wide: u64 align(8), };",
    );

    // Exhaustive struct layout x is_comptime x alignment x default matrix against Zig AstGen.
    for ([_]Container.Layout{ .automatic, .@"extern", .@"packed" }) |layout| {
        for ([_]bool{ false, true }) |is_comptime| {
            for ([_]bool{ false, true }) |has_align| {
                for ([_]bool{ false, true }) |has_default| {
                    const candidate: Container = .{
                        .kind = .{ .@"struct" = .{ .layout = layout } },
                        .members = &.{.{ .field = .{
                            .is_comptime = is_comptime,
                            .name = "slot",
                            .type_expression = u32_ty,
                            .alignment = if (has_align) Expr.intPtr(8) else null,
                            .value = if (has_default) dsl.one else null,
                        } }},
                    };
                    const valid = !(is_comptime and (layout != .automatic or !has_default)) and
                        !(has_align and layout == .@"packed");
                    var ctx = try AstContext.init(allocator);
                    defer ctx.deinit(allocator);
                    if (valid) {
                        try ctx.emitChecked(allocator, candidate, "LayoutCase", .public);
                        var checked_ast = try ctx.finishOwned(allocator);
                        defer checked_ast.deinit(allocator);
                        try helpers.expectAstGenCleanTree(allocator, checked_ast.tree);
                    } else {
                        try testing.expectError(
                            error.InvalidFieldQualifier,
                            ctx.emitChecked(allocator, candidate, "LayoutCase", .public),
                        );
                    }
                }
            }
        }
    }
}

test "union and enum containers reject non-contiguous fields with Validation parity" {
    try testing.expectEqualStrings(
        "container fields must be one contiguous group",
        Diagnostics.errorDetail(error.NonContiguousFields),
    );
    const sentinel_decl = dsl.declMem("tag", .private, &.{ .value = dsl.one });
    const first_u32 = fieldMem("first", u32_ty, null);
    const second_u8 = fieldMem("second", u8_ty, null);
    const split_cases = [_]struct { []const u8, Container }{
        .{
            "union split by declaration",
            unionOf(.inferred, &.{ first_u32, sentinel_decl, second_u8 }),
        },
        .{
            "union split by test",
            unionOf(.untagged, &.{ first_u32, .{ .@"test" = .{} }, second_u8 }),
        },
        .{
            "enum split by declaration",
            enumOf(null, &.{ tagMem("first"), sentinel_decl, tagMem("second") }),
        },
        .{
            "enum split by test",
            enumOf(u8_ty, &.{
                fieldMem("first", null, dsl.zero),
                .{ .@"test" = .{} },
                fieldMem("second", null, dsl.one),
            }),
        },
    };
    for (split_cases) |case| {
        errdefer std.debug.print("NonContiguousFields case: {s}\n", .{case[0]});
        try expectRawContainerRejected(case[1], error.NonContiguousFields);
        try helpers.expectRejectedBoth(
            .{ .container = &case[1] },
            &case[1],
            "Split",
            error.NonContiguousFields,
            .invalid_descriptor,
            "members[2]",
        );
    }
}

test "packed struct and enum backing types emit parenthesized expressions at default precedence" {
    const cond_wide = comptime dsl.ifExpr(dsl.ident("wide"), u64_ty, u32_ty);
    const cond_enum_tag = comptime dsl.ifExpr(dsl.ident("wide"), u16_ty, u8_ty);
    const cases = [_]struct { []const u8, []const u8, Container, [:0]const u8 }{
        .{
            "packed struct conditional backing",
            "FlexBits",
            dsl.packedStruct(cond_wide, &.{fieldMem("value", u32_ty, null)}),
            "pub const FlexBits = packed struct(if (wide) u64 else u32) { value: u32, };",
        },
        .{
            "enum conditional backing",
            "FlexTag",
            enumOf(cond_enum_tag, &.{fieldMem("ok", null, dsl.zero)}),
            "pub const FlexTag = enum(if (wide) u16 else u8) { ok = 0, };",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Backing precedence case: {s}\n", .{case[0]});
        try helpers.expectRenderedNamed(&case[2], case[1], .public, case[3]);
    }
}

fn sharedContainerAllocationScenario(allocator: Allocator) !void {
    const members = [_]Member{ tagMem("first"), tagMem("second"), tagMem("third") };
    const non_ex_enum: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
        .members = &members,
    };
    const containers = [_]Container{ non_ex_enum, unionOf(.inferred, &members) };
    for (&containers) |*desc| try helpers.renderAndFree(allocator, desc, "Generated", .public);
}

fn structMethodAllocationScenario(allocator: Allocator) !void {
    const method: FnDecl = .{
        .parameters = &.{ dsl.param("value", u32_ty), dsl.param("amount", dsl.ident("u5")) },
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            dsl.constDecl("shifted", null, dsl.bin(.shl, dsl.ident("value"), dsl.ident("amount"))),
            dsl.constDecl("result", null, dsl.ident("shifted")),
            dsl.retStmt(dsl.ident("result")),
        } },
    };
    const decl = structOf(&.{
        fieldMem("answer", u32_ty, dsl.intLit("65")),
        dsl.fnMem("shift", &method, .public),
    });
    try helpers.renderAndFree(allocator, &decl, "Reading", .public);
}

fn packedBuilderAllocationScenario(allocator: Allocator) !void {
    var builder = Builder.init(allocator);
    defer builder.deinit();
    const spec = dsl.packedStruct((try builder.identRaw("u32")).*, &.{
        fieldMem("version", (try builder.identRaw("u8")).*, null),
        fieldMem("flags", (try builder.identRaw("u8")).*, null),
        fieldMem("length", (try builder.identRaw("u16")).*, null),
    });
    const header = try builder.create(Container, spec);
    try helpers.renderAndFree(allocator, header, "PacketHeader", .public);
}

test "container, method, and packed-struct emission clean up allocation failures" {
    inline for (.{
        sharedContainerAllocationScenario,
        structMethodAllocationScenario,
        packedBuilderAllocationScenario,
    }) |scenario| {
        try helpers.checkAllocationFailures(scenario, .{});
    }
}
