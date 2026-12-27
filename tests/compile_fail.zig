//! Negative compile-time test cases verifying `@compileError` diagnostics and
//! concrete type-checking across `zast` APIs.
//!
//! Imported by `build.zig`, which materializes each case via `addWriteFiles` and
//! compiles it with `expect_errors = .{ .contains = case.expected }` under both
//! `zig build check` and `zig build test`.

const std = @import("std");

pub const Case = struct {
    name: []const u8,
    source: []const u8,
    expected: []const u8,
    target_query: ?std.Target.Query = null,
};

const Sig = enum { none, alloc, ctx, builder, mut_ptr, mut_slice, sent_slice };
const sigs = [_][]const u8{
    "",
    "alloc: std.mem.Allocator",
    "alloc: std.mem.Allocator, ctx: *zast.AstContext",
    "builder: *zast.Builder",
    "builder: *zast.Builder, ptr: *u32",
    "builder: *zast.Builder, slice: []zast.Expression",
    "builder: *zast.Builder, slice: [:0]const u8",
};

const bad_member_decl =
    "const BadMember = struct { descriptor: zast.Expression, " ++
    "name: []const u8, visibility: zast.Declaration.Visibility };\n";

const specs = [_]struct { struct { Sig, []const u8 }, []const u8, []const u8 }{
    .{
        .{ .ctx, "emit_child_member_shape" },
        "_ = try ctx.emitChild(alloc, .member, zast.Expression{ .identifier = \"val\" });",
        "emitChild(.member) expects .{ .descriptor, .name, .visibility }",
    },
    .{
        .{ .ctx, "emit_child_member_descriptor" },
        "const item: BadMember = .{ .descriptor = .{ .identifier = \"val\" }, " ++
            ".name = \"item\", .visibility = .public };\n    " ++
            "_ = try ctx.emitChild(alloc, .member, item);",
        "unsupported emitChild(.member): emit_child_member_descriptor.BadMember",
    },
    .{
        .{ .ctx, "emit_child_type_expr_block" },
        "_ = try ctx.emitChild(alloc, .type_expr, zast.Block{});",
        "unsupported emitChild(.type_expr): Block",
    },
    .{
        .{ .ctx, "emit_child_node_int" },
        "_ = try ctx.emitChild(alloc, .node, @as(u32, 1));",
        "unsupported emitChild(.node): u32",
    },
    .{
        .{ .alloc, "literal_uint_signed" },
        "_ = try zast.Literal.uint(alloc, .decimal, @as(i32, -1));",
        "expected nonnegative integer, found i32",
    },
    .{
        .{ .alloc, "literal_uint_negative_comptime" },
        "_ = try zast.Literal.uint(alloc, .decimal, -1);",
        "expected nonnegative integer, found comptime_int",
    },
    .{
        .{ .alloc, "literal_int_string" },
        "_ = try zast.Literal.int(alloc, \"not_int\");",
        "expected integer, found *const [7:0]u8",
    },
    .{
        .{ .alloc, "literal_float_int" },
        "_ = try zast.Literal.float(alloc, @as(u32, 1));",
        "expected float, found u32",
    },
    .{
        .{ .none, "expression_from_type_non_pointer" },
        "_ = zast.Expression.fromType(@as(u32, 0));",
        "fromType expects a single-item pointer to a type descriptor",
    },
    .{
        .{ .none, "expression_ident_invalid" },
        "_ = zast.Expression.ident(\"bad name\");",
        "invalid Zig identifier spelling: bad name",
    },
    .{
        .{ .none, "expression_tag_invalid" },
        "_ = zast.Expression.tag(\"123\");",
        "invalid Zig enum literal spelling: 123",
    },
    .{
        .{ .none, "expression_err_invalid" },
        "_ = zast.Expression.err(\"a-b\");",
        "invalid Zig error name: a-b",
    },
    .{
        .{ .ctx, "control_flow_emit_invalid" },
        "_ = try zast.ControlFlow.emit(@as(u32, 0), ctx.emitter(alloc));",
        "unsupported ControlFlow.emit type: u32",
    },
    .{
        .{ .mut_ptr, "builder_mutable_pointer" },
        "_ = try builder.create(*u32, ptr);",
        "Builder expects const pointer, found *u32",
    },
    .{
        .{ .mut_slice, "builder_mutable_slice" },
        "_ = try builder.create([]zast.Expression, slice);",
        "Builder expects const pointer, found []Expression.Expression",
    },
    .{
        .{ .sent_slice, "builder_sentinel_slice" },
        "_ = try builder.create([:0]const u8, slice);",
        "Builder unsupported sentinel slice: [:0]const u8",
    },
    .{
        .{ .builder, "builder_concrete_expr_payload_mismatch" },
        "_ = try builder.expr(.integer_literal, @as(u32, 1));",
        "expected type '[]const u8', found 'u32'",
    },
    .{
        .{ .builder, "builder_concrete_struct_unknown_field" },
        "const leaf: zast.Expression = .{ .identifier = \"item\" };\n    " ++
            "_ = try builder.expr(.postfix, .{ .base = &leaf, .unknown_field = 1 });",
        "no field named 'unknown_field' in struct 'Expression.Expression.Postfix'",
    },
    .{
        .{ .builder, "builder_ambiguous_string_operand" },
        "_ = try builder.binary(.add, \"raw_text\", 1);",
        "(use Expression.ident/Builder.ident or Builder.string for strings)",
    },
    .{
        .{ .builder, "builder_ambiguous_enum_literal_operand" },
        "_ = try builder.binary(.add, .foo, 1);",
        "(use Expression.ident/Builder.ident or Builder.string for strings)",
    },
    .{
        .{ .builder, "builder_fold_binary_empty" },
        "_ = try builder.foldBinary(.add, .{});",
        "foldBinary requires at least one operand",
    },
    .{
        .{ .builder, "builder_fold_binary_empty_array" },
        "const none = [0]zast.Expression{};\n    _ = try builder.foldBinary(.add, none);",
        "foldBinary requires at least one operand",
    },
    .{
        .{ .builder, "builder_type_of_named_struct" },
        "const Local = struct { value: u32 };\n    _ = try builder.typeOf(Local);",
        "Builder.typeOf does not support type: builder_type_of_named_struct.check.Local",
    },
    .{
        .{ .builder, "builder_type_of_comptime_int" },
        "_ = try builder.typeOf(comptime_int);",
        "Builder.typeOf does not support type: comptime_int",
    },
    .{
        .{ .builder, "builder_type_of_generic_comptime_fn" },
        "_ = try builder.typeOf(fn (comptime u32) void);",
        "Builder.typeOf does not support generic function types",
    },
    .{
        .{ .builder, "builder_type_of_generic_anytype_fn" },
        "_ = try builder.typeOf(fn (anytype) void);",
        "Builder.typeOf does not support generic function types",
    },
    .{
        .{ .builder, "builder_type_of_bit_range_ptr" },
        "_ = try builder.typeOf(*align(4:0:1) const u1);",
        "Builder.typeOf does not support packed bit-range pointers: *align(4:0:1) const u1",
    },
    .{
        .{ .builder, "builder_type_of_custom_callconv" },
        "const custom_cc = @unionInit(\n        std.builtin.CallingConvention,\n        " ++
            "@tagName(std.builtin.CallingConvention.c),\n" ++
            "        .{ .incoming_stack_alignment = 16 },\n" ++
            "    );\n    _ = try builder.typeOf(fn () callconv(custom_cc) void);",
        "): non-default options",
    },
    .{
        .{ .builder, "builder_type_of_required_field_callconv" },
        "_ = try builder.typeOf(fn () callconv(.{ .riscv64_interrupt = .{ .mode = .machine } }) " ++
            "void);",
        "Builder.typeOf unsupported calling convention (riscv64_interrupt): non-default options",
    },
    .{
        .{ .none, "expression_type_of_named_struct" },
        "const Local = struct { value: u32 };\n    _ = zast.Expression.typeOf(Local);",
        "Expression.typeOf does not support type: expression_type_of_named_struct.check.Local",
    },
    .{
        .{ .none, "expression_type_of_bit_range_ptr" },
        "_ = zast.Expression.typeOfPtr(*align(4:0:1) const u1);",
        "Expression.typeOf does not support packed bit-range pointers: *align(4:0:1) const u1",
    },
    .{
        .{ .none, "expression_type_of_required_field_callconv" },
        "_ = zast.Expression.typeOf(" ++
            "fn () callconv(.{ .riscv64_interrupt = .{ .mode = .machine } }) void);",
        "Expression.typeOf unsupported calling convention (riscv64_interrupt): non-default options",
    },
    .{
        .{ .none, "declaration_global_rejects_comptime" },
        "_ = zast.Declaration{ .kind = .variable, .is_comptime = true };",
        "no field named 'is_comptime' in struct 'Declaration'",
    },
    .{
        .{ .none, "declaration_local_rejects_modifier" },
        "_ = zast.Declaration.Local{ .name = \"x\", .modifier = .@\"export\" };",
        "no field named 'modifier' in struct 'Declaration.Local'",
    },
    .{
        .{ .alloc, "file_builder_container_invalid_type" },
        "var file = try zast.FileBuilder.init(alloc);\n    " ++
            "try file.container(.public, \"Bad\", @as(u32, 1), .{});",
        "FileBuilder.container expects Container, *const Container, or ContainerBuilder; found u32",
    },
    .{
        .{ .builder, "builder_struct_init_anon_ambiguous_string" },
        "_ = try builder.structInit(null, .{ .name = \"raw\" }, .{});",
        "(use Expression.ident/Builder.ident or Builder.string for strings)",
    },
    .{
        .{ .builder, "builder_struct_init_pair_ambiguous_enum" },
        "_ = try builder.structInit(null, .{.{ \"mode\", .fast }}, .{});",
        "(use Expression.ident/Builder.ident or Builder.string for strings)",
    },
    .{
        .{ .builder, "builder_c_ptr_allowzero" },
        "_ = try builder.cPtr(zast.Expression.ident(\"u8\"), .{ .is_allowzero = true });",
        "no field named 'is_allowzero' in struct 'Builder.CPtrOptions'",
    },
};

pub const cases: []const Case = &cases_blk: {
    var result: [specs.len]Case = undefined;
    for (specs, 0..) |spec, idx| {
        const sig, const name = spec[0];
        const preamble = if (std.mem.eql(u8, name, "emit_child_member_descriptor"))
            bad_member_decl
        else
            "";
        const target_query: ?std.Target.Query = if (std.mem.endsWith(
            u8,
            name,
            "_required_field_callconv",
        ))
            .{ .cpu_arch = .riscv64, .os_tag = .freestanding }
        else
            null;
        result[idx] = .{
            .name = name,
            .source = "const std = @import(\"std\");\nconst zast = @import(\"zast\");\n" ++
                preamble ++ "fn check(" ++ sigs[@backingInt(sig)] ++ ") !void {\n    " ++
                spec[1] ++ "\n}\ncomptime {\n    _ = &check;\n}\n",
            .expected = spec[2],
            .target_query = target_query,
        };
    }
    const final = result;
    break :cases_blk final;
};
