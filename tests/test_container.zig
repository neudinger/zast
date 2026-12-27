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
const Expr = zast.Expression;
const FnDecl = zast.FunctionDeclaration;
const Member = Container.Member;

const u8_ty = Expr.ident("u8");
const u16_ty = Expr.ident("u16");
const u32_ty = Expr.ident("u32");
const u64_ty = Expr.ident("u64");
const fieldMem = dsl.fieldMem;
const tagMem = dsl.tagMem;

fn expectRawContainerRejected(declaration: Container, expected_error: anyerror) !void {
    try helpers.expectChildRejected(.type_expr, declaration, expected_error);
    const alloc = testing.allocator;
    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    try testing.expectError(
        expected_error,
        helpers.emitUncheckedDecl(alloc, &context, declaration, "Invalid", .public),
    );
    try helpers.expectUntouchedContext(&context);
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
        const desc = dsl.structOf(struct_members[0..count]);
        try helpers.expectRendered(&desc, expected_source);
    }
}

test "struct declaration borrows members, supports deferred assignment, and escapes names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var members: std.ArrayList(Member) = .empty;
    try members.append(arena.allocator(), fieldMem("count", u32_ty, null));
    const fixed = dsl.structOf(members.items);
    try testing.expect(fixed.members.ptr == members.items.ptr);
    members.items[0].field.name = "changed";
    try helpers.expectRendered(&fixed, "pub const Generated = struct { changed: u32, };");

    var deferred = dsl.structOf(&.{});
    deferred.members = members.items;
    try helpers.expectRendered(&deferred, "pub const Generated = struct { changed: u32, };");
    try helpers.expectRendered(dsl.structOf(&.{}), "pub const Generated = struct {};");

    const escaped = dsl.structOf(&.{fieldMem("@\"error\"", u32_ty, Expr.int(1))});
    try helpers.expectRenderedNamed(
        &escaped,
        "@\"struct\"",
        .public,
        "pub const @\"struct\" = struct { @\"error\": u32 = 1, };",
    );
}

test "struct fields compose types, layouts, declarations, and methods" {
    const composed = dsl.structOf(&.{
        fieldMem("message", dsl.sliceType(u8_ty, true, null), Expr.str("hello")),
        fieldMem("count_ptr", dsl.optType(dsl.singlePtr(u32_ty, true)), Expr.ident("null")),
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

    const default_decl: Decl = .{ .type_expression = u32_ty, .value = Expr.int(7) };
    const counter_decl: Decl = .{
        .kind = .variable,
        .type_expression = u32_ty,
        .value = Expr.int(0),
    };
    const surrounded = dsl.structOf(&.{
        dsl.declMem("default_count", .public, &default_decl),
        fieldMem("count", u32_ty, Expr.ident("default_count")),
        dsl.declMem("counter", .public, &counter_decl),
    });
    try helpers.expectRendered(
        &surrounded,
        "pub const Generated = struct { pub const default_count: u32 = 7; " ++
            "count: u32 = default_count, pub var counter: u32 = 0; };",
    );

    const version_fn: FnDecl = .{
        .return_type = u32_ty,
        .body = .{ .statements = &.{dsl.retStmt(Expr.int(1))} },
    };
    const fn_before_field = dsl.structOf(&.{
        dsl.fnMem("version", &version_fn, .public),
        fieldMem("value", u8_ty, null),
    });
    try helpers.expectRendered(
        &fn_before_field,
        "pub const Generated = struct { pub fn version() u32 { return 1; } value: u8, };",
    );
    try structMethodScenario(testing.allocator);
}

test "emitChild(.type_expr) returns an unregistered struct expression for another construct" {
    const declaration = dsl.structOf(&.{fieldMem("count", u32_ty, null)});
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
        .{ "missing field type", dsl.structOf(&.{tagMem("missing")}), error.MissingFieldType },
        .{
            "split struct fields",
            dsl.structOf(&.{
                fieldMem("first", u32_ty, null),
                dsl.declMem("answer", .private, &.{ .value = Expr.int(42) }),
                fieldMem("second", u32_ty, null),
            }),
            error.NonContiguousFields,
        },
        .{
            "borrowed unnamed param",
            dsl.structOf(&.{dsl.fnMem("invalid", &method, .private)}),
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
    const bit_cast = comptime dsl.builtinCall("@bitCast", &.{Expr.ident("self")});
    const as_raw: FnDecl = .{
        .parameters = &.{dsl.param("self", dsl.builtinCall("@This", &.{}))},
        .return_type = u64_ty,
        .body = .{ .statements = &.{dsl.retStmt(bit_cast)} },
    };
    const wide_hdr = [_]Member{ fieldMem("low", u32_ty, null), fieldMem("high", u32_ty, null) };
    const to_int = [_]Member{dsl.fnMem("toInt", &as_raw, .public)};
    const bw_decl: Decl = .{ .type_expression = u8_ty, .value = Expr.int(64) };
    const bit_width = [_]Member{dsl.declMem("bit_width", .public, &bw_decl)};
    const check = struct {
        fn run(desc: anytype, name: []const u8, tag: Ast.Node.Tag, want: [:0]const u8) !void {
            errdefer std.debug.print("Packed struct case: {s}\n", .{name});
            return helpers.expectRenderedTag(desc, name, .public, .root_init, tag, want);
        }
    }.run;
    try check(dsl.packedStruct(u32_ty, &.{}), "EmptyWord", .container_decl_arg, "pub const " ++
        "EmptyWord = packed struct(u32) {};");
    try check(dsl.packedStruct(u64_ty, &.{}), "EmptyWide", .container_decl_arg, "pub const " ++
        "EmptyWide = packed struct(u64) {};");
    try check(dsl.packedStruct(u32_ty, &.{
        fieldMem("version", u8_ty, null),
        fieldMem("flags", u8_ty, null),
        fieldMem("length", u16_ty, null),
    }), "Header", .container_decl_arg_trailing, "pub const Header = packed struct(u32) " ++
        "{ version: u8, flags: u8, length: u16, };");
    const wide_box = dsl.packedStruct(u64_ty, &(wide_hdr ++ to_int));
    try check(wide_box, "WideWord", .container_decl_arg, "pub const WideWord = packed " ++
        "struct(u64) { low: u32, high: u32, pub fn toInt(self: @This()) u64 " ++
        "{ return @bitCast(self); } };");
    const tag_box = dsl.packedStruct(u64_ty, &(wide_hdr ++ bit_width));
    try check(tag_box, "TaggedWord", .container_decl_arg_trailing, "pub const TaggedWord = " ++
        "packed struct(u64) { low: u32, high: u32, pub const bit_width: u8 = 64; };");
    const anon_packed = dsl.packedStruct(u32_ty, &.{fieldMem("value", u32_ty, null)});
    const alias_decl: Decl = .{ .value = Expr.fromType(&anon_packed) };
    try check(alias_decl, "Alias", .container_decl_arg_trailing, "pub const Alias = " ++
        "packed struct(u32) { value: u32, };");
}

fn packedHeaderScenario(alloc: Allocator) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();

    var backing_buf = "u32".*;
    const empty_packed = try bld.create(
        Container,
        dsl.packedStruct(.{ .identifier = &backing_buf }, &.{}),
    );
    @memcpy(&backing_buf, "u64");
    const header = try bld.create(Container, dsl.packedStruct(u32_ty, &.{
        fieldMem("version", u8_ty, null),
        fieldMem("flags", u8_ty, null),
        fieldMem("length", u16_ty, null),
    }));
    const self_type = try bld.builtinCall("@This", .{});
    const self_low = try bld.field(Expr.ident("self"), "low");
    var wide_bld = bld.containerBuilder(.{ .@"struct" = .{
        .layout = .@"packed",
        .backing_type = u64_ty,
    } }, null);
    try wide_bld.field("low", u32_ty, null, .{});
    try wide_bld.field("high", u32_ty, null, .{});
    try wide_bld.method(
        .public,
        "getLow",
        &.{try bld.param("self", self_type, .{})},
        u32_ty,
        .{try bld.stmtReturn(self_low)},
        .{},
    );
    const wide_with_method = try wide_bld.finish();

    for ([_]struct { *const Container, []const u8, Ast.Node.Tag, [:0]const u8 }{
        .{
            empty_packed,
            "EmptyBits",
            .container_decl_arg,
            "pub const EmptyBits = packed struct(u32) {};",
        },
        .{
            header,
            "PacketHeader",
            .container_decl_arg_trailing,
            "pub const PacketHeader = packed struct(u32) { " ++
                "version: u8, flags: u8, length: u16, };",
        },
        .{
            wide_with_method,
            "SplitWord",
            .container_decl_arg,
            "pub const SplitWord = packed struct(u64) { low: u32, high: u32, " ++
                "pub fn getLow(self: @This()) u32 { return self.low; } };",
        },
    }) |case| {
        var owned = try helpers.emitOwnedDeclaration(alloc, case[0], case[1], .public);
        defer owned.deinit(alloc);
        try testing.expectEqual(case[2], owned.tree.nodeTag(helpers.rootInitNode(&owned.tree)));
        try helpers.expectConstructedAst(alloc, &owned.tree, case[3]);
    }
}

test "Builder.create builds packed structs with explicit backing types" {
    try packedHeaderScenario(testing.allocator);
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

    const list_enum = dsl.enumOf(null, list_members.items);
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
    const array_enum = dsl.enumOf(null, &array_members);
    try testing.expect(array_enum.members.ptr == array_members[0..].ptr);
    try testing.expectEqualStrings("unknown", array_enum.members[0].field.name);
    const empty_enum = dsl.enumOf(null, &.{});
    try testing.expectEqual(@as(usize, 0), empty_enum.members.len);
    var deferred_enum = dsl.enumOf(null, &.{});
    deferred_enum.members = &array_members;

    const shifted = comptime dsl.bin(.shl, Expr.int(1), Expr.int(4));
    var computed = dsl.enumOf(Expr.ident("i16"), &.{});
    computed.members = &.{
        fieldMem("negative", null, dsl.unr(.negation, Expr.int(1))),
        fieldMem("flag", null, shifted),
        fieldMem("negative_flag", null, dsl.unr(.negation, shifted)),
    };
    const is_ok: FnDecl = .{
        .parameters = &.{dsl.param("self", dsl.builtinCall("@This", &.{}))},
        .return_type = Expr.ident("bool"),
        .body = .{ .statements = &.{dsl.retStmt(
            comptime dsl.bin(.equal_equal, Expr.ident("self"), Expr.tag("ok")),
        )} },
    };
    const method_enum = dsl.enumOf(dsl.field(Expr.ident("tags"), "Raw"), &.{
        fieldMem("ok", null, Expr.int(0)),
        dsl.declMem("default_status", .public, &.{ .value = Expr.tag("ok") }),
        dsl.fnMem("isOk", &is_ok, .public),
    });
    for ([_]struct { Container, []const u8, [:0]const u8 }{
        .{ array_enum, "enumName0", "pub const enumName0 = enum { unknown, ok, };" },
        .{ empty_enum, "enumName1", "pub const enumName1 = enum {};" },
        .{ deferred_enum, "enumName", "pub const enumName = enum { unknown, ok, };" },
        .{
            computed,
            "ComputedStatus",
            "pub const ComputedStatus = enum(i16) { negative = -1, flag = 1 << 4, " ++
                "negative_flag = -(1 << 4), };",
        },
        .{
            method_enum,
            "Status",
            "pub const Status = enum(tags.Raw) { ok = 0, pub const default_status = .ok; " ++
                "pub fn isOk(self: @This()) bool { return self == .ok; } };",
        },
    }) |case| try helpers.expectRenderedNamed(&case[0], case[1], .public, case[2]);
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
        var expected: std.Io.Writer.Allocating = .init(builder_alloc);
        try expected.writer.writeAll("pub const BoundaryStatus = enum(u8) {");
        for (schema_values[0..value_count]) |enum_val|
            try expected.writer.print("{s} = {d},", .{ enum_val.name, enum_val.value });
        if (value_count == 255) try expected.writer.writeAll("_,");
        try expected.writer.writeAll("};");
        const enum_decl: Container = .{
            .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = value_count < 256 } },
            .members = members,
        };
        const expected_z = try expected.toOwnedSliceSentinel(0);
        try helpers.expectRenderedNamed(&enum_decl, "BoundaryStatus", .public, expected_z);
    }
}

test "enum validation rejects invalid inferred types before emitting any syntax" {
    for (0..3) |invalid_case| {
        const invalid_members = [_]Member{fieldMem(
            if (invalid_case == 2) "_" else "value",
            null,
            if (invalid_case == 1) Expr.int(0) else null,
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
    const list_union = dsl.unionOf(.inferred, list_members.items);
    try testing.expect(list_union.members.ptr == list_members.items.ptr);
    list_members.items[0].field.name = "changed";
    try helpers.expectRendered(
        &list_union,
        "pub const Generated = union(enum) { changed, number: u32, };",
    );

    const fixed_members = [_]Member{
        tagMem("none"),
        fieldMem("number", u32_ty, null),
        fieldMem("boolean", Expr.ident("bool"), null),
    };
    const fixed_union = dsl.unionOf(.inferred, &fixed_members);
    try testing.expect(fixed_union.members.ptr == fixed_members[0..].ptr);
    var deferred_union = dsl.unionOf(.inferred, &.{});
    deferred_union.members = fixed_members[0..2];
    const typed_members = [_]Member{
        fieldMem("none", Expr.ident("void"), null),
        fieldMem("number", u32_ty, null),
    };
    try helpers.expectRendered(&fixed_union, "pub const Generated = union(enum) " ++
        "{ none, number: u32, boolean: bool, };");
    try helpers.expectRendered(&deferred_union, "pub const Generated = union(enum) " ++
        "{ none, number: u32, };");
    try helpers.expectRendered(dsl.unionOf(.inferred, &.{}), "pub const " ++
        "Generated = union(enum) {};");
    try helpers.expectRendered(dsl.unionOf(.untagged, &typed_members), "pub const Generated = " ++
        "union { none: void, number: u32, };");
    try helpers.expectRendered(dsl.unionOf(.inferred, &typed_members), "pub const Generated = " ++
        "union(enum) { none: void, number: u32, };");
    const u8_union = dsl.unionOf(.{ .backing_type = u8_ty }, &typed_members);
    try helpers.expectRendered(u8_union, "pub const Generated = union(enum(u8)) " ++
        "{ none: void, number: u32, };");
    const kind_ty = dsl.field(Expr.ident("tags"), "Kind");
    const kind_union = dsl.unionOf(.{ .enum_type = kind_ty }, &typed_members);
    try helpers.expectRendered(kind_union, "pub const Generated = union(tags.Kind) " ++
        "{ none: void, number: u32, };");

    var live_members = [_]Member{fieldMem("number", u32_ty, null)};
    const untagged = dsl.unionOf(.untagged, &live_members);
    try helpers.expectRendered(&untagged, "pub const Generated = union { number: u32, };");
    live_members[0].field.type_expression = null;
    try expectRawContainerRejected(untagged, error.MissingFieldType);
}

test "nested container test members preserve trailing layout and reject invalid cases" {
    const allocator = testing.allocator;
    const named_test: Decl.Test = .{
        .name = .{ .string = "\"adds values\"" },
        .body = .{ .statements = &.{
            dsl.constDecl("sum", null, dsl.bin(.add, Expr.int(1), Expr.int(2))),
            dsl.setStmt(Expr.ident("_"), Expr.ident("sum")),
        } },
    };
    const doctest: Decl.Test = .{
        .name = .{ .identifier = "myFunc" },
        .body = .{ .statements = &.{dsl.setStmt(Expr.ident("_"), Expr.ident("myFunc"))} },
    };

    const suite_last = dsl.structOf(&.{
        fieldMem("value", u32_ty, null),
        .{ .@"test" = named_test },
    });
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

    const suite_middle = dsl.structOf(&.{
        fieldMem("value", u32_ty, null),
        .{ .@"test" = doctest },
        dsl.declMem("sentinel", .private, &.{ .value = Expr.int(1) }),
    });
    try helpers.expectRenderedNamed(
        &suite_middle,
        "SuiteMiddle",
        .public,
        "pub const SuiteMiddle = struct { value: u32, " ++
            "test myFunc { _ = myFunc; } const sentinel = 1; };",
    );

    const labeled_suite = dsl.structOf(&.{.{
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

    const split_by_test = dsl.structOf(&.{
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

    const record = dsl.structOf(&.{
        .{ .field = .{
            .is_comptime = true,
            .name = "tag",
            .type_expression = u8_ty,
            .value = Expr.int(1),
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
            .value = Expr.int(42),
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

    const aligned_union = dsl.unionOf(.inferred, &.{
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
        for (0..8) |bits| {
            const is_comptime = bits & 1 != 0;
            const has_align = bits & 2 != 0;
            const has_default = bits & 4 != 0;
            const candidate: Container = .{
                .kind = .{ .@"struct" = .{ .layout = layout } },
                .members = &.{.{ .field = .{
                    .is_comptime = is_comptime,
                    .name = "slot",
                    .type_expression = u32_ty,
                    .alignment = if (has_align) Expr.intPtr(8) else null,
                    .value = if (has_default) Expr.int(1) else null,
                } }},
            };
            const valid = !(is_comptime and (layout != .automatic or !has_default)) and
                !(has_align and layout == .@"packed");
            if (valid) {
                var checked_ast = try helpers.emitOwnedDeclaration(
                    allocator,
                    candidate,
                    "LayoutCase",
                    .public,
                );
                defer checked_ast.deinit(allocator);
                try helpers.expectAstGenCleanTree(allocator, checked_ast.tree);
            } else try helpers.expectCheckedRejected(
                candidate,
                "LayoutCase",
                error.InvalidFieldQualifier,
            );
        }
    }
}

test "union and enum containers reject non-contiguous fields with Validation parity" {
    const sentinel_decl = dsl.declMem("tag", .private, &.{ .value = Expr.int(1) });
    const first_u32 = fieldMem("first", u32_ty, null);
    const second_u8 = fieldMem("second", u8_ty, null);
    for ([_]struct { []const u8, Container }{
        .{ "union decl", dsl.unionOf(.inferred, &.{ first_u32, sentinel_decl, second_u8 }) },
        .{ "union test", dsl.unionOf(.untagged, &.{ first_u32, .{ .@"test" = .{} }, second_u8 }) },
        .{ "enum decl", dsl.enumOf(null, &.{ tagMem("first"), sentinel_decl, tagMem("second") }) },
        .{ "enum test", dsl.enumOf(u8_ty, &.{
            fieldMem("first", null, Expr.int(0)),
            .{ .@"test" = .{} },
            fieldMem("second", null, Expr.int(1)),
        }) },
    }) |case| {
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
    const cond_wide = comptime dsl.ifExpr(Expr.ident("wide"), u64_ty, u32_ty);
    const cond_enum_tag = comptime dsl.ifExpr(Expr.ident("wide"), u16_ty, u8_ty);
    for ([_]struct { []const u8, Container, [:0]const u8 }{
        .{
            "FlexBits",
            dsl.packedStruct(cond_wide, &.{fieldMem("value", u32_ty, null)}),
            "pub const FlexBits = packed struct(if (wide) u64 else u32) { value: u32, };",
        },
        .{
            "FlexTag",
            dsl.enumOf(cond_enum_tag, &.{fieldMem("ok", null, Expr.int(0))}),
            "pub const FlexTag = enum(if (wide) u16 else u8) { ok = 0, };",
        },
    }) |case| try helpers.expectRenderedNamed(&case[1], case[0], .public, case[2]);
}

fn sharedContainerScenario(allocator: Allocator) !void {
    const members = [_]Member{ tagMem("first"), tagMem("second"), tagMem("third") };
    const non_ex_enum: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
        .members = &members,
    };
    try helpers.expectRenderedAlloc(allocator, &non_ex_enum, "Generated", .public, "pub const " ++
        "Generated = enum(u8) { first, second, third, _, };");
    const inf_union = dsl.unionOf(.inferred, &members);
    try helpers.expectRenderedAlloc(allocator, inf_union, "Generated", .public, "pub const " ++
        "Generated = union(enum) { first, second, third, };");
}

fn structMethodScenario(allocator: Allocator) !void {
    const shifted = comptime dsl.bin(.shl, Expr.ident("value"), Expr.ident("amount"));
    const method: FnDecl = .{
        .parameters = &.{ dsl.param("value", u32_ty), dsl.param("amount", Expr.ident("u5")) },
        .return_type = u32_ty,
        .body = .{ .statements = &.{
            dsl.constDecl("shifted", null, shifted),
            dsl.constDecl("result", null, Expr.ident("shifted")),
            dsl.retStmt(Expr.ident("result")),
        } },
    };
    const decl = dsl.structOf(&.{
        fieldMem("answer", u32_ty, Expr.int(65)),
        dsl.fnMem("shift", &method, .public),
    });
    try helpers.expectRenderedAlloc(allocator, &decl, "Reading", .public, "pub const " ++
        "Reading = struct { answer: u32 = 65, pub fn shift(value: u32, amount: u5) u32 " ++
        "{ const shifted = value << amount; const result = shifted; return result; } };");
}

test "container, method, and packed-struct emission clean up allocation failures" {
    inline for (.{
        sharedContainerScenario,
        structMethodScenario,
        packedHeaderScenario,
    }) |scenario| try helpers.checkAllocationFailures(scenario, .{});
}

test "non-exhaustive enums, enum wildcards, and union field values match Zig 0.17.0 AstGen rules" {
    const extra_decl = dsl.declMem("extra", .private, &.{ .value = Expr.int(42) });

    // Non-exhaustive enum with non-field after field fails NonContiguousFields (raw + Validation).
    const split_non_ex: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
        .members = &.{ tagMem("first"), extra_decl },
    };
    try expectRawContainerRejected(split_non_ex, error.NonContiguousFields);
    try helpers.expectRejectedBoth(
        .{ .container = &split_non_ex },
        &split_non_ex,
        "SplitNonEx",
        error.NonContiguousFields,
        .invalid_descriptor,
        "non_exhaustive",
    );

    // Valid non-exhaustive forms (decl before fields, decl-only non-exhaustive, trailing decl
    // after explicit `_`, and escaped `@"_"` tag) render cleanly and pass AstGen.
    const decl_first: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
        .members = &.{ extra_decl, tagMem("first") },
    };
    const decl_only: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
        .members = &.{extra_decl},
    };
    const decl_after_wc: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty } },
        .members = &.{ tagMem("first"), tagMem("_"), extra_decl },
    };
    const quoted_wc: Container = .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty } },
        .members = &.{ tagMem("@\"_\""), tagMem("first") },
    };
    const valued_union = dsl.unionOf(.{ .backing_type = u8_ty }, &.{
        fieldMem("first", u32_ty, Expr.int(1)),
        fieldMem("second", null, Expr.int(2)),
    });
    for ([_]struct { []const u8, Container, [:0]const u8 }{
        .{
            "DeclFirst",
            decl_first,
            "pub const DeclFirst = enum(u8) { const extra = 42; first, _, };",
        },
        .{ "DeclOnly", decl_only, "pub const DeclOnly = enum(u8) { const extra = 42; _, };" },
        .{
            "AfterWc",
            decl_after_wc,
            "pub const AfterWc = enum(u8) { first, _, const extra = 42; };",
        },
        .{ "QuotedWc", quoted_wc, "pub const QuotedWc = enum(u8) { @\"_\", first, };" },
        .{
            "ValuedUnion",
            valued_union,
            "pub const ValuedUnion = union(enum(u8)) { first: u32 = 1, second = 2, };",
        },
    }) |case| try helpers.expectRenderedNamed(&case[1], case[0], .public, case[2]);

    // Enum `_` misuse and union field values on non-`union(enum(T))` fail in raw + Validation.
    const bad_cases = [_]struct { Container, anyerror, []const u8 }{
        .{
            dsl.enumOf(u8_ty, &.{fieldMem("_", null, Expr.int(1))}),
            error.InvalidFieldQualifier,
            "field(\"_\")",
        },
        .{
            dsl.enumOf(u8_ty, &.{ tagMem("_"), tagMem("after") }),
            error.InvalidDeclaration,
            "field(\"after\")",
        },
        .{
            dsl.enumOf(u8_ty, &.{ tagMem("@\"\\x5f\""), tagMem("after") }),
            error.InvalidDeclaration,
            "field(\"after\")",
        },
        .{
            dsl.enumOf(u8_ty, &.{fieldMem("@\"\\u{5f}\"", null, Expr.int(0))}),
            error.InvalidFieldQualifier,
            "field(\"@\\\"\\\\u{5f}\\\"\")",
        },
        .{
            dsl.enumOf(u8_ty, &.{ tagMem("_"), tagMem("_") }),
            error.InvalidDeclaration,
            "field(\"_\")",
        },
        .{
            .{
                .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
                .members = &.{tagMem("_")},
            },
            error.InvalidDeclaration,
            "field(\"_\")",
        },
        .{
            dsl.unionOf(.untagged, &.{fieldMem("first", u32_ty, Expr.int(0))}),
            error.InvalidFieldQualifier,
            "field(\"first\")",
        },
        .{
            dsl.unionOf(.inferred, &.{fieldMem("first", u32_ty, Expr.int(0))}),
            error.InvalidFieldQualifier,
            "field(\"first\")",
        },
        .{
            dsl.unionOf(.{ .enum_type = Expr.ident("Tag") }, &.{
                fieldMem("first", u32_ty, Expr.int(0)),
            }),
            error.InvalidFieldQualifier,
            "field(\"first\")",
        },
    };
    for (bad_cases) |case| {
        try expectRawContainerRejected(case[0], case[1]);
        try helpers.expectRejectedBoth(
            .{ .container = &case[0] },
            &case[0],
            "Invalid",
            case[1],
            .invalid_descriptor,
            case[2],
        );
    }
}
