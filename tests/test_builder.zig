//! Unit, parser-differential, lifetime, determinism, and OOM tests for
//! `Identifier`, `NameScope`, `Literal`, and concrete `Builder`.

const builtin = @import("builtin");
const std = @import("std");
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Builder = zast.Builder;
const Container = zast.Container;
const Declaration = zast.Declaration;
const Expression = zast.Expression;
const Field = zast.Field;
const FunctionDeclaration = zast.FunctionDeclaration;
const Identifier = zast.Identifier;
const Literal = zast.Literal;
const NameScope = Identifier.NameScope;

fn expectSingleToken(alloc: Allocator, spelling: []const u8, expected: std.zig.Token.Tag) !void {
    const sentinel = try alloc.dupeSentinel(u8, spelling, 0);
    defer alloc.free(sentinel);
    var tokenizer = std.zig.Tokenizer.init(sentinel);
    const first = tokenizer.next();
    const second = tokenizer.next();
    try testing.expectEqual(expected, first.tag);
    try testing.expectEqual(@as(usize, 0), first.loc.start);
    try testing.expectEqual(spelling.len, first.loc.end);
    try testing.expectEqual(std.zig.Token.Tag.eof, second.tag);
}

test "Identifier escape, validateRaw, and validate enforce exact single-token rules" {
    const alloc = testing.allocator;
    for ([_][2][]const u8{
        .{ "counter", "counter" },              .{ "_hidden", "_hidden" },
        .{ "const", "@\"const\"" },             .{ "error", "@\"error\"" },
        .{ "anytype", "@\"anytype\"" },         .{ "comptime", "@\"comptime\"" },
        .{ "align", "@\"align\"" },             .{ "type", "@\"type\"" },
        .{ "u32", "@\"u32\"" },                 .{ "true", "@\"true\"" },
        .{ "null", "@\"null\"" },               .{ "_", "@\"_\"" },
        .{ "a-b", "@\"a-b\"" },                 .{ "4four", "@\"4four\"" },
        .{ "a b", "@\"a b\"" },                 .{ "a\"b\nc", "@\"a\\\"b\\nc\"" },
        .{ "caf\xc3\xa9", "@\"caf\xc3\xa9\"" }, .{ "\xff", "@\"\\xff\"" },
    }) |entry| {
        errdefer std.debug.print("escape case: {s}\n", .{entry[0]});
        try Identifier.validateRaw(entry[0]);
        const escaped = try Identifier.escape(alloc, entry[0], .{});
        defer alloc.free(escaped);
        try testing.expectEqualStrings(entry[1], escaped);
        try Identifier.validate(.identifier, escaped);
        try expectSingleToken(alloc, escaped, .identifier);
    }

    const cap_flags: std.zig.FormatId.Flags = .{ .allow_underscore = true };
    for ([_][2][]const u8{ .{ "_", "_" }, .{ "const", "@\"const\"" } }) |pair| {
        const cap = try Identifier.escape(alloc, pair[0], cap_flags);
        defer alloc.free(cap);
        try testing.expectEqualStrings(pair[1], cap);
    }

    inline for (.{
        .{ error.EmptyIdentifier, Identifier.validateRaw("") },
        .{ error.InvalidIdentifier, Identifier.validateRaw("a\x00b") },
        .{ error.EmptyIdentifier, Identifier.escape(alloc, "", .{}) },
        .{ error.EmptyIdentifier, Identifier.escape(alloc, "", cap_flags) },
        .{ error.InvalidIdentifier, Identifier.escape(alloc, "\x00", .{}) },
        .{ error.InvalidIdentifier, Identifier.escape(alloc, "a\x00b", .{}) },
        .{ error.InvalidIdentifier, Identifier.escape(alloc, "a\x00b", cap_flags) },
        .{ error.EmptyIdentifier, Identifier.validate(.identifier, "") },
        .{ error.EmptyIdentifier, Identifier.validate(.builtin, "") },
    }) |case| try testing.expectError(case[0], case[1]);

    for ([_][]const u8{
        "counter",    "_",        "u32",        "type",
        "true",       "false",    "null",       "undefined",
        "@\"const\"", "@\"a-b\"", "@\"\\xff\"", "@\"caf\xc3\xa9\"",
    }) |spelling| {
        try Identifier.validate(.identifier, spelling);
        try expectSingleToken(alloc, spelling, .identifier);
    }
    for ([_][]const u8{
        "const",            "error",         "anytype",          "comptime",
        "123",              "a-b",           "a + b",            "a; b",
        " foo",             "foo ",          "\xef\xbb\xbffoo",  "@\"\"",
        "@\"\\x00\"",       "@\"\\u{0}\"",   "@\"a\x00b\"",      "@\"unterminated",
        "@\"bad\\escape\"", "@\"a\" @\"b\"", "@\"line\nbreak\"", "@\"tab\tchar\"",
        "@\"trailing\\",    "@import",
    }) |bad| {
        try testing.expectError(error.InvalidIdentifier, Identifier.validate(.identifier, bad));
    }

    for ([_][]const u8{
        "@import", "@Vector", "@intCast", "@This", "@export", "@extern", "@_x1",
    }) |spelling| {
        try Identifier.validate(.builtin, spelling);
        try expectSingleToken(alloc, spelling, .builtin);
    }
    for ([_][]const u8{
        "import", "@", "@123", "@\"foo\"", "@import(\"std\")", " @import", "@import ", "@a-b",
    }) |bad| try testing.expectError(error.InvalidIdentifier, Identifier.validate(.builtin, bad));
}

test "Literal handles wide ints, signed minInt, bigint strings, strings, chars, and primitives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Base = Literal.Base;

    const bn254_scalar: u256 =
        0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
    inline for (.{
        .{ Base.decimal, 0, "0" },
        .{ Base.decimal, std.math.maxInt(u64), "18446744073709551615" },
        .{ Base.hex, @as(u64, 0xffffffff00000001), "0xffffffff00000001" },
        .{
            Base.hex,
            bn254_scalar,
            "0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47",
        },
        .{
            Base.decimal,
            bn254_scalar,
            "21888242871839275222246405745257275088696311157297823662689037894645226208583",
        },
    }) |case| {
        const got = (try Literal.uint(alloc, case[0], case[1])).integer_literal;
        try testing.expectEqualStrings(case[2], got);
    }

    inline for (.{
        .{ std.math.minInt(i64), "9223372036854775808" },
        .{ std.math.minInt(i128), "170141183460469231731687303715884105728" },
        .{
            std.math.minInt(i256),
            "57896044618658097711785492504343953926634992332820282019728792003956564819968",
        },
        .{ -42, "42" },
        .{ @as(i1, -1), "1" },
    }) |case| {
        const neg = try Literal.int(alloc, case[0]);
        try testing.expectEqual(Expression.UnaryOperator.negation, neg.unary.operator);
        try testing.expectEqualStrings(case[1], neg.unary.operand.integer_literal);
    }
    try testing.expectEqualStrings("7", (try Literal.int(alloc, @as(i32, 7))).integer_literal);
    try testing.expectEqualStrings("0", (try Literal.int(alloc, @as(u0, 0))).integer_literal);

    const big_dec = try Literal.bigUint(
        alloc,
        .decimal,
        "115792089237316195423570985008687907853269984665640564039457584007913129639935",
    );
    try Literal.validate(.integer, big_dec.integer_literal);
    try expectSingleToken(testing.allocator, big_dec.integer_literal, .number_literal);
    for ([_][2][]const u8{
        .{ "dead_beef_0001", "0xdead_beef_0001" },
        .{ "0xffffffff00000001", "0xffffffff00000001" },
    }) |case| {
        const got = (try Literal.bigUint(alloc, .hex, case[0])).integer_literal;
        try testing.expectEqualStrings(case[1], got);
    }
    for ([_][]const u8{ "", "01", "-1", "0x10", "1.5", "1__2", "1_", "1 2" }) |bad|
        try testing.expectError(error.InvalidLiteral, Literal.bigUint(alloc, .decimal, bad));
    for ([_][]const u8{ "", "0x", "0X10", "0x0x1", "0x_1", "0x1_", "0x1__2", "gg", " 1" }) |bad|
        try testing.expectError(error.InvalidLiteral, Literal.bigUint(alloc, .hex, bad));

    for ([_][]const u8{
        "",
        "hello",
        "quote \" slash \\ nl \n cr \r tab \t nul \x00 ctrl \x07 \x7f",
        "utf8 caf\xc3\xa9 \xe2\x9a\xa1 raw \xff line \xe2\x80\xa8 bom \xef\xbb\xbf",
    }) |raw| {
        const expr = try Literal.string(alloc, raw);
        try Literal.validate(.string, expr.string_literal);
        try expectSingleToken(testing.allocator, expr.string_literal, .string_literal);
        const decoded = try std.zig.string_literal.parseAlloc(
            testing.allocator,
            expr.string_literal,
        );
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(raw, decoded);
    }

    for ([_]u21{ 'a', '\'', '\\', '\n', '\r', '\t', 0, 0x7f, '⚡', 0x10ffff }) |codepoint| {
        const expr = try Literal.char(alloc, codepoint);
        try Literal.validate(.char, expr.char_literal);
        try expectSingleToken(testing.allocator, expr.char_literal, .char_literal);
        try testing.expectEqual(
            std.zig.ParsedCharLiteral{ .success = codepoint },
            std.zig.parseCharLiteral(expr.char_literal),
        );
    }
    try testing.expectError(error.InvalidLiteral, Literal.char(alloc, 0x110000));
    try testing.expectEqualStrings("true", Literal.boolean(true).identifier);
    try testing.expectEqualStrings("false", Literal.boolean(false).identifier);
    try testing.expectEqualStrings("null", Literal.null_value.identifier);
    try testing.expectEqualStrings("undefined", Literal.undefined_value.identifier);

    try Literal.validate(.number, "3.14e-2");
    try Literal.validate(.number, "0x1.fp+3");
    for ([_]struct { Literal.Kind, []const u8 }{
        .{ .integer, "3.14" },          .{ .number, "01" },       .{ .number, "1 + 2" },
        .{ .string, "\"unterminated" }, .{ .string, "\"\\y\"" },  .{ .string, "\"a\" \"b\"" },
        .{ .string, "\"\n\"" },         .{ .char, "''" },         .{ .char, "'ab'" },
        .{ .char, "'\\y'" },            .{ .char, "'a' 'b'" },    .{ .char, "'\\u{110000}'" },
        .{ .char, "'\xc3'" },           .{ .char, "'\xe2\x82'" }, .{ .char, "'\xf0\x9f\x98'" },
        .{ .char, "'\xff'" },           .{ .char, "'\x80'" },     .{ .char, "'\xc0\xaf'" },
    }) |bad| try testing.expectError(error.InvalidLiteral, Literal.validate(bad[0], bad[1]));
}

test "Identifier.decode and NameScope normalize collisions, repeat, and guard overflow" {
    const alloc = testing.allocator;
    for ([_][2][]const u8{
        .{ "tmp_0", "tmp_0" },          .{ "@\"tmp_0\"", "tmp_0" },
        .{ "@\"\\x74mp_0\"", "tmp_0" }, .{ "@\"const\"", "const" },
        .{ "@\"a-b\"", "a-b" },         .{ "@\"caf\xc3\xa9\"", "caf\xc3\xa9" },
    }) |entry| {
        const decoded = try Identifier.decode(alloc, entry[0]);
        defer alloc.free(decoded);
        try testing.expectEqualStrings(entry[1], decoded);
    }
    try testing.expectError(error.EmptyIdentifier, Identifier.decode(alloc, ""));
    for ([_][]const u8{ "const", "a-b", "@\"\"", "@\"\\x00\"", "@\"unterminated" }) |bad|
        try testing.expectError(error.InvalidIdentifier, Identifier.decode(alloc, bad));

    var scope: NameScope = .empty;
    defer scope.deinit(alloc);
    for ([_]struct { bool, []const u8, []const u8 }{
        .{ true, "@\"tmp_0\"", "tmp_0" },     .{ false, "tmp_0", "tmp_0" },
        .{ true, "@\"\\x74mp_1\"", "tmp_1" }, .{ true, "u32", "@\"u32\"" },
        .{ false, "u32", "@\"u32\"" },        .{ false, "@path", "@\"@path\"" },
    }) |step| {
        const got = if (step[0])
            try scope.reserveRaw(alloc, step[1])
        else
            try scope.reserve(alloc, step[1]);
        try testing.expectEqualStrings(step[2], got);
    }
    try testing.expectEqualStrings("tmp_2", try scope.fresh(alloc, "tmp"));
    _ = try scope.reserve(alloc, "@\"unterminated");
    const long_raw = "long_ident_" ++ @as([280]u8, @splat('x'));
    _ = try scope.reserve(alloc, long_raw);
    for ([_][]const u8{
        "tmp_0",           "@\"tmp_0\"",
        "@\"\\x74mp_0\"",  "tmp_1",
        "u32",             "@\"u32\"",
        "@path",           "@\"@path\"",
        "@\"unterminated", "@\"@\\\"unterminated\"",
        long_raw,          "@\"" ++ long_raw ++ "\"",
    }) |present| try testing.expect(scope.contains(present));
    try testing.expect(!scope.contains("@other"));
    try testing.expect(!scope.contains("@\"" ++ @as([291]u8, @splat('y')) ++ "\""));

    const prefixes = [_][]const u8{ "tmp", "tmp", "tmp", "a-b", "const", "1lane" };
    const want_seq = [_][]const u8{
        "tmp_1", "tmp_3", "tmp_4", "@\"a-b_1\"", "const_0", "@\"1lane_0\"",
    };
    for (0..2) |_| {
        var run_scope: NameScope = .empty;
        defer run_scope.deinit(alloc);
        try testing.expectEqualStrings("@\"const\"", try run_scope.reserve(alloc, "const"));
        try testing.expect(run_scope.contains("@\"const\""));
        try testing.expectEqualStrings("@\"const\"", try run_scope.reserve(alloc, "const"));
        try testing.expectEqualStrings("@\"u32\"", try run_scope.reserveRaw(alloc, "u32"));
        for ([_][]const u8{ "tmp_0", "tmp_2", "a-b_0" }) |raw| {
            _ = try run_scope.reserve(alloc, raw);
        }
        for (prefixes, want_seq) |prefix, want|
            try testing.expectEqualStrings(want, try run_scope.fresh(alloc, prefix));
        inline for (.{
            .{ error.EmptyIdentifier, run_scope.fresh(alloc, "") },
            .{ error.InvalidIdentifier, run_scope.fresh(alloc, "a\x00b") },
            .{ error.EmptyIdentifier, run_scope.reserve(alloc, "") },
            .{ error.InvalidIdentifier, run_scope.reserveRaw(alloc, "a; b") },
        }) |case| try testing.expectError(case[0], case[1]);
    }

    // BUG-6 regression: NameScope.fresh checks counter overflow BEFORE allocating candidate string.
    var ovf_scope: NameScope = .empty;
    defer ovf_scope.deinit(alloc);
    _ = try ovf_scope.fresh(alloc, "ovf");
    try ovf_scope.reserved.ensureUnusedCapacity(alloc, 1);
    ovf_scope.counters.getPtr("ovf").?.* = std.math.maxInt(usize);
    var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try testing.expectError(error.IndexOverflow, ovf_scope.fresh(zero_alloc.allocator(), "ovf"));
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}

fn buildDynamicFunctionInLoop(bld: *Builder, scratch: Allocator) !*const FunctionDeclaration {
    const field_ty = try bld.ident("Field");
    const input_id = try bld.ident("input");
    const mul_fn = try bld.field(field_ty, "mul");
    _ = try bld.reserveName("Field");
    _ = try bld.reserveName("input");

    var stmts: std.ArrayList(Block.Statement) = .empty;
    defer stmts.deinit(scratch);
    const shared_base = try bld.index(input_id, 0);
    var running = shared_base;
    for (1..4) |step| {
        var name_buf: [16]u8 = undefined;
        const prefix = std.fmt.bufPrint(&name_buf, "step", .{}) catch unreachable;
        const temp_name = try bld.freshName(prefix);
        const elem = try bld.index(input_id, step);
        var temp_args = [_]Expression{ running.*, elem.* };
        const product = try bld.call(mul_fn, &temp_args);
        @memset(&name_buf, 'Z');
        temp_args = .{ (try bld.uint(99)).*, (try bld.uint(99)).* };
        try stmts.append(scratch, try bld.stmtDeclRaw(.constant, temp_name, null, product));
        running = try bld.identRaw(temp_name);
    }
    const final_expr = try bld.callField(field_ty, "add", .{ running, shared_base });
    try stmts.append(scratch, try bld.stmtReturn(final_expr));

    const slice_in = try bld.slice(field_ty, .{ .is_const = true });
    var temp_params = [_]FunctionDeclaration.Parameter{
        try bld.param("Field", Expression.ident("type"), .{ .qualifier = .@"comptime" }),
        try bld.param("input", slice_in, .{}),
    };
    const result = try bld.func(&temp_params, field_ty, stmts.items, .{});
    temp_params[0].name = "CLOBBERED";
    return result;
}

test "Builder deep-copies dynamic loop descriptors, reuses literal slices, and resets cleanly" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    const want_fold: [:0]const u8 =
        \\pub fn foldField(comptime Field: type, input: []const Field) Field {
        \\    const step_0 = Field.mul(input[0], input[1]);
        \\    const step_1 = Field.mul(step_0, input[2]);
        \\    const step_2 = Field.mul(step_1, input[3]);
        \\    return Field.add(step_2, input[0]);
        \\}
    ;
    const generated = try buildDynamicFunctionInLoop(&bld, alloc);
    try helpers.expectRenderedNamed(generated, "foldField", .public, want_fold);

    // Owned literal slices from uint/uintHex/int/bigUint*/string/char reuse pointers in O(1).
    inline for (.{
        .{ try bld.uint(123), "integer_literal" },
        .{ try bld.uintHex(@as(u64, 0xbeef)), "integer_literal" },
        .{ try bld.string("hello"), "string_literal" },
        .{ try bld.char('z'), "char_literal" },
    }) |entry| {
        const dup = try bld.make(Expression, entry[0].*);
        try testing.expectEqual(@field(entry[0].*, entry[1]).ptr, @field(dup, entry[1]).ptr);
    }
    const lit_neg = try bld.int(@as(i64, -99));
    const dup_neg = try bld.make(Expression, lit_neg.*);
    try testing.expectEqual(lit_neg.unary.operand, dup_neg.unary.operand);

    // P1 regression: both .retain_capacity and .free_all reset clone_memo cleanly.
    for ([_]std.heap.ArenaAllocator.ResetMode{ .retain_capacity, .free_all }) |mode| {
        try testing.expect(bld.reset(mode));
        try testing.expectEqualStrings("step_0", try bld.freshName("step"));
        try testing.expect(bld.reset(mode));
        const rebuilt = try buildDynamicFunctionInLoop(&bld, alloc);
        try helpers.expectRenderedNamed(rebuilt, "foldField", .public, want_fold);
    }
}

test "Builder constructs types, operators, access, control flow, and declarations accurately" {
    var bld = Builder.init(testing.allocator);
    defer bld.deinit();

    const u8_ty = Expression.ident("u8");
    const usize_ty = Expression.ident("usize");
    const zero = try bld.uint(0);
    const one = try bld.uint(1);
    const four = try bld.uint(4);

    var status_bld = bld.containerBuilder(.{ .@"enum" = .{
        .backing_type = u8_ty,
        .non_exhaustive = true,
    } }, null);
    try status_bld.enumTag("const", zero);
    try status_bld.enumTag("ready", one);
    const status_enum = try status_bld.finish();
    try helpers.expectRenderedNamed(status_enum, "Status", .public,
        \\pub const Status = enum(u8) {
        \\    @"const" = 0,
        \\    ready = 1,
        \\    _,
        \\};
    );

    var payload_bld = bld.containerBuilder(.{ .@"union" = .inferred }, null);
    try payload_bld.field("empty", null, null, .{});
    try payload_bld.field("code", u8_ty, null, .{});
    const payload_union = try payload_bld.finish();
    try helpers.expectRenderedNamed(payload_union, "Payload", .public,
        \\pub const Payload = union(enum) {
        \\    empty,
        \\    code: u8,
        \\};
    );

    const err_set = try bld.expr(.error_set_type, &.{ "Invalid", try bld.escape("const") });
    const ret_ty = try bld.expr(.error_union_type, .{
        .error_set = err_set,
        .payload_type = Expression.identPtr("usize"),
    });
    const items_ty = try bld.slice(u8_ty, .{ .is_const = true, .sentinel = zero });
    const opt_ptr_ty = try bld.opt(try bld.ptr(u8_ty, .{}));
    const items = Expression.ident("items");
    const total = Expression.ident("total");
    const idx = Expression.ident("index");
    const slot = Expression.ident("slot");

    const init_struct = try bld.structInit(null, &.{
        .{ .name = try bld.escape("const"), .value = Builder.boolean(true).* },
        .{ .name = "label", .value = (try bld.string("a\"b\n")).* },
        .{ .name = "tag", .value = (try bld.enumLit("ready")).* },
        .{ .name = "mark", .value = (try bld.char('\n')).* },
        .{ .name = "neg", .value = (try bld.int(std.math.minInt(i64))).* },
        .{ .name = "empty", .value = Builder.nullExpr().* },
    }, .{ .trailing_comma = true });
    const init_arr = try bld.arrayInit(try bld.array(four, u8_ty), .{ zero, one }, .{});
    const hex_ff = try bld.uintHex(@as(u64, 0xff));
    const negated = try bld.unary(
        .bit_not,
        try bld.expr(.grouped, try bld.binary(.add, total, one)),
    );
    const cond_val = try bld.expr(.@"if", &.{
        .condition = try bld.binary(.equal_equal, idx, zero),
        .then_expression = zero,
        .else_expression = try bld.unary(
            .@"try",
            try bld.callField(Expression.ident("reader"), "get", .{idx}),
        ),
    });
    const cont_stmt = try bld.stmt(.expression, .{ .@"continue" = &.{} });
    const brk_stmt = try bld.stmt(.expression, .{ .@"break" = &.{} });
    const undef_blk: Block = .{ .statements = &.{.{ .expression = Builder.undefExpr().* }} };
    const cont_assign: zast.ControlFlow.ContinueExpression = .{ .assignment = .{
        .target = total,
        .value = (try bld.binary(.add, total, one)).*,
    } };
    const head_slice = try bld.expr(.postfix, .{
        .base = Expression.identPtr("items"),
        .operation = .{ .slice = &.{ .start = zero, .end = one, .sentinel = zero } },
    });
    const casted_expr = try bld.builtinCall("@intCast", .{hex_ff});
    const deref_out = try bld.deref(try bld.expr(.postfix, .{
        .base = Expression.identPtr("maybe_out"),
        .operation = .unwrap_optional,
    }));

    var fn_body = bld.blockBuilder(null);
    _ = try fn_body.varDecl("total", usize_ty, zero);
    _ = try fn_body.let("head", head_slice);
    try fn_body.assign(deref_out, try bld.index(items, zero));
    _ = try fn_body.let("cfg", init_struct);
    _ = try fn_body.let("buf", init_arr);
    _ = try fn_body.let("casted", casted_expr);
    _ = try fn_body.let("inv", negated);
    try fn_body.append(.{ .expression = .{ .block = &undef_blk } });
    try fn_body.append(.{ .@"for" = &.{
        .inputs = &.{ .{ .expression = items }, dsl.rangeInput(zero.*, null) },
        .captures = &.{ dsl.cap("slot", false), dsl.cap("index", false) },
        .body = try bld.body(.{
            try bld.stmt(.@"if", &.{
                .condition = try bld.binary(.equal_equal, slot, zero),
                .then_body = .{ .statement = &cont_stmt },
            }),
            try bld.stmtAssign(total, cond_val),
        }),
    } });
    try fn_body.append(.{ .@"for" = &.{
        .is_inline = true,
        .inputs = &.{dsl.rangeInput(zero.*, four.*)},
        .captures = &.{dsl.cap("_", false)},
        .body = try bld.body(.{
            try bld.stmtAssign(Expression.ident("_"), try bld.unary(.address_of, total)),
        }),
    } });
    try fn_body.append(.{ .@"while" = &.{
        .condition = try bld.binary(.less_than, total, four),
        .continue_expression = &cont_assign,
        .body = try bld.body(.{brk_stmt}),
    } });
    try fn_body.ret(total);

    const kitchen_fn = try bld.func(&.{
        try bld.param("items", items_ty, .{}),
        try bld.param("maybe_out", opt_ptr_ty, .{}),
        try bld.param("reader", null, .{}),
        try bld.param("_", usize_ty, .{}),
    }, ret_ty, &fn_body, .{});

    var record_bld = bld.containerBuilder(.{ .@"struct" = .{} }, null);
    try record_bld.field("count", usize_ty, zero, .{});
    try record_bld.constDecl(.public, "Prime", null, try bld.bigUintHex("ffffffff00000001"));
    try record_bld.constDecl(.public, "Kind", null, Expression.fromType(status_enum));
    try record_bld.addMember(dsl.fnMem("run", kitchen_fn, .public));
    const record = try record_bld.finish();
    try helpers.expectRenderedNamed(record, "Record", .public,
        \\pub const Record = struct {
        \\    count: usize = 0,
        \\    pub const Prime = 0xffffffff00000001;
        \\    pub const Kind = enum(u8) {
        \\        @"const" = 0,
        \\        ready = 1,
        \\        _,
        \\    };
        \\    pub fn run(
        \\        items: [:0]const u8,
        \\        maybe_out: ?*u8,
        \\        reader: anytype,
        \\        _: usize
        \\    ) error{ Invalid, @"const" }!usize {
        \\        var total: usize = 0;
        \\        const head = items[0..1 :0];
        \\        maybe_out.?.* = items[0];
        \\        const cfg = .{
        \\            .@"const" = true,
        \\            .label = "a\"b\n",
        \\            .tag = .ready,
        \\            .mark = '\n',
        \\            .neg = -9223372036854775808,
        \\            .empty = null,
        \\        };
        \\        const buf = [4]u8{ 0, 1 };
        \\        const casted = @intCast(0xff);
        \\        const inv = ~(total + 1);
        \\        {
        \\            undefined;
        \\        }
        \\        for (items, 0..) |slot, index| {
        \\            if (slot == 0) continue;
        \\            total = if (index == 0) 0 else try reader.get(index);
        \\        }
        \\        inline for (0..4) |_| {
        \\            _ = &total;
        \\        }
        \\        while (total < 4) : (total = total + 1) {
        \\            break;
        \\        }
        \\        return total;
        \\    }
        \\};
    );

    const OpaqueType = struct {
        pub fn emitType(
            _: *const @This(),
            alloc: Allocator,
            ctx: *AstContext,
        ) zast.EmitError!std.zig.Ast.Node.Index {
            return ctx.emitChild(alloc, .node, dsl.u16_ty);
        }
    };
    const opaque_desc: OpaqueType = .{};
    const opaque_expr = try bld.create(Expression, Expression.fromType(&opaque_desc));
    try helpers.expectRenderedNamed(
        Declaration{ .value = opaque_expr.* },
        "OpaqueAlias",
        .public,
        "pub const OpaqueAlias = u16;",
    );

    const bad_enum = dsl.enumOf(dsl.ident("a; b"), &.{});
    inline for (.{
        .{ error.InvalidIdentifier, bld.identRaw("a; b") },
        .{ error.InvalidIdentifier, bld.builtinCall("bad", .{}) },
        .{ error.InvalidIdentifier, bld.create(Container, bad_enum) },
        .{ error.InvalidLiteral, bld.bigUintDecimal("01") },
        .{ error.InvalidLiteral, bld.char(0x110000) },
    }) |case| try testing.expectError(case[0], case[1]);
}

test "Builder freshName and escape slices reuse arena storage in O(1) without double-escaping" {
    var bld = Builder.init(testing.allocator);
    defer bld.deinit();

    const u32_ty = Expression.ident("u32");
    const first = try bld.freshName("a-b");
    const second = try bld.freshName("a-b");
    const kw_tmp = try bld.freshName("const");
    try testing.expectEqualStrings("@\"a-b_0\"", first);
    try testing.expectEqualStrings("@\"a-b_1\"", second);
    try testing.expectEqualStrings("const_0", kw_tmp);

    const total = try bld.foldBinary(.add, .{
        try bld.identRaw(first),
        try bld.identRaw(second),
        try bld.identRaw(kw_tmp),
    });
    const calc_fn = try bld.func(&.{}, u32_ty, .{
        try bld.stmtDeclRaw(.constant, first, null, 1),
        try bld.stmtDeclRaw(.variable, second, u32_ty, 2),
        try bld.stmtDeclRaw(.constant, kw_tmp, null, 3),
        try bld.stmtReturn(total),
    }, .{});
    try helpers.expectRenderedNamed(calc_fn, "compute", .public,
        \\pub fn compute() u32 {
        \\    const @"a-b_0" = 1;
        \\    var @"a-b_1": u32 = 2;
        \\    const const_0 = 3;
        \\    return @"a-b_0" + @"a-b_1" + const_0;
        \\}
    );

    const zero = try bld.uint(0);
    for ([_]@FieldType(Declaration, "kind"){ .constant, .variable }) |kind| {
        try testing.expectError(error.EmptyIdentifier, bld.stmtDeclRaw(kind, "", null, zero));
        for ([_][]const u8{ "_", "u32", "const", "a-b", "a; b" }) |bad_name| {
            const res = bld.stmtDeclRaw(kind, bad_name, null, zero);
            try testing.expectError(error.InvalidIdentifier, res);
        }
    }

    const esc_kw = try bld.escape("const");
    const esc_cap = try bld.escapeCapture("const");
    const esc_disc = try bld.escapeCapture("_");
    try testing.expectEqualStrings("@\"const\"", esc_kw);
    try testing.expectEqualStrings("@\"const\"", esc_cap);
    try testing.expectEqualStrings("_", esc_disc);

    const val = try bld.ident("val");
    const decl_stmt = try bld.stmtDeclRaw(.constant, esc_kw, null, zero);
    const catch_expr = try bld.expr(.@"catch", .{ .left = val, .capture = esc_cap, .right = zero });
    const for_stmt = try bld.stmt(.@"for", &.{
        .inputs = &.{.{ .expression = val.* }},
        .captures = &.{dsl.cap(esc_disc, false)},
        .body = .{ .block = .{} },
    });
    try testing.expectEqual(esc_kw.ptr, decl_stmt.declaration.name.ptr);
    try testing.expectEqual(esc_cap.ptr, catch_expr.@"catch".capture.?.ptr);
    try testing.expectEqual(esc_disc.ptr, for_stmt.@"for".captures[0].name.ptr);

    const demo_fn = try bld.func(&.{try bld.param("val", null, .{})}, u32_ty, .{
        decl_stmt,
        for_stmt,
        try bld.stmtReturn(catch_expr),
    }, .{});
    try helpers.expectRenderedNamed(demo_fn, "escapeReuse", .public,
        \\pub fn escapeReuse(val: anytype) u32 {
        \\    const @"const" = 0;
        \\    for (val) |_| {}
        \\    return val catch |@"const"| 0;
        \\}
    );
}

fn buildFromMutableStackBuffers(bld: *Builder) !struct {
    record: *const Container,
    tagged: *const Container,
    status: *const Container,
} {
    var ident_buf = "alpha".*;
    var field_buf = "value".*;
    var type_buf = "u32".*;
    var tag_buf = "u8".*;
    var param_buf = "input".*;
    var local_buf = "local".*;
    var cap_buf = "item".*;

    var stack_ident: Expression = .{ .identifier = &ident_buf };
    var stack_type: Expression = .{ .identifier = &type_buf };
    var stack_tag: Expression = .{ .identifier = &tag_buf };
    var stack_field: Expression = .{
        .postfix = .{ .base = &stack_ident, .operation = .{ .field = &field_buf } },
    };
    var stack_inner: Block.Statement = .{ .expression = .{ .@"return" = &stack_field } };
    var stack_inner_stmts = [_]Block.Statement{stack_inner};
    var stack_nested_blk: Block = .{ .statements = &stack_inner_stmts };
    var stack_for: zast.ControlFlow.For = .{
        .inputs = &.{.{ .expression = stack_ident }},
        .captures = &.{dsl.cap(&cap_buf, false)},
        .body = .{ .statement = &stack_inner },
    };
    var stack_body = [_]Block.Statement{
        .{ .declaration = .{
            .name = &local_buf,
            .type_expression = &stack_type,
            .value = &stack_ident,
        } },
        .{ .@"for" = &stack_for },
        .{ .expression = .{ .block = &stack_nested_blk } },
    };
    var stack_params = [_]FunctionDeclaration.Parameter{
        FunctionDeclaration.Parameter.typed(&param_buf, stack_type),
    };
    const copied_fn = try bld.create(FunctionDeclaration, .{
        .parameters = &stack_params,
        .return_type = stack_type,
        .body = .{ .statements = &stack_body },
    });
    var stack_decl: Declaration = .{ .type_expression = stack_type, .value = stack_ident };
    var stack_mems = [_]Container.Member{
        dsl.fieldMem(&field_buf, stack_type, stack_ident),
        dsl.declMem(&local_buf, .public, &stack_decl),
        dsl.fnMem(&param_buf, copied_fn, .public),
    };
    const record = try bld.create(Container, dsl.structOf(&stack_mems));
    var union_mems = [_]Container.Member{dsl.fieldMem(&field_buf, stack_type, null)};
    const tag_kind: Container.UnionTag = .{ .backing_type = stack_tag };
    const tagged = try bld.create(Container, dsl.unionOf(tag_kind, &union_mems));
    var enum_mems = [_]Container.Member{dsl.fieldMem(&field_buf, null, dsl.one)};
    const status = try bld.create(Container, .{
        .kind = .{ .@"enum" = .{
            .backing_type = .{ .identifier = &tag_buf },
            .non_exhaustive = true,
        } },
        .members = &enum_mems,
    });

    for ([_][]u8{
        &ident_buf, &field_buf, &type_buf, &tag_buf, &param_buf, &local_buf, &cap_buf,
    }) |buf| @memset(buf, 'Z');
    for ([_]*Expression{ &stack_ident, &stack_type, &stack_tag, &stack_field }) |slot|
        slot.* = dsl.intLit("999");
    stack_inner = .{ .expression = .{ .@"continue" = &.{} } };
    stack_inner_stmts[0] = stack_inner;
    stack_nested_blk = .{};
    stack_for.inputs = &.{};
    stack_body[0] = stack_inner;
    stack_params[0] = FunctionDeclaration.Parameter.anytypeParam("CLOBBER");
    stack_decl = .{ .kind = .variable, .value = dsl.zero };
    for ([_]*Container.Member{ &stack_mems[0], &union_mems[0], &enum_mems[0] }) |mem|
        mem.* = dsl.tagMem("CLOBBER");
    return .{ .record = record, .tagged = tagged, .status = status };
}

test "Builder deep-copies external buffers across expressions, statements, and aggregates" {
    var bld = Builder.init(testing.allocator);
    defer bld.deinit();

    const built = try buildFromMutableStackBuffers(&bld);
    try helpers.expectRenderedNamed(built.record, "Record", .public,
        \\pub const Record = struct {
        \\    value: u32 = alpha,
        \\    pub const local: u32 = alpha;
        \\    pub fn input(input: u32) u32 {
        \\        const local: u32 = alpha;
        \\        for (alpha) |item| return alpha.value;
        \\        {
        \\            return alpha.value;
        \\        }
        \\    }
        \\};
    );
    try helpers.expectRenderedNamed(built.tagged, "Tagged", .public,
        \\pub const Tagged = union(enum(u8)) {
        \\    value: u32,
        \\};
    );
    try helpers.expectRenderedNamed(built.status, "Status", .public,
        \\pub const Status = enum(u8) {
        \\    value = 1,
        \\    _,
        \\};
    );

    var shared = try bld.ident("seed");
    for (0..30) |_| shared = try bld.binary(.add, shared, shared);
    try testing.expectEqual(Expression.BinaryOperator.add, shared.binary.operator);
    try testing.expectEqual(shared.binary.left, shared.binary.right);
}

fn expectBadBox(
    bld: *Builder,
    err: anyerror,
    kind: Container.Kind,
    members: []const Container.Member,
) !void {
    try testing.expectError(err, bld.create(Container, .{ .kind = kind, .members = members }));
}

test "Builder validates aggregate and nested external expression spellings recursively" {
    var bld = Builder.init(testing.allocator);
    defer bld.deinit();

    const u32_ty = try bld.identRaw("u32");
    const u8_ty = try bld.identRaw("u8");
    const zero = try bld.uint(0);
    const callee = try bld.ident("add");
    const valid_fn = try bld.create(FunctionDeclaration, .{});
    const valid_decl = try bld.create(Declaration, .{ .value = zero.* });
    const bad_id_err = error.InvalidIdentifier;

    const struct_k: Container.Kind = .{ .@"struct" = .{} };
    const enum_u8: Container.Kind = .{ .@"enum" = .{ .backing_type = u8_ty.* } };
    for ([_]struct { []const u8, anyerror }{
        .{ "", error.EmptyIdentifier }, .{ "a-b", bad_id_err },  .{ "const", bad_id_err },
        .{ "u32", bad_id_err },         .{ "a; b", bad_id_err },
    }) |case| {
        const params = [_]FunctionDeclaration.Parameter{
            FunctionDeclaration.Parameter.typed(case[0], u32_ty.*),
        };
        const fn_res = bld.create(FunctionDeclaration, .{ .parameters = &params });
        try testing.expectError(case[1], fn_res);
    }

    for ([_][]const u8{ "a-b", "_", "u32", "const" }) |bad_name| {
        const bad_stmt: Block.Statement = .{ .declaration = .{ .name = bad_name, .value = zero } };
        const body: Block = .{ .statements = &.{bad_stmt} };
        try testing.expectError(bad_id_err, bld.make(Block, body));
        try testing.expectError(bad_id_err, bld.create(FunctionDeclaration, .{ .body = body }));
        try expectBadBox(&bld, bad_id_err, struct_k, &.{dsl.fnMem(bad_name, valid_fn, .private)});
        const bad_decl = dsl.declMem(bad_name, .private, valid_decl);
        try expectBadBox(&bld, bad_id_err, struct_k, &.{bad_decl});
    }

    const bad_cap_blk: Block = .{ .statements = &.{.{ .@"for" = &.{
        .inputs = &.{.{ .expression = zero.* }},
        .captures = &.{dsl.cap("a-b", false)},
        .body = .{ .block = .{} },
    } }} };
    try testing.expectError(bad_id_err, bld.stmt(.expression, .{ .block = &bad_cap_blk }));

    for ([_]struct { []const u8, anyerror }{
        .{ "", error.EmptyIdentifier }, .{ "a-b", bad_id_err },
        .{ "const", bad_id_err },       .{ "a; b", bad_id_err },
    }) |case| {
        try expectBadBox(&bld, case[1], enum_u8, &.{dsl.tagMem(case[0])});
        const bad_back: Container.Kind = .{
            .@"enum" = .{ .backing_type = .{ .identifier = case[0] } },
        };
        try expectBadBox(&bld, case[1], bad_back, &.{});
        if (case[0].len != 0) {
            try expectBadBox(&bld, case[1], struct_k, &.{dsl.fieldMem(case[0], u32_ty.*, null)});
            try expectBadBox(&bld, case[1], .{ .@"union" = .inferred }, &.{dsl.tagMem(case[0])});
        }
    }

    const bad_id: Expression = .{ .identifier = "left + 1" };
    inline for (.{
        bld.stmtReturn(&bad_id),
        bld.binary(.add, &bad_id, zero),
        bld.call(callee, .{bad_id}),
        bld.create(FunctionDeclaration, .{
            .return_type = u32_ty.*,
            .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &bad_id } }} },
        }),
    }) |res| try testing.expectError(bad_id_err, res);
    try expectBadBox(&bld, bad_id_err, struct_k, &.{dsl.fieldMem("slot", u32_ty.*, bad_id)});
    try expectBadBox(&bld, bad_id_err, enum_u8, &.{dsl.fieldMem("first", null, bad_id)});
    try expectBadBox(&bld, bad_id_err, .{ .@"union" = .{ .enum_type = bad_id } }, &.{});

    const bad_init: Expression.Initializer = .{
        .entries = .{ .fields = &.{.{ .name = "a-b", .value = zero.* }} },
    };
    const bad_if_pay: zast.ControlFlow.IfExpression = .{
        .condition = zero,
        .payload_capture = dsl.cap("u32", false),
        .then_expression = zero,
        .else_expression = zero,
    };
    const bad_if_else: zast.ControlFlow.IfExpression = .{
        .condition = zero,
        .then_expression = zero,
        .else_capture = "a-b",
        .else_expression = zero,
    };
    const bad_lit = error.InvalidLiteral;
    for ([_]struct { Expression, anyerror }{
        .{ .{ .identifier = "" }, error.EmptyIdentifier },
        .{ .{ .identifier = "const" }, bad_id_err },
        .{ .{ .enum_literal = "a-b" }, bad_id_err },
        .{ .{ .postfix = .{ .base = zero, .operation = .{ .field = "a-b" } } }, bad_id_err },
        .{ .{ .builtin_call = .{ .name = "import", .arguments = &.{} } }, bad_id_err },
        .{ .{ .error_set_type = &.{"a-b"} }, bad_id_err },
        .{ .{ .initializer = &bad_init }, bad_id_err },
        .{ .{ .@"if" = &bad_if_pay }, bad_id_err },
        .{ .{ .@"if" = &bad_if_else }, bad_id_err },
        .{ .{ .integer_literal = "01" }, bad_lit },
        .{ .{ .integer_literal = "1 + 2" }, bad_lit },
        .{ .{ .integer_literal = "3.14" }, bad_lit },
        .{ .{ .string_literal = "\"unterminated" }, bad_lit },
        .{ .{ .char_literal = "'\xc3'" }, bad_lit },
        .{ .{ .char_literal = "'ab'" }, bad_lit },
    }) |case| try testing.expectError(case[1], bld.stmtReturn(&case[0]));
}

fn countDistinctCallSlices(
    alloc: Allocator,
    expr: Expression,
    seen: *std.AutoHashMapUnmanaged(usize, void),
) !void {
    if (expr != .call) return;
    const addr = @intFromPtr(expr.call.arguments.ptr);
    if (seen.contains(addr)) return;
    try seen.put(alloc, addr, {});
    for (expr.call.arguments) |arg| try countDistinctCallSlices(alloc, arg, seen);
}

fn expectDistinctCallSlices(
    alloc: Allocator,
    fn_decl: *const FunctionDeclaration,
    expected_count: usize,
    addrs: []const usize,
    must_contain: bool,
) !void {
    var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer seen.deinit(alloc);
    try countDistinctCallSlices(alloc, fn_decl.body.statements[0].expression.@"return".?.*, &seen);
    try testing.expectEqual(expected_count, seen.count());
    for (addrs) |addr| try testing.expectEqual(must_contain, seen.contains(addr));
}

test "Builder preserves shared call and argument slices without exponential cloning" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    const u32_ty = try bld.identRaw("u32");
    const add_fn = try bld.ident("add");
    const depth = 16;

    var owned_slices: [depth]usize = undefined;
    var owned_acc = try bld.ident("seed");
    for (0..depth) |level| {
        owned_acc = try bld.call(add_fn, .{ owned_acc, owned_acc });
        owned_slices[level] = @intFromPtr(owned_acc.call.arguments.ptr);
    }
    const owned_fn = try bld.func(&.{}, u32_ty, .{try bld.stmtReturn(owned_acc)}, .{});
    try expectDistinctCallSlices(alloc, owned_fn, depth, &owned_slices, true);

    var ext_seed_buf = "seed".*;
    var ext_callee_buf = "add".*;
    const ext_callee: Expression = .{ .identifier = &ext_callee_buf };
    var ext_args: [depth][2]Expression = undefined;
    var ext_calls: [depth]Expression = undefined;
    var forbidden: [depth]usize = undefined;
    for (0..depth) |level| {
        const prev: Expression = if (level == 0)
            .{ .identifier = &ext_seed_buf }
        else
            ext_calls[level - 1];
        ext_args[level] = .{ prev, prev };
        ext_calls[level] = .{ .call = .{ .callee = &ext_callee, .arguments = &ext_args[level] } };
        forbidden[level] = @intFromPtr(&ext_args[level]);
    }
    const ext_fn = try bld.create(FunctionDeclaration, .{
        .return_type = u32_ty.*,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &ext_calls[depth - 1] } }} },
    });
    @memset(&ext_seed_buf, 'Z');
    @memset(&ext_callee_buf, 'Z');
    for (&ext_args) |*pair| pair.* = .{ dsl.intLit("9"), dsl.intLit("9") };
    try expectDistinctCallSlices(alloc, ext_fn, depth, &forbidden, false);

    var small_seed = "val".*;
    var small_name = "mix".*;
    const small_callee: Expression = .{ .identifier = &small_name };
    var args_zero = [_]Expression{ .{ .identifier = &small_seed }, .{ .identifier = &small_seed } };
    const call_zero: Expression = .{
        .call = .{ .callee = &small_callee, .arguments = &args_zero },
    };
    var args_one = [_]Expression{ call_zero, call_zero };
    const call_one: Expression = .{ .call = .{ .callee = &small_callee, .arguments = &args_one } };
    const small_fn = try bld.create(FunctionDeclaration, .{
        .return_type = u32_ty.*,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &call_one } }} },
    });
    @memset(&small_seed, 'Z');
    @memset(&small_name, 'Z');
    args_zero[0] = dsl.zero;
    args_one[0] = dsl.zero;
    try helpers.expectRenderedNamed(small_fn, "diamond", .public,
        \\pub fn diamond() u32 {
        \\    return mix(mix(val, val), mix(val, val));
        \\}
    );
}

const W6Spec = struct {
    doc: []const u8,
    test_name: []const u8,
    lib: []const u8,
    section: []const u8,
    ml_lines: []const []const u8,
    err_name: []const u8,
    export_full: bool = false,
};

const W6Bundle = struct {
    root_decl: *const Declaration,
    varargs_fn: *const FunctionDeclaration,
    box: *const Container,
    ml_decl: *const Declaration,
    err_decl: *const Declaration,
    ptr_decl: *const Declaration,
    built_test: Declaration.Test,

    fn emit(self: W6Bundle, alloc: Allocator, ctx: *AstContext, names: [6][]const u8) !void {
        inline for (.{
            self.root_decl, self.varargs_fn, self.box, self.ml_decl, self.err_decl, self.ptr_decl,
        }, 0..) |item, idx| try ctx.emitChecked(alloc, item, names[idx], .public);
        try ctx.emitRoot(alloc, .@"test", self.built_test, .{});
    }
};

fn buildW6Bundle(bld: *Builder, spec: W6Spec) !W6Bundle {
    const generic_space = try bld.enumLit("generic");
    const align_eight = try bld.uint(8);
    const u8_ty = try bld.identRaw("u8");
    const u32_ty = try bld.identRaw("u32");
    const c_int_ty = try bld.identRaw("c_int");
    const section_expr = try bld.expr(.string_literal, spec.section);
    const ml_expr = try bld.expr(.multiline_string_literal, spec.ml_lines);
    const err_expr = try bld.expr(.error_value, spec.err_name);
    const unreach_expr = try bld.expr(.unreachable_literal, {});
    const ptr_expr = try bld.ptr(u8_ty, .{
        .alignment = if (spec.export_full) align_eight else null,
        .@"addrspace" = generic_space,
        .is_const = spec.export_full,
    });
    const root_decl = try bld.create(Declaration, if (spec.export_full) .{
        .doc_comment = spec.doc,
        .kind = .variable,
        .modifier = .@"export",
        .is_threadlocal = true,
        .type_expression = u32_ty.*,
        .alignment = align_eight,
        .@"addrspace" = generic_space,
        .@"linksection" = section_expr,
        .value = (try bld.uint(7)).*,
    } else .{
        .doc_comment = spec.doc,
        .kind = .variable,
        .modifier = .{ .@"extern" = spec.lib },
        .type_expression = c_int_ty.*,
    });
    const varargs_fn = try bld.create(FunctionDeclaration, .{
        .doc_comment = spec.doc,
        .modifier = .{ .@"extern" = spec.lib },
        .parameters = &.{FunctionDeclaration.Parameter.typed("code", u32_ty.*)},
        .is_var_args = true,
        .@"addrspace" = generic_space,
        .@"linksection" = section_expr,
        .return_type = c_int_ty.*,
    });
    const built_test = try bld.make(Declaration.Test, .{
        .name = .{ .string = spec.test_name },
        .body = .{ .statements = &.{try bld.stmt(.expression, unreach_expr.*)} },
    });
    const box = try bld.create(Container, .{
        .doc_comment = spec.doc,
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{
                .doc_comment = spec.doc,
                .is_comptime = true,
                .name = "tag",
                .type_expression = u8_ty.*,
                .alignment = align_eight,
                .value = (try bld.uint(1)).*,
            } },
            .{ .@"test" = built_test },
        },
    });
    return .{
        .root_decl = root_decl,
        .varargs_fn = varargs_fn,
        .box = box,
        .ml_decl = try bld.create(Declaration, .{ .value = ml_expr.* }),
        .err_decl = try bld.create(Declaration, .{ .value = err_expr.* }),
        .ptr_decl = try bld.create(Declaration, .{ .value = ptr_expr.* }),
        .built_test = built_test,
    };
}

test "Builder deep-clones and validates container, function_type, and all W6 syntax features" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // 1. Container & function_type deep-clone from mutable stack buffers.
    var field_name = "count".*;
    var field_type_name = "u32".*;
    const f_type: Expression = .{ .identifier = &field_type_name };
    var fields = [_]Container.Member{dsl.fieldMem(&field_name, f_type, null)};
    var local_box = dsl.structOf(&fields);
    const via_expr = try bld.expr(.container, &local_box);
    const via_from_type = try bld.create(Expression, Expression.fromType(&local_box));
    try testing.expect(via_from_type.* == .container);

    var ret_name = "bool".*;
    var params = [_]FunctionDeclaration.Parameter{.{ .type_spec = .{ .explicit = f_type } }};
    var local_fn: FunctionDeclaration = .{
        .parameters = &params,
        .return_type = .{ .identifier = &ret_name },
    };
    const fn_type_expr = try bld.expr(.function_type, &local_fn);

    for ([_][]u8{ &field_name, &field_type_name, &ret_name }) |buf| @memset(buf, 'Z');
    fields[0] = dsl.fieldMem("mutated", dsl.ident("i8"), null);
    local_box.members = &.{};
    params[0] = .{ .type_spec = .{ .explicit = dsl.ident("i8") } };
    local_fn.parameters = &.{};

    for ([_]struct { *const Expression, []const u8, [:0]const u8 }{
        .{ via_expr, "ViaExpr", "pub const ViaExpr = struct {\n    count: u32,\n};" },
        .{ via_from_type, "ViaFromType", "pub const ViaFromType = struct {\n    count: u32,\n};" },
        .{ fn_type_expr, "FnType", "pub const FnType = fn (u32) bool;" },
    }) |case| {
        const decl: Declaration = .{ .value = case[0].* };
        try helpers.expectRenderedNamed(decl, case[1], .public, case[2]);
    }
    const bad_box = dsl.structOf(&.{dsl.fieldMem("bad field", dsl.u32_ty, null)});
    try testing.expectError(error.InvalidIdentifier, bld.expr(.container, &bad_box));

    // 2. All 7 W6 syntax features from mutable stack buffers.
    var doc_buf = "Builder doc.\nLine two.".*;
    var test_name_buf = "\"builder test\"".*;
    var lib_buf = "\"c\"".*;
    var section_buf = "\".text.hot\"".*;
    var line_one_buf = "alpha line".*;
    var line_two_buf = "beta line".*;
    var ml_lines = [_][]const u8{ &line_one_buf, &line_two_buf };
    var err_name_buf = "OutOfMemory".*;
    const bundle = try buildW6Bundle(&bld, .{
        .doc = &doc_buf,
        .test_name = &test_name_buf,
        .lib = &lib_buf,
        .section = &section_buf,
        .ml_lines = &ml_lines,
        .err_name = &err_name_buf,
    });
    for ([_][]u8{
        &doc_buf,      &test_name_buf, &lib_buf,      &section_buf,
        &line_one_buf, &line_two_buf,  &err_name_buf,
    }) |buf| @memset(buf, 'Z');
    ml_lines = .{ "mutated", "mutated" };

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try bundle.emit(alloc, &ctx, .{ "errno", "logc", "Bundle", "banner", "err_val", "SpacePtr" });
    var owned = try ctx.finishOwned(alloc);
    defer owned.deinit(alloc);
    try helpers.expectConstructedAst(
        alloc,
        &owned.tree,
        "/// Builder doc.\n/// Line two.\npub extern \"c\" var errno: c_int;\n" ++
            "/// Builder doc.\n/// Line two.\n" ++
            "pub extern \"c\" fn logc(code: u32, ...) addrspace(.generic) " ++
            "linksection(\".text.hot\") c_int;\n" ++
            "pub const Bundle = struct {\n" ++
            "    //! Builder doc.\n    //! Line two.\n" ++
            "    /// Builder doc.\n    /// Line two.\n" ++
            "    comptime tag: u8 align(8) = 1,\n" ++
            "    test \"builder test\" {\n        unreachable;\n    }\n};\n" ++
            "pub const banner =\n    \\\\alpha line\n    \\\\beta line\n;\n" ++
            "pub const err_val = error.OutOfMemory;\n" ++
            "pub const SpacePtr = *addrspace(.generic) u8;\n" ++
            "test \"builder test\" {\n    unreachable;\n}\n",
    );
}

test "Builder pre-checks reject invalid flat, W6, Modifier, and Postfix items with 0 allocs" {
    var zero_alloc = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var bld = Builder.init(zero_alloc.allocator());
    defer bld.deinit();

    const leaf = dsl.ident("valid_leaf");
    const param = FunctionDeclaration.Parameter.typed("arg", dsl.u32_ty);
    const bad_id = error.InvalidIdentifier;
    const bad_lit = error.InvalidLiteral;
    const bad_doc_box: Container = .{ .doc_comment = "bad\tdoc", .kind = .{ .@"struct" = .{} } };

    inline for (.{
        .{ bad_id, bld.expr(.postfix, .{ .base = &leaf, .operation = .{ .field = "bad name" } }) },
        .{ bad_id, bld.make(Expression.Postfix.Operation, .{ .field = "bad name" }) },
        .{ bad_id, bld.expr(.builtin_call, .{ .name = "missing_at", .arguments = &.{leaf} }) },
        .{ bad_id, bld.expr(.error_set_type, &.{ "ValidErr", "bad err" }) },
        .{ bad_id, bld.make(Declaration.Test, .{ .name = .{ .identifier = "const" } }) },
        .{ bad_id, bld.make(Declaration.Test, .{ .name = .{ .identifier = "_" } }) },
        .{ bad_id, bld.make(Declaration.Test, .{ .name = .{ .identifier = "u32" } }) },
        .{ bad_id, bld.expr(.error_value, "a-b") },
        .{ bad_lit, bld.make(Declaration.Modifier, .{ .@"extern" = "unquoted" }) },
        .{ bad_lit, bld.create(Declaration.Modifier, .{ .@"extern" = "\"\"" }) },
        .{ bad_lit, bld.make(FunctionDeclaration.Modifier, .{ .@"extern" = "unquoted" }) },
        .{ bad_lit, bld.create(FunctionDeclaration.Modifier, .{ .@"extern" = "\"a\\x00b\"" }) },
        .{ bad_lit, bld.create(FunctionDeclaration, .{
            .modifier = .{ .@"extern" = "unquoted" },
            .parameters = &.{param},
        }) },
        .{ bad_lit, bld.create(Declaration, .{ .doc_comment = "bad\rdoc", .value = dsl.one }) },
        .{ bad_lit, bld.create(Container, bad_doc_box) },
        .{ bad_lit, bld.make(Field, .{
            .doc_comment = "bad\x00doc",
            .name = "value",
            .type_expression = dsl.u32_ty,
        }) },
        .{ bad_lit, bld.create(FunctionDeclaration, .{ .doc_comment = "bad\x7fdoc" }) },
        .{ bad_lit, bld.expr(.multiline_string_literal, &.{}) },
        .{ bad_lit, bld.expr(.multiline_string_literal, &.{ "ok", "bad\tline" }) },
        .{ bad_lit, bld.create(Declaration, .{
            .kind = .variable,
            .modifier = .{ .@"extern" = "unquoted" },
            .type_expression = dsl.ident("i32"),
        }) },
        .{ bad_lit, bld.make(Declaration.Test, .{ .name = .{ .string = "unquoted" } }) },
        .{ bad_lit, bld.make(Declaration.Test, .{ .name = .{ .string = "\"\"" } }) },
        .{ bad_lit, bld.make(Declaration.Test, .{ .name = .{ .string = "\"a\\x00b\"" } }) },
        .{ bad_lit, bld.expr(.float_literal, "42") },
        .{ bad_lit, bld.expr(.float_literal, "-1.5") },
        .{ bad_lit, bld.float(std.math.nan(f64)) },
        .{ bad_lit, bld.float(std.math.inf(f32)) },
    }) |case| try testing.expectError(case[0], case[1]);
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}

fn allocationSweep(alloc: Allocator) !void {
    {
        const esc = try Identifier.escape(alloc, "const", .{});
        defer alloc.free(esc);
        const decoded = try Identifier.decode(alloc, "@\"\\x74mp_0\"");
        defer alloc.free(decoded);
        var scope: NameScope = .empty;
        defer scope.deinit(alloc);
        _ = try scope.reserveRaw(alloc, "@\"tmp_0\"");
        _ = try scope.reserveRaw(alloc, "u32");
        _ = try scope.reserve(alloc, "@path");
        try testing.expect(scope.contains("@path"));
        _ = try scope.fresh(alloc, "tmp");
        _ = try scope.fresh(alloc, "a-b");
    }

    var bld = Builder.init(alloc);
    defer bld.deinit();
    _ = try bld.int(std.math.minInt(i128));
    _ = try bld.float(@as(f64, -0.25));
    _ = try bld.bigUintHex("0xffffffff00000001");
    _ = try bld.string("hello\nworld");
    _ = try bld.char('⚡');
    const esc_tmp = try bld.freshName("a-b");
    _ = try bld.stmtDeclRaw(.variable, esc_tmp, null, 1);
    _ = try buildFromMutableStackBuffers(&bld);
    const leaf_call = dsl.callExpr(dsl.ident("mix"), &.{ dsl.ident("val"), dsl.ident("val") });
    const shared_call = dsl.callExpr(dsl.ident("mix"), &.{ leaf_call, leaf_call });
    const ret_shared: Block = .{ .statements = &.{dsl.retStmt(shared_call)} };
    _ = try bld.create(FunctionDeclaration, .{ .body = ret_shared });
    const func_decl = try buildDynamicFunctionInLoop(&bld, alloc);

    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    const root_name = try Identifier.escape(bld.allocator(), "foldField", .{});
    try ctx.emitChecked(alloc, func_decl, root_name, .public);
    try helpers.finishAndRender(alloc, &ctx);
}

fn combinedRoadmapAllocationScenario(alloc: Allocator) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const bundle = try buildW6Bundle(&bld, .{
        .doc = "Combined W6 doc.",
        .test_name = "\"oom test\"",
        .lib = "\"c\"",
        .section = "\".data\"",
        .ml_lines = &.{ "line one", "", "line three" },
        .err_name = "OutOfMemory",
        .export_full = true,
    });
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try ctx.emitRoot(alloc, .doc, "Combined W6 module.\n\nAll features.", .{});
    const oom_names = .{ "full_var", "varargsFn", "Combined", "text", "err_val", "PtrTy" };
    try bundle.emit(alloc, &ctx, oom_names);
    try helpers.finishAndRender(alloc, &ctx);
}

fn scopedBuildersScenario(alloc: Allocator) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();

    const Expr = Expression;
    var reading = bld.containerBuilder(.{ .@"struct" = .{} }, "Scaled reading.");
    try reading.field("value", Expr.ident("u32"), 0, .{});
    try reading.field("const", Expr.ident("bool"), true, .{});
    try reading.constDecl(.public, "limit", Expr.ident("u32"), 100);
    try reading.constDecl(.private, "bias", null, 1);

    var method_body = bld.blockBuilder(null);
    const cur = try method_body.let("cur", try bld.field(Expr.ident("self"), "value"));
    const step = try method_body.letFresh("prod", try bld.binary(.mul, cur, Expr.ident("factor")));
    const acc = try method_body.varDecl("acc", Expr.ident("u32"), step);
    try method_body.opAssign(.add_wrap, acc, Expr.ident("bias"));
    try method_body.assign(acc, acc);
    try method_body.ret(acc);

    const self_ptr = try bld.ptr(Expr.ident("Reading"), .{ .is_const = true });
    const raw_stmts_ptr = method_body.statements().ptr;
    try reading.method(.public, "scaled", &.{
        try bld.param("self", self_ptr, .{}),
        try bld.param("factor", Expr.ident("u32"), .{}),
    }, Expr.ident("u32"), &method_body, .{});
    try reading.method(.private, "noop", &.{}, null, &.{}, .{});
    try reading.addMember(.{ .@"test" = .{ .name = .{ .string = "\"smoke\"" } } });

    var status = bld.containerBuilder(.{ .@"enum" = .{
        .backing_type = Expr.ident("u8"),
        .non_exhaustive = true,
    } }, null);
    try status.enumTag("ok", 0);
    try status.enumTag("const", 1);

    var payload = bld.containerBuilder(.{ .@"union" = .inferred }, "Tagged payload.");
    try payload.field("none", null, null, .{});
    try payload.field("count", Expr.ident("u32"), null, .{});

    const raw_members_ptr = reading.members.items.ptr;
    const reading_final = try reading.finish();
    const scaled_stmts = reading_final.members[4].function.declaration.body.statements;
    try testing.expectEqual(raw_stmts_ptr, scaled_stmts.ptr);
    try testing.expectEqual(raw_members_ptr, reading_final.members.ptr);
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try ctx.emitChecked(alloc, reading_final, "Reading", .public);
    try ctx.emitChecked(alloc, try status.finish(), "Status", .public);
    try ctx.emitChecked(alloc, try payload.finish(), "Payload", .public);
    const rendered = try ctx.finishRenderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings(
        \\pub const Reading = struct {
        \\    //! Scaled reading.
        \\    value: u32 = 0,
        \\    @"const": bool = true,
        \\    pub const limit: u32 = 100;
        \\    const bias = 1;
        \\    pub fn scaled(self: *const Reading, factor: u32) u32 {
        \\        const cur = self.value;
        \\        const prod_0 = cur * factor;
        \\        var acc: u32 = prod_0;
        \\        acc +%= bias;
        \\        acc = acc;
        \\        return acc;
        \\    }
        \\    fn noop() void {}
        \\    test "smoke" {}
        \\};
        \\pub const Status = enum(u8) {
        \\    ok = 0,
        \\    @"const" = 1,
        \\    _,
        \\};
        \\pub const Payload = union(enum) {
        \\    //! Tagged payload.
        \\    none,
        \\    count: u32,
        \\};
        \\
    , rendered);
}

test "Builder.typeOf reflects concrete Zig types with parser and AstGen parity" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    const ErrSet = error{ Invalid, Missing };
    const LargeErrSet = error{
        Err00,
        Err01,
        Err02,
        Err03,
        Err04,
        Err05,
        Err06,
        Err07,
        Err08,
        Err09,
        Err10,
        Err11,
        Err12,
        Err13,
        Err14,
        Err15,
        Err16,
        Err17,
        Err18,
        Err19,
        Err20,
        Err21,
        Err22,
        Err23,
        Err24,
        Err25,
        Err26,
        Err27,
        Err28,
        Err29,
        Err30,
        Err31,
        Err32,
        Err33,
        Err34,
        Err35,
    };
    const cases = .{
        .{ void, "pub const T = void;" },
        .{ bool, "pub const T = bool;" },
        .{ u8, "pub const T = u8;" },
        .{ usize, "pub const T = usize;" },
        .{ f64, "pub const T = f64;" },
        .{ noreturn, "pub const T = noreturn;" },
        .{ type, "pub const T = type;" },
        .{ *anyopaque, "pub const T = *anyopaque;" },
        .{ *const anyopaque, "pub const T = *const anyopaque;" },
        .{ ?u64, "pub const T = ?u64;" },
        .{ []const u8, "pub const T = []const u8;" },
        .{ [:0]const u8, "pub const T = [:0]const u8;" },
        .{ [*:0]const u8, "pub const T = [*:0]const u8;" },
        .{ [*c]const u8, "pub const T = [*c]const u8;" },
        .{ *const [3]u64, "pub const T = *const [3]u64;" },
        .{ [4:0]u8, "pub const T = [4:0]u8;" },
        .{ [2:null]?*u8, "pub const T = [2:null]?*u8;" },
        .{ []const []const ?u32, "pub const T = []const []const ?u32;" },
        .{ *allowzero align(8) volatile u32, "pub const T = *allowzero align(8) volatile u32;" },
        .{ anyerror!u32, "pub const T = anyerror!u32;" },
        .{ ErrSet![:0]const u8, "pub const T = error{ Invalid, Missing }![:0]const u8;" },
        .{
            LargeErrSet,
            "pub const T = error{ Err00, Err01, Err02, Err03, Err04, Err05, Err06, Err07, " ++
                "Err08, Err09, Err10, Err11, Err12, Err13, Err14, Err15, Err16, Err17, Err18, " ++
                "Err19, Err20, Err21, Err22, Err23, Err24, Err25, Err26, Err27, Err28, Err29, " ++
                "Err30, Err31, Err32, Err33, Err34, Err35 };",
        },
        .{ error{type}, "pub const T = error{ @\"type\" };" },
        .{ error{@"while"}, "pub const T = error{ @\"while\" };" },
        .{ error{_}, "pub const T = error{ @\"_\" };" },
        .{ error{@"a-b"}, "pub const T = error{ @\"a-b\" };" },
        .{
            *const fn (noalias *u32, ...) callconv(.c) void,
            "pub const T = *const fn (noalias *u32, ...) callconv(.c) void;",
        },
        .{
            *const fn (u32) callconv(.@"inline") u32,
            "pub const T = *const fn (u32) callconv(.@\"inline\") u32;",
        },
    };
    inline for (cases) |case| {
        const before_owned = bld.owned_ptrs.count();
        const reflected_type = try bld.typeOf(case[0]);
        try testing.expectEqual(@as(usize, 1), bld.owned_ptrs.count() - before_owned);
        const reused = try bld.create(Expression, reflected_type.*);
        _ = reused;
        const decl: Declaration = .{ .value = reflected_type.* };
        var owned = try helpers.emitOwnedDeclaration(alloc, decl, "T", .public);
        defer owned.deinit(alloc);
        try helpers.expectConstructedAst(alloc, &owned.tree, case[1]);
        try helpers.expectAstGenCleanTree(alloc, owned.tree);
    }

    // Reusing the boxed ExprPtr returned by typeOf is O(1) with zero extra arena entries.
    const complex_ty = try bld.typeOf(*const fn (noalias *u32, ...) callconv(.c) void);
    const before_reuse = bld.owned_ptrs.count();
    const opt_complex = try bld.opt(complex_ty);
    try testing.expectEqual(complex_ty, opt_complex.optional_type);
    try testing.expectEqual(@as(usize, 1), bld.owned_ptrs.count() - before_reuse);
}

test "BlockBuilder and ContainerBuilder accumulate SSA statements and members across OOM" {
    try scopedBuildersScenario(testing.allocator);
    try helpers.checkAllocationFailures(scopedBuildersScenario, .{});
}

test "Builder combinators normalize operands, build types/calls/inits, and validate inputs" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    const Expr = Expression;
    const field_ty = Expr.identPtr("Field");
    const u8_ty = Expr.identPtr("u8");
    const slice_ty = try bld.slice(u8_ty, .{ .is_const = true, .sentinel = Expr.intPtr(0) });
    const ptr_ty = try bld.ptr(try bld.array(8, field_ty), .{
        .is_const = true,
        .alignment = Expr.intPtr(16),
    });
    const opt_ty = try bld.opt(Expr.ident("u32"));
    const sum = try bld.foldBinary(.add_wrap, .{ Expr.ident("base"), 1, Expr.ident("delta") });
    const call_res = try bld.callField(field_ty, "mix", .{ sum, true, @as(f64, 1.5) });
    const target_path = try bld.path(&.{ "std", "math", "const" });
    const init_rec = try bld.structInit(Expr.ident("Point"), &.{
        .{ .name = "val", .value = call_res.* },
    }, .{});
    const init_arr = try bld.arrayInit(null, .{ 1, 2, 3 }, .{});
    const cast_expr = try bld.builtinCall("@as", .{ Expr.ident("u32"), 0 });
    const func_desc = try bld.func(&.{
        try bld.param("Field", Expr.ident("type"), .{ .qualifier = .@"comptime" }),
        try bld.param("state", ptr_ty, .{ .qualifier = .@"noalias" }),
        try bld.param("name", slice_ty, .{}),
        try bld.param("_", opt_ty, .{}),
        try bld.param("extra", null, .{}),
    }, Expr.ident("Point"), &.{
        try bld.stmtDecl(.variable, "const", null, cast_expr),
        try bld.stmtOpAssign(
            .add_wrap,
            try bld.ident("const"),
            try bld.index(Expr.ident("state"), 0),
        ),
        try bld.stmtAssign(try bld.deref(Expr.ident("extra")), init_arr),
        try bld.stmt(.@"if", &.{
            .condition = try bld.unary(.bool_not, Expr.ident("flag")),
            .then_body = try bld.body(&.{try bld.stmtAssign(Expr.ident("_"), target_path)}),
            .else_branch = .{ .body = try bld.body(try bld.stmtReturn(init_rec)) },
        }),
        try bld.stmtReturn(init_rec),
    }, .{ .modifier = .@"inline" });

    var owned = try helpers.emitOwnedDeclaration(alloc, func_desc, "demo", .public);
    defer owned.deinit(alloc);
    try helpers.expectConstructedAst(
        alloc,
        &owned.tree,
        "pub inline fn demo(comptime Field: type, noalias state: *align(16) const [8]Field, " ++
            "name: [:0]const u8, _: ?u32, extra: anytype) Point {\n" ++
            "    var @\"const\" = @as(u32, 0);\n" ++
            "    @\"const\" +%= state[0];\n" ++
            "    extra.* = .{ 1, 2, 3 };\n" ++
            "    if (!flag) {\n" ++
            "        _ = std.math.@\"const\";\n" ++
            "    } else return Point{ .val = Field.mix(base +% 1 +% delta, true, 1.5) };\n" ++
            "    return Point{ .val = Field.mix(base +% 1 +% delta, true, 1.5) };\n" ++
            "}",
    );

    // Zero-alloc pre-checks on builtinCall, path, stmtDeclRaw, and func modifier combos.
    var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var fail_bld = Builder.init(zero_alloc.allocator());
    defer fail_bld.deinit();
    try testing.expectError(error.InvalidIdentifier, fail_bld.builtinCall("no_at", .{}));
    try testing.expectError(error.EmptyIdentifier, fail_bld.path(&.{}));
    try testing.expectError(error.InvalidIdentifier, fail_bld.stmtDeclRaw(.constant, "_", null, 1));
    try testing.expectError(error.InvalidLiteral, fail_bld.func(&.{}, null, &.{}, .{
        .modifier = .{ .@"extern" = "unquoted" },
    }));
    try testing.expectError(error.InvalidFunctionModifier, fail_bld.func(&.{}, null, &.{}, .{
        .modifier = .@"inline",
        .calling_convention = Expr.identPtr("c"),
    }));
    try testing.expectError(error.UnexpectedFunctionBody, fail_bld.func(
        &.{},
        null,
        &.{dsl.retStmt(null)},
        .{ .modifier = .{ .@"extern" = null } },
    ));
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}

test "Builder edge cases: comptime -0.0, cross-builder blocks, tuples, labels, fold, mut ptr" {
    const alloc = testing.allocator;

    // BUG-N1: comptime_float -0.0 produces valid unary negation.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();
        const neg_zero = try bld.float(-0.0);
        try helpers.expectRenderedNamed(
            Declaration{ .value = neg_zero.* },
            "neg_zero",
            .public,
            "pub const neg_zero = -0.0;",
        );
    }

    // BUG-N2: foreign BlockBuilder is deep-cloned rather than aliased across builders.
    {
        var owner_a = Builder.init(alloc);
        var owner_b = Builder.init(alloc);
        defer owner_b.deinit();

        var blk_a = owner_a.blockBuilder(null);
        try blk_a.ret(42);
        const fn_b = try owner_b.func(&.{}, Expression.ident("u32"), &blk_a, .{});
        const body_b = try owner_b.body(&blk_a);
        try testing.expect(fn_b.body.statements.ptr != blk_a.statements().ptr);
        try testing.expect(body_b.block.statements.ptr != blk_a.statements().ptr);
        owner_a.deinit();
        try helpers.expectRenderedNamed(
            fn_b,
            "detached",
            .public,
            "pub fn detached() u32 {\n    return 42;\n}",
        );
    }

    // BUG-N4: statement tuples work in Builder.func and fail-closed on extern with 0 allocs.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();
        const ret_one = try bld.stmtReturn(1);
        const fn_tuple = try bld.func(&.{}, Expression.ident("u32"), .{ret_one}, .{});
        try helpers.expectRenderedNamed(
            fn_tuple,
            "fromTuple",
            .public,
            "pub fn fromTuple() u32 {\n    return 1;\n}",
        );
        var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var fail_bld = Builder.init(zero_alloc.allocator());
        defer fail_bld.deinit();
        try testing.expectError(error.UnexpectedFunctionBody, fail_bld.func(
            &.{},
            null,
            .{ret_one},
            .{ .modifier = .{ .@"extern" = null } },
        ));
        try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
    }

    // BUG-N5: BlockBuilder.finish clones/validates label; ContainerBuilder.finish checks doc first.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();
        var label_buf = "orig_blk".*;
        var blk = bld.blockBuilder(&label_buf);
        const finished = try blk.finish();
        @memcpy(&label_buf, "mutated!");
        try testing.expectEqualStrings("orig_blk", finished.label.?);

        var bad_blk = bld.blockBuilder("bad label");
        try testing.expectError(error.InvalidIdentifier, bad_blk.finish());
        try testing.expectError(error.InvalidIdentifier, bad_blk.body());

        var bad_struct = bld.containerBuilder(.{ .@"struct" = .{} }, "bad\tdoc");
        try bad_struct.field("item", Expression.ident("u32"), null, .{});
        const before_owned = bld.owned_ptrs.count();
        try testing.expectError(error.InvalidLiteral, bad_struct.finish());
        try testing.expectEqual(before_owned, bld.owned_ptrs.count());
    }

    // BUG-N6 & BUG-N7: foldBinary preserves owned pointer identity and toExprPtr accepts *Expression.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();
        const sym = try bld.ident("val");
        try testing.expectEqual(sym, try bld.foldBinary(.add, .{sym}));
        var mut_expr: Expression = Expression.ident("mutable");
        const sum = try bld.binary(.add, &mut_expr, 1);
        try helpers.expectRenderedNamed(
            Declaration{ .value = sum.* },
            "sum",
            .public,
            "pub const sum = mutable + 1;",
        );
    }

    // BUG-F1: Builder.func rejects a labeled BlockBuilder with 0 arena allocations.
    {
        var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var bld = Builder.init(zero_alloc.allocator());
        defer bld.deinit();
        const labeled = bld.blockBuilder("body_blk");
        try testing.expectError(
            error.InvalidDeclaration,
            bld.func(&.{}, Expression.ident("void"), &labeled, .{}),
        );
        try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
    }

    // BUG-F2: Builder.typeOf emits callconv(.{ .<tag> = .{} }) for non-.c struct calling conventions.
    {
        const TargetCc = struct {
            conv: std.builtin.CallingConvention,
            want: [:0]const u8,
        };
        const target_cc: ?TargetCc = switch (builtin.cpu.arch) {
            .aarch64 => .{
                .conv = .{ .aarch64_vfabi = .{} },
                .want = "pub const VecFn = *const fn () callconv(.{ .aarch64_vfabi = .{} }) void;",
            },
            .x86_64 => .{
                .conv = .{ .x86_64_win = .{} },
                .want = "pub const VecFn = *const fn () callconv(.{ .x86_64_win = .{} }) void;",
            },
            else => null,
        };
        if (target_cc) |spec| {
            var bld = Builder.init(alloc);
            defer bld.deinit();
            const fn_ty = try bld.typeOf(*const fn () callconv(spec.conv) void);
            const cloned = try bld.create(Expression, fn_ty.*);
            try helpers.expectRenderedNamed(
                Declaration{ .value = cloned.* },
                "VecFn",
                .public,
                spec.want,
            );
            try helpers.expectAstGenClean(alloc, spec.want);
        }
    }

    // BUG-F3: Literal.float / Builder.float reject comptime_float overflow beyond f128 with 0 allocs.
    {
        var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try testing.expectError(
            error.InvalidLiteral,
            Literal.float(zero_alloc.allocator(), 1e5000),
        );
        try testing.expectError(
            error.InvalidLiteral,
            Literal.float(zero_alloc.allocator(), -1e5000),
        );
        var bld = Builder.init(zero_alloc.allocator());
        defer bld.deinit();
        try testing.expectError(error.InvalidLiteral, bld.float(1e5000));
        try testing.expectError(error.InvalidLiteral, bld.float(-1e5000));
        try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
    }

    // BUG-F4: ContainerBuilder.finish leaves owned_ptrs unchanged when self.kind validation fails.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();
        var bad_packed = bld.containerBuilder(.{ .@"struct" = .{
            .layout = .@"packed",
            .backing_type = .{ .identifier = "bad type" },
        } }, "Valid doc comment.");
        try bad_packed.field("slot", Expression.ident("u8"), null, .{});
        const before_owned = bld.owned_ptrs.count();
        try testing.expectError(error.InvalidIdentifier, bad_packed.finish());
        try testing.expectEqual(before_owned, bld.owned_ptrs.count());
    }
}

test "Builder.float formats finite floats and tracks owned allocations" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const pos_val = try bld.float(@as(f64, 1.5));
    const neg_val = try bld.float(@as(f32, -0.25));
    const neg_zero = try bld.float(@as(f64, -0.0));
    const hex_val = try bld.expr(.float_literal, "0x1.fp+3");
    try helpers.expectRenderedNamed(
        Declaration{ .value = pos_val.* },
        "pos",
        .public,
        "pub const pos = 1.5;",
    );
    try helpers.expectRenderedNamed(
        Declaration{ .value = neg_val.* },
        "neg",
        .public,
        "pub const neg = -0.25;",
    );
    try helpers.expectRenderedNamed(
        Declaration{ .value = neg_zero.* },
        "neg_zero",
        .public,
        "pub const neg_zero = -0.0;",
    );
    try helpers.expectRenderedNamed(
        Declaration{ .value = hex_val.* },
        "hex_val",
        .public,
        "pub const hex_val = 0x1.fp+3;",
    );
    const reused = try bld.create(Expression, neg_val.*);
    try testing.expectEqual(neg_val.unary.operand, reused.unary.operand);
    try testing.expectEqual(
        neg_val.unary.operand.float_literal.ptr,
        reused.unary.operand.float_literal.ptr,
    );
}

test "Identifier, NameScope, Literal, Builder, and W6 workflows survive OOM sweeps" {
    try helpers.checkAllocationFailures(allocationSweep, .{});
    try helpers.checkAllocationFailures(combinedRoadmapAllocationScenario, .{});
}

fn ergonomicsAndAllocScenario(alloc: Allocator) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // 1. BlockBuilder.discard + Builder.body(expr / expr_ptr / *Expression).
    const unused = try bld.ident("unused");
    const input = try bld.ident("input");
    const compute = try bld.ident("compute");
    var stack_name = "stack_val".*;
    var mut_expr: Expression = .{ .identifier = &stack_name };
    const call_expr = try bld.call(compute, .{input});
    const val_body = try bld.body(Expression.ident("ready"));
    const ptr_body = try bld.body(call_expr);
    const mut_body = try bld.body(&mut_expr);
    @memset(&stack_name, 'Z');

    var block = bld.blockBuilder(null);
    try block.discard(unused);
    try block.discard(0);
    try block.discard(call_expr);
    const sw_expr = try bld.expr(.@"switch", try bld.create(zast.ControlFlow.Switch, .{
        .condition = input,
        .prongs = &.{
            .{ .items = &.{.{ .expression = Expression.int(0) }}, .body = ptr_body },
            .{ .items = &.{.{ .expression = Expression.int(1) }}, .body = mut_body },
            .{ .items = null, .body = val_body },
        },
    }));
    try block.ret(sw_expr);

    const func_desc = try bld.func(&.{
        try bld.param("unused", Expression.ident("u32"), .{}),
        try bld.param("input", Expression.ident("u32"), .{}),
        try bld.param("compute", null, .{}),
        try bld.param("stack_val", Expression.ident("u32"), .{}),
        try bld.param("ready", Expression.ident("u32"), .{}),
    }, Expression.ident("u32"), &block, .{});

    var owned = try helpers.emitOwnedDeclaration(alloc, func_desc, "run", .public);
    defer owned.deinit(alloc);
    try helpers.expectConstructedAst(alloc, &owned.tree,
        \\pub fn run(unused: u32, input: u32, compute: anytype, stack_val: u32, ready: u32) u32 {
        \\    _ = unused;
        \\    _ = 0;
        \\    _ = compute(input);
        \\    return switch (input) {
        \\        0 => compute(input),
        \\        1 => stack_val,
        \\        else => ready,
        \\    };
        \\}
    );
    try helpers.expectAstGenCleanTree(alloc, owned.tree);

    // 2. Mutable []Expression slice fast path preserves clone_memo DAG sharing and avoids
    // throwaway per-element 40 B boxes.
    const shared_callee = Expression.ident("helper");
    const shared_call: Expression = .{ .call = .{ .callee = &shared_callee, .arguments = &.{} } };
    var mut_args = [_]Expression{ shared_call, shared_call, shared_call };
    const before_mut = bld.owned_ptrs.count();
    const mut_call = try bld.call(compute, mut_args[0..]);
    const after_mut = bld.owned_ptrs.count();
    const args = mut_call.call.arguments;
    try testing.expectEqual(args[0].call.callee, args[1].call.callee);
    try testing.expectEqual(args[1].call.callee, args[2].call.callee);
    // Owned entries added: shared_callee text ("helper"), boxed shared_callee, cloned args slice,
    // and outer call Expression (4 total; no per-element throwaway boxes).
    try testing.expectEqual(@as(usize, 4), after_mut - before_mut);

    // 3. Pointer-to-array (*const [N]T) no-copy sequence normalization.
    const const_args = [_]Expression{ input.*, call_expr.* };
    const arr_call = try bld.call(compute, &const_args);
    try testing.expectEqual(@as(usize, 2), arr_call.call.arguments.len);

    // 4. Value-returning toExpr eliminates throwaway 40 B boxes on call/assign literals.
    const before_call = bld.owned_ptrs.count();
    _ = try bld.call(compute, .{@as(usize, 42)});
    // Added: literal text "42", arguments slice, and outer call Expression (3, not 4).
    try testing.expectEqual(@as(usize, 3), bld.owned_ptrs.count() - before_call);

    const before_assign = bld.owned_ptrs.count();
    _ = try bld.stmtAssign(input, @as(usize, 7));
    // Added: literal text "7" only (1, not 2).
    try testing.expectEqual(@as(usize, 1), bld.owned_ptrs.count() - before_assign);

    // 5. Root Builder.decl and trailing_comma on structInit/arrayInit.
    var doc_buf = "Trace width metadata.".*;
    const meta_decl = try bld.decl(Expression.typeOf(usize), @as(usize, 16), .{
        .doc_comment = &doc_buf,
    });
    const placed_var = try bld.decl(Expression.ident("u32"), @as(u32, 0), .{
        .kind = .variable,
        .modifier = .@"export",
        .is_threadlocal = true,
        .alignment = Expression.intPtr(16),
        .@"addrspace" = Expression.tagPtr("generic"),
        .@"linksection" = Expression.strPtr(".data"),
    });
    const extern_decl = try bld.decl(Expression.ident("c_int"), null, .{
        .kind = .variable,
        .modifier = .{ .@"extern" = "\"c\"" },
    });
    const multi_struct = try bld.structInit(Expression.ident("Cfg"), &.{
        .{ .name = "width", .value = Expression.int(4) },
    }, .{ .trailing_comma = true });
    const multi_array = try bld.arrayInit(null, .{ 1, 2 }, .{ .trailing_comma = true });
    @memset(&doc_buf, 'Z');

    var decl_ctx = try AstContext.init(alloc);
    defer decl_ctx.deinit(alloc);
    try decl_ctx.emitChecked(alloc, meta_decl, "trace_width", .public);
    try decl_ctx.emitChecked(alloc, placed_var, "lane_state", .public);
    try decl_ctx.emitChecked(alloc, extern_decl, "errno_sym", .public);
    try decl_ctx.emitChecked(alloc, try bld.decl(null, multi_struct, .{}), "cfg", .public);
    try decl_ctx.emitChecked(alloc, try bld.decl(null, multi_array, .{}), "pair", .public);
    var decl_owned = try decl_ctx.finishOwned(alloc);
    defer decl_owned.deinit(alloc);
    try helpers.expectConstructedAst(
        alloc,
        &decl_owned.tree,
        "/// Trace width metadata.\n" ++
            "pub const trace_width: usize = 16;\n" ++
            "pub export threadlocal var lane_state: u32 align(16) addrspace(.generic) " ++
            "linksection(\".data\") = 0;\n" ++
            "pub extern \"c\" var errno_sym: c_int;\n" ++
            "pub const cfg = Cfg{\n    .width = 4,\n};\n" ++
            "pub const pair = .{\n    1,\n    2,\n};\n",
    );
}

test "Builder body(expr), BlockBuilder.discard, decl, mutable slice fast path, and OOM" {
    try ergonomicsAndAllocScenario(testing.allocator);
    try helpers.checkAllocationFailures(ergonomicsAndAllocScenario, .{});

    var bld = Builder.init(testing.allocator);
    defer bld.deinit();
    const bad_body: Expression = .{ .identifier = "bad id" };
    try testing.expectError(error.InvalidIdentifier, bld.body(bad_body));
    var blk = bld.blockBuilder(null);
    const bad_discard: Expression = .{ .identifier = "1bad" };
    try testing.expectError(error.InvalidIdentifier, blk.discard(bad_discard));

    // Zero-alloc pre-checks on Builder.decl invalid combinations.
    var zero_alloc = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var fail_bld = Builder.init(zero_alloc.allocator());
    defer fail_bld.deinit();
    const u32_ty = Expression.ident("u32");
    try testing.expectError(error.InvalidLiteral, fail_bld.decl(null, 1, .{
        .doc_comment = "bad\tdoc",
    }));
    try testing.expectError(error.InvalidLiteral, fail_bld.decl(u32_ty, null, .{
        .modifier = .{ .@"extern" = "unquoted" },
    }));
    try testing.expectError(error.InvalidDeclaration, fail_bld.decl(u32_ty, null, .{}));
    try testing.expectError(error.InvalidDeclaration, fail_bld.decl(u32_ty, 1, .{
        .is_threadlocal = true,
    }));
    try testing.expectError(error.InvalidDeclaration, fail_bld.decl(u32_ty, 1, .{
        .modifier = .{ .@"extern" = null },
    }));
    try testing.expectError(error.InvalidDeclaration, fail_bld.decl(null, null, .{
        .modifier = .{ .@"extern" = null },
    }));
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}

test "ContainerBuilder.constDecl validates name before allocating, decl and union deep-clone" {
    const alloc = testing.allocator;

    // 1. P1 regression: constDecl validates raw_name before allocating or validating value.
    {
        var zero_alloc = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var fail_bld = Builder.init(zero_alloc.allocator());
        defer fail_bld.deinit();
        var struct_bld = fail_bld.containerBuilder(.{ .@"struct" = .{} }, null);
        try testing.expectError(
            error.EmptyIdentifier,
            struct_bld.constDecl(.public, "", null, @as(u32, 42)),
        );
        try testing.expectError(
            error.EmptyIdentifier,
            struct_bld.constDecl(.public, "", null, std.math.nan(f64)),
        );
        try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
    }

    // 2. Builder.decl deep-clones doc_comment, clauses, value, and extern library string.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();

        var doc_placed = "Placed global state.".*;
        var doc_ext = "External C symbol.".*;
        var type_buf = "u32".*;
        var ext_type_buf = "c_int".*;
        var align_buf = "16".*;
        var addr_buf = "generic".*;
        var sect_buf = "\".data\"".*;
        var lib_buf = "\"c\"".*;
        var val_buf = "7".*;

        var type_expr: Expression = .{ .identifier = &type_buf };
        var ext_type_expr: Expression = .{ .identifier = &ext_type_buf };
        var align_expr: Expression = .{ .integer_literal = &align_buf };
        var addr_expr: Expression = .{ .enum_literal = &addr_buf };
        var sect_expr: Expression = .{ .string_literal = &sect_buf };
        var val_expr: Expression = .{ .integer_literal = &val_buf };

        const placed_decl = try bld.decl(&type_expr, &val_expr, .{
            .doc_comment = &doc_placed,
            .kind = .variable,
            .modifier = .@"export",
            .alignment = &align_expr,
            .@"addrspace" = &addr_expr,
            .@"linksection" = &sect_expr,
        });
        const ext_decl = try bld.decl(&ext_type_expr, null, .{
            .doc_comment = &doc_ext,
            .kind = .variable,
            .modifier = .{ .@"extern" = &lib_buf },
        });

        for ([_][]u8{
            &doc_placed, &doc_ext,  &type_buf, &ext_type_buf,
            &align_buf,  &addr_buf, &sect_buf, &lib_buf,
            &val_buf,
        }) |buf| @memset(buf, 'Z');
        for ([_]*Expression{
            &type_expr, &ext_type_expr, &align_expr, &addr_expr, &sect_expr, &val_expr,
        }) |slot| slot.* = Expression.int(999);

        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        try ctx.emitChecked(alloc, placed_decl, "placed_state", .public);
        try ctx.emitChecked(alloc, ext_decl, "ext_sym", .public);
        var owned = try ctx.finishOwned(alloc);
        defer owned.deinit(alloc);
        try helpers.expectConstructedAst(
            alloc,
            &owned.tree,
            "/// Placed global state.\n" ++
                "pub export var placed_state: u32 align(16) addrspace(.generic) " ++
                "linksection(\".data\") = 7;\n" ++
                "/// External C symbol.\n" ++
                "pub extern \"c\" var ext_sym: c_int;\n",
        );
    }

    // 3. containerBuilder union deep-clones doc_comment and tag, and keeps owned_ptrs on error.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();

        var union_doc = "Union container docs.".*;
        var tag_buf = "TagEnum".*;
        var tag_expr: Expression = .{ .identifier = &tag_buf };
        var union_bld = bld.containerBuilder(
            .{ .@"union" = .{ .enum_type = tag_expr } },
            &union_doc,
        );
        try union_bld.field("item", Expression.ident("u32"), null, .{});
        const union_desc = try union_bld.finish();
        @memset(&union_doc, 'Z');
        @memset(&tag_buf, 'Z');
        tag_expr = Expression.int(999);

        try helpers.expectRenderedNamed(union_desc, "TaggedUnion", .public,
            \\pub const TaggedUnion = union(TagEnum) {
            \\    //! Union container docs.
            \\    item: u32,
            \\};
        );

        var bad_union = bld.containerBuilder(
            .{ .@"union" = .{ .enum_type = .{ .identifier = "bad tag" } } },
            "Valid doc.",
        );
        try bad_union.field("item", Expression.ident("u32"), null, .{});
        const before_owned = bld.owned_ptrs.count();
        try testing.expectError(error.InvalidIdentifier, bad_union.finish());
        try testing.expectEqual(before_owned, bld.owned_ptrs.count());
    }
}
