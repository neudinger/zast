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
const Ctrl = zast.ControlFlow;
const Decl = zast.Declaration;
const Expr = zast.Expression;
const Field = zast.Field;
const FnDecl = zast.FunctionDeclaration;
const Identifier = zast.Identifier;
const Literal = zast.Literal;
const NameScope = Identifier.NameScope;
const Param = FnDecl.Parameter;
const Stmt = Block.Statement;

const u8_ty = Expr.ident("u8");
const u32_ty = Expr.ident("u32");
const usize_ty = Expr.ident("usize");
const zero_ptr = Expr.intPtr(0);
const one_ptr = Expr.intPtr(1);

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
        try testing.expectEqual(Expr.UnaryOperator.negation, neg.unary.operator);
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
    for ([_][2][]const u8{
        .{ "true", Literal.boolean(true).identifier },
        .{ "false", Literal.boolean(false).identifier },
        .{ "null", Literal.null_value.identifier },
        .{ "undefined", Literal.undefined_value.identifier },
    }) |pair| try testing.expectEqualStrings(pair[0], pair[1]);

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
    var zero = helpers.ZeroAlloc.init(alloc);
    try testing.expectError(error.IndexOverflow, ovf_scope.fresh(zero.allocator(), "ovf"));
    try zero.expectNone();
}

fn buildDynamicFunctionInLoop(bld: *Builder, scratch: Allocator) !*const FnDecl {
    const field_ty = try bld.ident("Field");
    const input_id = try bld.ident("input");
    const mul_fn = try bld.field(field_ty, "mul");
    _ = try bld.reserveName("Field");
    _ = try bld.reserveName("input");

    var stmts: std.ArrayList(Stmt) = .empty;
    defer stmts.deinit(scratch);
    const shared_base = try bld.index(input_id, 0);
    var running = shared_base;
    for (1..4) |step| {
        var name_buf: [16]u8 = undefined;
        const prefix = std.fmt.bufPrint(&name_buf, "step", .{}) catch unreachable;
        const temp_name = try bld.freshName(prefix);
        const elem = try bld.index(input_id, step);
        var temp_args = [_]Expr{ running.*, elem.* };
        const product = try bld.call(mul_fn, &temp_args);
        @memset(&name_buf, 'Z');
        temp_args = .{ (try bld.uint(99)).*, (try bld.uint(99)).* };
        try stmts.append(scratch, try bld.stmtDeclRaw(.constant, temp_name, null, product));
        running = try bld.identRaw(temp_name);
    }
    const final_expr = try bld.callField(field_ty, "add", .{ running, shared_base });
    try stmts.append(scratch, try bld.stmtReturn(final_expr));

    const slice_in = try bld.slice(field_ty, .{ .is_const = true });
    var temp_params = [_]Param{
        try bld.param("Field", Expr.ident("type"), .{ .qualifier = .@"comptime" }),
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
        const dup = try bld.make(Expr, entry[0].*);
        try testing.expectEqual(@field(entry[0].*, entry[1]).ptr, @field(dup, entry[1]).ptr);
    }
    const lit_neg = try bld.int(@as(i64, -99));
    const dup_neg = try bld.make(Expr, lit_neg.*);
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

    var status_bld = bld.containerBuilder(.{ .@"enum" = .{
        .backing_type = u8_ty,
        .non_exhaustive = true,
    } }, null);
    try status_bld.enumTag("const", 0);
    try status_bld.enumTag("ready", 1);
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
    try helpers.expectRenderedNamed(try payload_bld.finish(), "Payload", .public,
        \\pub const Payload = union(enum) {
        \\    empty,
        \\    code: u8,
        \\};
    );

    const err_set = try bld.expr(.error_set_type, &.{ "Invalid", try bld.escape("const") });
    const ret_ty = try bld.expr(.error_union_type, .{
        .error_set = err_set,
        .payload_type = Expr.identPtr("usize"),
    });
    const items = Expr.ident("items");
    const total = Expr.ident("total");
    const idx = Expr.ident("index");
    const slot = Expr.ident("slot");

    const init_struct = try bld.structInit(null, &.{
        .{ .name = try bld.escape("const"), .value = Builder.boolean(true).* },
        .{ .name = "label", .value = (try bld.string("a\"b\n")).* },
        .{ .name = "tag", .value = (try bld.enumLit("ready")).* },
        .{ .name = "mark", .value = (try bld.char('\n')).* },
        .{ .name = "neg", .value = (try bld.int(std.math.minInt(i64))).* },
        .{ .name = "empty", .value = Builder.nullExpr().* },
    }, .{ .trailing_comma = true });
    const cond_val = try bld.expr(.@"if", &.{
        .condition = try bld.binary(.equal_equal, idx, 0),
        .then_expression = zero_ptr,
        .else_expression = try bld.unary(
            .@"try",
            try bld.callField(Expr.ident("reader"), "get", .{idx}),
        ),
    });
    const cont_assign: Ctrl.ContinueExpression = .{
        .assignment = .{ .target = total, .value = (try bld.binary(.add, total, 1)).* },
    };
    const head_slice = try bld.expr(.postfix, .{
        .base = Expr.identPtr("items"),
        .operation = .{ .slice = &.{ .start = zero_ptr, .end = one_ptr, .sentinel = zero_ptr } },
    });
    const deref_out = try bld.deref(try bld.expr(.postfix, .{
        .base = Expr.identPtr("maybe_out"),
        .operation = .unwrap_optional,
    }));

    var fn_body = bld.blockBuilder(null);
    _ = try fn_body.varDecl("total", usize_ty, 0);
    _ = try fn_body.let("head", head_slice);
    try fn_body.assign(deref_out, try bld.index(items, 0));
    _ = try fn_body.let("cfg", init_struct);
    _ = try fn_body.let("buf", try bld.arrayInit(try bld.array(4, u8_ty), .{ 0, 1 }, .{}));
    const hex_ff = try bld.uintHex(@as(u64, 0xff));
    _ = try fn_body.let("casted", try bld.builtinCall("@intCast", .{hex_ff}));
    _ = try fn_body.let("inv", try bld.unary(
        .bit_not,
        try bld.expr(.grouped, try bld.binary(.add, total, 1)),
    ));
    const undef_blk: Block = .{ .statements = &.{.{ .expression = Builder.undefExpr().* }} };
    try fn_body.append(.{ .expression = .{ .block = &undef_blk } });
    try fn_body.append(.{ .@"for" = &.{
        .inputs = &.{ .{ .expression = items }, dsl.rangeInput(Expr.int(0), null) },
        .captures = &.{ dsl.cap("slot", false), dsl.cap("index", false) },
        .body = try bld.body(.{
            try bld.stmt(.@"if", &.{
                .condition = try bld.binary(.equal_equal, slot, 0),
                .then_body = try bld.body(try bld.stmt(.expression, .{ .@"continue" = &.{} })),
            }),
            try bld.stmtAssign(total, cond_val),
        }),
    } });
    try fn_body.append(.{ .@"for" = &.{
        .is_inline = true,
        .inputs = &.{dsl.rangeInput(Expr.int(0), Expr.int(4))},
        .captures = &.{dsl.cap("_", false)},
        .body = try bld.body(.{
            try bld.stmtAssign(Expr.ident("_"), try bld.unary(.address_of, total)),
        }),
    } });
    try fn_body.append(.{ .@"while" = &.{
        .condition = try bld.binary(.less_than, total, 4),
        .continue_expression = &cont_assign,
        .body = try bld.body(.{try bld.stmt(.expression, .{ .@"break" = &.{} })}),
    } });
    try fn_body.ret(total);

    const items_ty = try bld.slice(u8_ty, .{ .is_const = true, .sentinel = zero_ptr });
    const kitchen_fn = try bld.func(&.{
        try bld.param("items", items_ty, .{}),
        try bld.param("maybe_out", try bld.opt(try bld.ptr(u8_ty, .{})), .{}),
        try bld.param("reader", null, .{}),
        try bld.param("_", usize_ty, .{}),
    }, ret_ty, &fn_body, .{});

    var record_bld = bld.containerBuilder(.{ .@"struct" = .{} }, null);
    try record_bld.field("count", usize_ty, 0, .{});
    try record_bld.constDecl(.public, "Prime", null, try bld.bigUintHex("ffffffff00000001"));
    try record_bld.constDecl(.public, "Kind", null, Expr.fromType(status_enum));
    try record_bld.addMember(dsl.fnMem("run", kitchen_fn, .public));
    try helpers.expectRenderedNamed(try record_bld.finish(), "Record", .public,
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
            mem: Allocator,
            ctx: *AstContext,
        ) zast.EmitError!std.zig.Ast.Node.Index {
            return ctx.emitChild(mem, .node, Expr.ident("u16"));
        }
    };
    const opaque_desc: OpaqueType = .{};
    const opaque_expr = try bld.create(Expr, Expr.fromType(&opaque_desc));
    try helpers.expectRenderedNamed(
        Decl{ .value = opaque_expr.* },
        "OpaqueAlias",
        .public,
        "pub const OpaqueAlias = u16;",
    );

    const bad_enum = dsl.enumOf(.{ .identifier = "a; b" }, &.{});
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

    const first = try bld.freshName("a-b");
    const second = try bld.freshName("a-b");
    const kw_tmp = try bld.freshName("const");
    try testing.expectEqualStrings("@\"a-b_0\"", first);
    try testing.expectEqualStrings("@\"a-b_1\"", second);
    try testing.expectEqualStrings("const_0", kw_tmp);

    const total = try bld.foldBinary(.add, .{
        try bld.identRaw(first), try bld.identRaw(second), try bld.identRaw(kw_tmp),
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

    for ([_]@FieldType(Decl, "kind"){ .constant, .variable }) |kind| {
        try testing.expectError(error.EmptyIdentifier, bld.stmtDeclRaw(kind, "", null, 0));
        for ([_][]const u8{ "_", "u32", "const", "a-b", "a; b" }) |bad_name| {
            const res = bld.stmtDeclRaw(kind, bad_name, null, 0);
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
    const decl_stmt = try bld.stmtDeclRaw(.constant, esc_kw, null, 0);
    const catch_expr = try bld.expr(.@"catch", .{
        .left = val,
        .capture = esc_cap,
        .right = zero_ptr,
    });
    const for_stmt = try bld.stmt(.@"for", &.{
        .inputs = &.{.{ .expression = val.* }},
        .captures = &.{dsl.cap(esc_disc, false)},
        .body = .{ .block = .{} },
    });
    try testing.expectEqual(esc_kw.ptr, decl_stmt.declaration.name.ptr);
    try testing.expectEqual(esc_cap.ptr, catch_expr.@"catch".capture.?.ptr);
    try testing.expectEqual(esc_disc.ptr, for_stmt.@"for".captures[0].name.ptr);

    const demo_fn = try bld.func(&.{try bld.param("val", null, .{})}, u32_ty, .{
        decl_stmt, for_stmt, try bld.stmtReturn(catch_expr),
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

    var stack_ident: Expr = .{ .identifier = &ident_buf };
    var stack_type: Expr = .{ .identifier = &type_buf };
    var stack_tag: Expr = .{ .identifier = &tag_buf };
    var stack_field: Expr = .{
        .postfix = .{ .base = &stack_ident, .operation = .{ .field = &field_buf } },
    };
    var stack_inner: Stmt = .{ .expression = .{ .@"return" = &stack_field } };
    var stack_inner_stmts = [_]Stmt{stack_inner};
    var stack_nested_blk: Block = .{ .statements = &stack_inner_stmts };
    var stack_for: Ctrl.For = .{
        .inputs = &.{.{ .expression = stack_ident }},
        .captures = &.{dsl.cap(&cap_buf, false)},
        .body = .{ .statement = &stack_inner },
    };
    var stack_body = [_]Stmt{
        .{ .declaration = .{
            .name = &local_buf,
            .type_expression = &stack_type,
            .value = &stack_ident,
        } },
        .{ .@"for" = &stack_for },
        .{ .expression = .{ .block = &stack_nested_blk } },
    };
    var stack_params = [_]Param{Param.typed(&param_buf, stack_type)};
    const copied_fn = try bld.create(FnDecl, .{
        .parameters = &stack_params,
        .return_type = stack_type,
        .body = .{ .statements = &stack_body },
    });
    var stack_decl: Decl = .{ .type_expression = stack_type, .value = stack_ident };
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
    for ([_]*Expr{ &stack_ident, &stack_type, &stack_tag, &stack_field }) |slot|
        slot.* = Expr.int(999);
    stack_inner = .{ .expression = .{ .@"continue" = &.{} } };
    stack_inner_stmts[0] = stack_inner;
    stack_nested_blk = .{};
    stack_for.inputs = &.{};
    stack_body[0] = stack_inner;
    stack_params[0] = Param.anytypeParam("CLOBBER");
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
    try testing.expectEqual(Expr.BinaryOperator.add, shared.binary.operator);
    try testing.expectEqual(shared.binary.left, shared.binary.right);
}

fn expectBadBox(
    bld: *Builder,
    err: anyerror,
    kind: Container.Kind,
    mems: []const Container.Member,
) !void {
    try testing.expectError(err, bld.create(Container, .{ .kind = kind, .members = mems }));
}

test "Builder validates aggregate and nested external expression spellings recursively" {
    var bld = Builder.init(testing.allocator);
    defer bld.deinit();

    const zero = Expr.int(0);
    const valid_fn = try bld.create(FnDecl, .{});
    const valid_decl = try bld.create(Decl, .{ .value = zero });
    const bad_id_err = error.InvalidIdentifier;
    const struct_k: Container.Kind = .{ .@"struct" = .{} };
    const enum_u8: Container.Kind = .{ .@"enum" = .{ .backing_type = u8_ty } };

    for ([_]struct { []const u8, anyerror }{
        .{ "", error.EmptyIdentifier }, .{ "a-b", bad_id_err },  .{ "const", bad_id_err },
        .{ "u32", bad_id_err },         .{ "a; b", bad_id_err },
    }) |case| try testing.expectError(
        case[1],
        bld.create(FnDecl, .{ .parameters = &.{Param.typed(case[0], u32_ty)} }),
    );

    for ([_][]const u8{ "a-b", "_", "u32", "const" }) |bad_name| {
        const body: Block = .{ .statements = &.{.{
            .declaration = .{ .name = bad_name, .value = zero_ptr },
        }} };
        try testing.expectError(bad_id_err, bld.make(Block, body));
        try testing.expectError(bad_id_err, bld.create(FnDecl, .{ .body = body }));
        try expectBadBox(&bld, bad_id_err, struct_k, &.{dsl.fnMem(bad_name, valid_fn, .private)});
        const bad_decl = dsl.declMem(bad_name, .private, valid_decl);
        try expectBadBox(&bld, bad_id_err, struct_k, &.{bad_decl});
    }

    const bad_cap_blk: Block = .{ .statements = &.{.{ .@"for" = &.{
        .inputs = &.{.{ .expression = zero }},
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
            try expectBadBox(&bld, case[1], struct_k, &.{dsl.fieldMem(case[0], u32_ty, null)});
            try expectBadBox(&bld, case[1], .{ .@"union" = .inferred }, &.{dsl.tagMem(case[0])});
        }
    }

    const bad_id: Expr = .{ .identifier = "left + 1" };
    inline for (.{
        bld.stmtReturn(&bad_id),
        bld.binary(.add, &bad_id, 0),
        bld.call(Expr.ident("add"), .{bad_id}),
        bld.create(FnDecl, .{
            .return_type = u32_ty,
            .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &bad_id } }} },
        }),
    }) |res| try testing.expectError(bad_id_err, res);
    try expectBadBox(&bld, bad_id_err, struct_k, &.{dsl.fieldMem("slot", u32_ty, bad_id)});
    try expectBadBox(&bld, bad_id_err, enum_u8, &.{dsl.fieldMem("first", null, bad_id)});
    try expectBadBox(&bld, bad_id_err, .{ .@"union" = .{ .enum_type = bad_id } }, &.{});

    const bad_init: Expr.Initializer = .{
        .entries = .{ .fields = &.{.{ .name = "a-b", .value = zero }} },
    };
    const bad_if_pay: Ctrl.IfExpression = .{
        .condition = zero_ptr,
        .payload_capture = dsl.cap("u32", false),
        .then_expression = zero_ptr,
        .else_expression = zero_ptr,
    };
    const bad_if_else: Ctrl.IfExpression = .{
        .condition = zero_ptr,
        .then_expression = zero_ptr,
        .else_capture = "a-b",
        .else_expression = zero_ptr,
    };
    const bad_lit = error.InvalidLiteral;
    for ([_]struct { Expr, anyerror }{
        .{ .{ .identifier = "" }, error.EmptyIdentifier },
        .{ .{ .identifier = "const" }, bad_id_err },
        .{ .{ .enum_literal = "a-b" }, bad_id_err },
        .{ .{ .postfix = .{ .base = zero_ptr, .operation = .{ .field = "a-b" } } }, bad_id_err },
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
    expr: Expr,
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
    fn_decl: *const FnDecl,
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

    const u32_ref = try bld.identRaw("u32");
    const add_fn = try bld.ident("add");
    const depth = 16;

    var owned_slices: [depth]usize = undefined;
    var owned_acc = try bld.ident("seed");
    for (0..depth) |level| {
        owned_acc = try bld.call(add_fn, .{ owned_acc, owned_acc });
        owned_slices[level] = @intFromPtr(owned_acc.call.arguments.ptr);
    }
    const owned_fn = try bld.func(&.{}, u32_ref, .{try bld.stmtReturn(owned_acc)}, .{});
    try expectDistinctCallSlices(alloc, owned_fn, depth, &owned_slices, true);

    var ext_seed_buf = "seed".*;
    var ext_callee_buf = "add".*;
    const ext_callee: Expr = .{ .identifier = &ext_callee_buf };
    var ext_args: [depth][2]Expr = undefined;
    var ext_calls: [depth]Expr = undefined;
    var forbidden: [depth]usize = undefined;
    for (0..depth) |level| {
        const prev: Expr = if (level == 0)
            .{ .identifier = &ext_seed_buf }
        else
            ext_calls[level - 1];
        ext_args[level] = .{ prev, prev };
        ext_calls[level] = .{ .call = .{ .callee = &ext_callee, .arguments = &ext_args[level] } };
        forbidden[level] = @intFromPtr(&ext_args[level]);
    }
    const ext_fn = try bld.create(FnDecl, .{
        .return_type = u32_ref.*,
        .body = .{ .statements = &.{.{ .expression = .{ .@"return" = &ext_calls[depth - 1] } }} },
    });
    @memset(&ext_seed_buf, 'Z');
    @memset(&ext_callee_buf, 'Z');
    for (&ext_args) |*pair| pair.* = .{ Expr.int(9), Expr.int(9) };
    try expectDistinctCallSlices(alloc, ext_fn, depth, &forbidden, false);

    var small_seed = "val".*;
    var small_name = "mix".*;
    const small_callee: Expr = .{ .identifier = &small_name };
    var args_zero = [_]Expr{ .{ .identifier = &small_seed }, .{ .identifier = &small_seed } };
    const call_zero: Expr = .{ .call = .{ .callee = &small_callee, .arguments = &args_zero } };
    var args_one = [_]Expr{ call_zero, call_zero };
    const call_one: Expr = .{ .call = .{ .callee = &small_callee, .arguments = &args_one } };
    const small_fn = try bld.create(FnDecl, .{
        .return_type = u32_ref.*,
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
    root_decl: *const Decl,
    varargs_fn: *const FnDecl,
    box: *const Container,
    ml_decl: *const Decl,
    err_decl: *const Decl,
    ptr_decl: *const Decl,
    built_test: Decl.Test,

    fn emit(self: W6Bundle, alloc: Allocator, ctx: *AstContext, names: [6][]const u8) !void {
        inline for (.{
            self.root_decl, self.varargs_fn, self.box, self.ml_decl, self.err_decl, self.ptr_decl,
        }, 0..) |item, idx| try ctx.emitChecked(alloc, item, names[idx], .public);
        try ctx.emitRoot(alloc, .@"test", self.built_test, .{});
    }
};

fn buildW6Bundle(bld: *Builder, spec: W6Spec) !W6Bundle {
    const generic_space = Expr.tagPtr("generic");
    const align_eight = Expr.intPtr(8);
    const c_int_ty = Expr.ident("c_int");
    const section_expr = try bld.expr(.string_literal, spec.section);
    const ptr_expr = try bld.ptr(u8_ty, .{
        .alignment = if (spec.export_full) align_eight else null,
        .@"addrspace" = generic_space,
        .is_const = spec.export_full,
    });
    const root_decl = if (spec.export_full)
        try bld.decl(u32_ty, 7, .{
            .doc_comment = spec.doc,
            .kind = .variable,
            .modifier = .@"export",
            .is_threadlocal = true,
            .alignment = align_eight,
            .@"addrspace" = generic_space,
            .@"linksection" = section_expr,
        })
    else
        try bld.decl(c_int_ty, null, .{
            .doc_comment = spec.doc,
            .kind = .variable,
            .modifier = .{ .@"extern" = spec.lib },
        });
    const varargs_fn = try bld.create(FnDecl, .{
        .doc_comment = spec.doc,
        .modifier = .{ .@"extern" = spec.lib },
        .parameters = &.{Param.typed("code", u32_ty)},
        .is_var_args = true,
        .@"addrspace" = generic_space,
        .@"linksection" = section_expr,
        .return_type = c_int_ty,
    });
    const built_test = try bld.make(Decl.Test, .{
        .name = .{ .string = spec.test_name },
        .body = .{ .statements = &.{.{ .expression = .unreachable_literal }} },
    });
    var box_bld = bld.containerBuilder(.{ .@"struct" = .{} }, spec.doc);
    try box_bld.field("tag", u8_ty, 1, .{
        .doc_comment = spec.doc,
        .is_comptime = true,
        .alignment = align_eight,
    });
    try box_bld.addMember(.{ .@"test" = built_test });
    return .{
        .root_decl = root_decl,
        .varargs_fn = varargs_fn,
        .box = try box_bld.finish(),
        .ml_decl = try bld.decl(null, try bld.expr(.multiline_string_literal, spec.ml_lines), .{}),
        .err_decl = try bld.decl(null, try bld.expr(.error_value, spec.err_name), .{}),
        .ptr_decl = try bld.decl(null, ptr_expr, .{}),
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
    const f_type: Expr = .{ .identifier = &field_type_name };
    var fields = [_]Container.Member{dsl.fieldMem(&field_name, f_type, null)};
    var local_box = dsl.structOf(&fields);
    const via_expr = try bld.expr(.container, &local_box);
    const via_from_type = try bld.create(Expr, Expr.fromType(&local_box));
    try testing.expect(via_from_type.* == .container);

    var ret_name = "bool".*;
    var params = [_]Param{.{ .type_spec = .{ .explicit = f_type } }};
    var local_fn: FnDecl = .{ .parameters = &params, .return_type = .{ .identifier = &ret_name } };
    const fn_type_expr = try bld.expr(.function_type, &local_fn);

    for ([_][]u8{ &field_name, &field_type_name, &ret_name }) |buf| @memset(buf, 'Z');
    fields[0] = dsl.fieldMem("mutated", Expr.ident("i8"), null);
    local_box.members = &.{};
    params[0] = .{ .type_spec = .{ .explicit = Expr.ident("i8") } };
    local_fn.parameters = &.{};

    for ([_]struct { *const Expr, []const u8, [:0]const u8 }{
        .{ via_expr, "ViaExpr", "pub const ViaExpr = struct {\n    count: u32,\n};" },
        .{ via_from_type, "ViaFromType", "pub const ViaFromType = struct {\n    count: u32,\n};" },
        .{ fn_type_expr, "FnType", "pub const FnType = fn (u32) bool;" },
    }) |case| {
        try helpers.expectRenderedNamed(Decl{ .value = case[0].* }, case[1], .public, case[2]);
    }
    const bad_box = dsl.structOf(&.{dsl.fieldMem("bad field", u32_ty, null)});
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
    var zero = helpers.ZeroAlloc.init(testing.allocator);
    var bld = Builder.init(zero.allocator());
    defer bld.deinit();

    const leaf = Expr.ident("valid_leaf");
    const arg_param = Param.typed("arg", u32_ty);
    const bad_id = error.InvalidIdentifier;
    const bad_lit = error.InvalidLiteral;
    const bad_doc_box: Container = .{ .doc_comment = "bad\tdoc", .kind = .{ .@"struct" = .{} } };

    inline for (.{
        .{ bad_id, bld.expr(.postfix, .{ .base = &leaf, .operation = .{ .field = "bad name" } }) },
        .{ bad_id, bld.make(Expr.Postfix.Operation, .{ .field = "bad name" }) },
        .{ bad_id, bld.expr(.builtin_call, .{ .name = "missing_at", .arguments = &.{leaf} }) },
        .{ bad_id, bld.expr(.error_set_type, &.{ "ValidErr", "bad err" }) },
        .{ bad_id, bld.make(Decl.Test, .{ .name = .{ .identifier = "const" } }) },
        .{ bad_id, bld.make(Decl.Test, .{ .name = .{ .identifier = "_" } }) },
        .{ bad_id, bld.make(Decl.Test, .{ .name = .{ .identifier = "u32" } }) },
        .{ bad_id, bld.expr(.error_value, "a-b") },
        .{ bad_lit, bld.make(Decl.Modifier, .{ .@"extern" = "unquoted" }) },
        .{ bad_lit, bld.create(Decl.Modifier, .{ .@"extern" = "\"\"" }) },
        .{ bad_lit, bld.make(FnDecl.Modifier, .{ .@"extern" = "unquoted" }) },
        .{ bad_lit, bld.create(FnDecl.Modifier, .{ .@"extern" = "\"a\\x00b\"" }) },
        .{ bad_lit, bld.create(FnDecl, .{
            .modifier = .{ .@"extern" = "unquoted" },
            .parameters = &.{arg_param},
        }) },
        .{ bad_lit, bld.create(Decl, .{ .doc_comment = "bad\rdoc", .value = dsl.one }) },
        .{ bad_lit, bld.create(Container, bad_doc_box) },
        .{ bad_lit, bld.make(Field, .{
            .doc_comment = "bad\x00doc",
            .name = "value",
            .type_expression = u32_ty,
        }) },
        .{ bad_lit, bld.create(FnDecl, .{ .doc_comment = "bad\x7fdoc" }) },
        .{ bad_lit, bld.expr(.multiline_string_literal, &.{}) },
        .{ bad_lit, bld.expr(.multiline_string_literal, &.{ "ok", "bad\tline" }) },
        .{ bad_lit, bld.create(Decl, .{
            .kind = .variable,
            .modifier = .{ .@"extern" = "unquoted" },
            .type_expression = Expr.ident("i32"),
        }) },
        .{ bad_lit, bld.make(Decl.Test, .{ .name = .{ .string = "unquoted" } }) },
        .{ bad_lit, bld.make(Decl.Test, .{ .name = .{ .string = "\"\"" } }) },
        .{ bad_lit, bld.make(Decl.Test, .{ .name = .{ .string = "\"a\\x00b\"" } }) },
        .{ bad_lit, bld.expr(.float_literal, "42") },
        .{ bad_lit, bld.expr(.float_literal, "-1.5") },
        .{ bad_lit, bld.float(std.math.nan(f64)) },
        .{ bad_lit, bld.float(std.math.inf(f32)) },
    }) |case| try testing.expectError(case[0], case[1]);
    try zero.expectNone();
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
    const mix_id = Expr.ident("mix");
    const val_id = Expr.ident("val");
    const leaf_call = dsl.callExpr(mix_id, &.{ val_id, val_id });
    const shared_call = dsl.callExpr(mix_id, &.{ leaf_call, leaf_call });
    const ret_shared: Block = .{ .statements = &.{dsl.retStmt(shared_call)} };
    _ = try bld.create(FnDecl, .{ .body = ret_shared });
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

    var reading = bld.containerBuilder(.{ .@"struct" = .{} }, "Scaled reading.");
    try reading.field("value", u32_ty, 0, .{});
    try reading.field("const", Expr.ident("bool"), true, .{});
    try reading.constDecl(.public, "limit", u32_ty, 100);
    try reading.constDecl(.private, "bias", null, 1);

    var method_body = bld.blockBuilder(null);
    const cur = try method_body.let("cur", try bld.field(Expr.ident("self"), "value"));
    const step = try method_body.letFresh("prod", try bld.binary(.mul, cur, Expr.ident("factor")));
    const acc = try method_body.varDecl("acc", u32_ty, step);
    try method_body.opAssign(.add_wrap, acc, Expr.ident("bias"));
    try method_body.assign(acc, acc);
    try method_body.ret(acc);

    const self_ptr = try bld.ptr(Expr.ident("Reading"), .{ .is_const = true });
    const raw_stmts_ptr = method_body.statements().ptr;
    try reading.method(.public, "scaled", &.{
        try bld.param("self", self_ptr, .{}),
        try bld.param("factor", u32_ty, .{}),
    }, u32_ty, &method_body, .{});
    try reading.method(.private, "noop", &.{}, null, &.{}, .{});
    try reading.addMember(.{ .@"test" = .{ .name = .{ .string = "\"smoke\"" } } });

    var status = bld.containerBuilder(.{ .@"enum" = .{
        .backing_type = u8_ty,
        .non_exhaustive = true,
    } }, null);
    try status.enumTag("ok", 0);
    try status.enumTag("const", 1);

    var payload = bld.containerBuilder(.{ .@"union" = .inferred }, "Tagged payload.");
    try payload.field("none", null, null, .{});
    try payload.field("count", u32_ty, null, .{});

    const raw_members_ptr = reading.members.items.ptr;
    const reading_final = try reading.finish();
    const scaled_stmts = reading_final.members[4].function.declaration.body.statements;
    try testing.expect(raw_stmts_ptr != scaled_stmts.ptr);
    try testing.expect(raw_members_ptr != reading_final.members.ptr);
    const cloned_reading = try bld.create(Container, reading_final.*);
    try testing.expectEqual(reading_final.members.ptr, cloned_reading.members.ptr);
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

    inline for (helpers.type_of_cases) |case| {
        const want = "pub const T = " ++ case[1] ++ ";";
        const before_owned = bld.owned_ptrs.count();
        const reflected_type = try bld.typeOf(case[0]);
        try testing.expectEqual(@as(usize, 1), bld.owned_ptrs.count() - before_owned);
        _ = try bld.create(Expr, reflected_type.*);
        const decl: Decl = .{ .value = reflected_type.* };
        try helpers.expectRenderedAstGen(alloc, decl, "T", .public, want);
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

    const field_ty = Expr.identPtr("Field");
    const u8_ptr = Expr.identPtr("u8");
    const slice_ty = try bld.slice(u8_ptr, .{ .is_const = true, .sentinel = zero_ptr });
    const arr_ty = try bld.array(8, field_ty);
    const ptr_ty = try bld.ptr(arr_ty, .{ .is_const = true, .alignment = Expr.intPtr(16) });
    const opt_ty = try bld.opt(u32_ty);
    const sum = try bld.foldBinary(.add_wrap, .{ Expr.ident("base"), 1, Expr.ident("delta") });
    const call_res = try bld.callField(field_ty, "mix", .{ sum, true, @as(f64, 1.5) });
    const target_path = try bld.path(&.{ "std", "math", "const" });
    const rec_fields = [_]Expr.InitializerField{.{ .name = "val", .value = call_res.* }};
    const init_rec = try bld.structInit(Expr.ident("Point"), &rec_fields, .{});
    const init_arr = try bld.arrayInit(null, .{ 1, 2, 3 }, .{});
    const state_zero = try bld.index(Expr.ident("state"), 0);
    const func_desc = try bld.func(&.{
        try bld.param("Field", Expr.ident("type"), .{ .qualifier = .@"comptime" }),
        try bld.param("state", ptr_ty, .{ .qualifier = .@"noalias" }),
        try bld.param("name", slice_ty, .{}),
        try bld.param("_", opt_ty, .{}),
        try bld.param("extra", null, .{}),
    }, Expr.ident("Point"), &.{
        try bld.stmtDecl(.variable, "const", null, try bld.builtinCall("@as", .{ u32_ty, 0 })),
        try bld.stmtOpAssign(.add_wrap, try bld.ident("const"), state_zero),
        try bld.stmtAssign(try bld.deref(Expr.ident("extra")), init_arr),
        try bld.stmt(.@"if", &.{
            .condition = try bld.unary(.bool_not, Expr.ident("flag")),
            .then_body = try bld.body(&.{try bld.stmtAssign(Expr.ident("_"), target_path)}),
            .else_branch = .{ .body = try bld.body(try bld.stmtReturn(init_rec)) },
        }),
        try bld.stmtReturn(init_rec),
    }, .{ .modifier = .@"inline" });

    try helpers.expectRenderedAlloc(
        alloc,
        func_desc,
        "demo",
        .public,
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
    var zero = helpers.ZeroAlloc.init(alloc);
    var fail_bld = Builder.init(zero.allocator());
    defer fail_bld.deinit();
    const bare_ext: FnDecl.Modifier = .{ .@"extern" = null };
    inline for (.{
        .{ error.InvalidIdentifier, fail_bld.builtinCall("no_at", .{}) },
        .{ error.EmptyIdentifier, fail_bld.path(&.{}) },
        .{ error.InvalidIdentifier, fail_bld.stmtDeclRaw(.constant, "_", null, 1) },
        .{ error.InvalidLiteral, fail_bld.func(&.{}, null, &.{}, .{
            .modifier = .{ .@"extern" = "unquoted" },
        }) },
        .{ error.InvalidFunctionModifier, fail_bld.func(&.{}, null, &.{}, .{
            .modifier = .@"inline",
            .calling_convention = Expr.identPtr("c"),
        }) },
        .{ error.UnexpectedFunctionBody, fail_bld.func(
            &.{},
            null,
            &.{dsl.retStmt(null)},
            .{ .modifier = bare_ext },
        ) },
    }) |case| try testing.expectError(case[0], case[1]);
    try zero.expectNone();
}

test "Builder edge cases: comptime -0.0, cross-builder blocks, tuples, labels, fold, mut ptr" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // BUG-N1: comptime_float -0.0 produces valid unary negation.
    try helpers.expectRenderedNamed(
        Decl{ .value = (try bld.float(-0.0)).* },
        "neg_zero",
        .public,
        "pub const neg_zero = -0.0;",
    );

    // BUG-N2: foreign BlockBuilder is deep-cloned rather than aliased across builders.
    {
        var owner_a = Builder.init(alloc);
        var owner_b = Builder.init(alloc);
        defer owner_b.deinit();
        var blk_a = owner_a.blockBuilder(null);
        try blk_a.ret(42);
        const fn_b = try owner_b.func(&.{}, u32_ty, &blk_a, .{});
        const body_b = try owner_b.body(&blk_a);
        try testing.expect(fn_b.body.statements.ptr != blk_a.statements().ptr);
        try testing.expect(body_b.block.statements.ptr != blk_a.statements().ptr);
        owner_a.deinit();
        try helpers.expectRenderedNamed(fn_b, "detached", .public, "pub fn detached() " ++
            "u32 {\n    return 42;\n}");
    }

    // BUG-N4: statement tuples work in Builder.func.
    _ = bld.reset(.retain_capacity);
    const ret_one = try bld.stmtReturn(1);
    const fn_tuple = try bld.func(&.{}, u32_ty, .{ret_one}, .{});
    try helpers.expectRenderedNamed(fn_tuple, "fromTuple", .public, "pub fn fromTuple() " ++
        "u32 {\n    return 1;\n}");

    // BUG-N5 & BUG-F4: BlockBuilder/ContainerBuilder label, doc, and kind validation.
    var label_buf = "orig_blk".*;
    const finished = try bld.blockBuilder(&label_buf).finish();
    @memcpy(&label_buf, "mutated!");
    try testing.expectEqualStrings("orig_blk", finished.label.?);

    var bad_blk = bld.blockBuilder("bad label");
    try testing.expectError(error.InvalidIdentifier, bad_blk.finish());
    try testing.expectError(error.InvalidIdentifier, bad_blk.body());

    const bad_packed_kind: Container.Kind = .{ .@"struct" = .{
        .layout = .@"packed",
        .backing_type = .{ .identifier = "bad type" },
    } };
    for ([_]struct { Container.Kind, ?[]const u8, anyerror }{
        .{ .{ .@"struct" = .{} }, "bad\tdoc", error.InvalidLiteral },
        .{ bad_packed_kind, "Valid doc comment.", error.InvalidIdentifier },
    }) |case| {
        var bad_box = bld.containerBuilder(case[0], case[1]);
        try bad_box.field("slot", u8_ty, null, .{});
        const before_owned = bld.owned_ptrs.count();
        try testing.expectError(case[2], bad_box.finish());
        try testing.expectEqual(before_owned, bld.owned_ptrs.count());
    }

    // BUG-N6 & BUG-N7: foldBinary preserves owned pointer identity and toExprPtr accepts *Expression.
    const sym = try bld.ident("val");
    try testing.expectEqual(sym, try bld.foldBinary(.add, .{sym}));
    var mut_expr: Expr = Expr.ident("mutable");
    const sum = try bld.binary(.add, &mut_expr, 1);
    try helpers.expectRenderedNamed(Decl{ .value = sum.* }, "sum", .public, "pub const " ++
        "sum = mutable + 1;");

    // BUG-N4, BUG-F1 & BUG-F3: zero-alloc pre-checks on extern tuple, labeled body, float overflow.
    var zero = helpers.ZeroAlloc.init(alloc);
    var fail_bld = Builder.init(zero.allocator());
    defer fail_bld.deinit();
    const labeled = fail_bld.blockBuilder("body_blk");
    const bare_ext: FnDecl.Modifier = .{ .@"extern" = null };
    inline for (.{
        .{ error.UnexpectedFunctionBody, fail_bld.func(
            &.{},
            null,
            .{ret_one},
            .{ .modifier = bare_ext },
        ) },
        .{ error.InvalidDeclaration, fail_bld.func(&.{}, Expr.ident("void"), &labeled, .{}) },
        .{ error.InvalidLiteral, Literal.float(zero.allocator(), 1e5000) },
        .{ error.InvalidLiteral, Literal.float(zero.allocator(), -1e5000) },
        .{ error.InvalidLiteral, fail_bld.float(1e5000) },
        .{ error.InvalidLiteral, fail_bld.float(-1e5000) },
    }) |case| try testing.expectError(case[0], case[1]);
    try zero.expectNone();

    // BUG-F2: Builder.typeOf emits callconv(.{ .<tag> = .{} }) for non-.c struct calling conventions.
    const TargetCc = struct { conv: std.builtin.CallingConvention, want: [:0]const u8 };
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
        const fn_ty = try bld.typeOf(*const fn () callconv(spec.conv) void);
        const cloned = try bld.create(Expr, fn_ty.*);
        const decl: Decl = .{ .value = cloned.* };
        try helpers.expectRenderedAstGen(alloc, decl, "VecFn", .public, spec.want);
    }
}

test "Builder.float formats finite floats and tracks owned allocations" {
    var bld = Builder.init(testing.allocator);
    defer bld.deinit();
    const neg_val = try bld.float(@as(f32, -0.25));
    for ([_]struct { *const Expr, []const u8, [:0]const u8 }{
        .{ try bld.float(@as(f64, 1.5)), "pos", "pub const pos = 1.5;" },
        .{ neg_val, "neg", "pub const neg = -0.25;" },
        .{ try bld.float(@as(f64, -0.0)), "neg_zero", "pub const neg_zero = -0.0;" },
        .{ try bld.expr(.float_literal, "0x1.fp+3"), "hex_val", "pub const hex_val = 0x1.fp+3;" },
    }) |case| {
        errdefer std.debug.print("Builder.float case: {s}\n", .{case[1]});
        try helpers.expectRenderedNamed(Decl{ .value = case[0].* }, case[1], .public, case[2]);
    }
    const reused = try bld.create(Expr, neg_val.*);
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
    var mut_expr: Expr = .{ .identifier = &stack_name };
    const call_expr = try bld.call(compute, .{input});
    const val_body = try bld.body(Expr.ident("ready"));
    const ptr_body = try bld.body(call_expr);
    const mut_body = try bld.body(&mut_expr);
    @memset(&stack_name, 'Z');

    var block = bld.blockBuilder(null);
    try block.discard(unused);
    try block.discard(0);
    try block.discard(call_expr);
    const sw_expr = try bld.expr(.@"switch", try bld.create(Ctrl.Switch, .{
        .condition = input,
        .prongs = &.{
            .{ .items = &.{.{ .expression = Expr.int(0) }}, .body = ptr_body },
            .{ .items = &.{.{ .expression = Expr.int(1) }}, .body = mut_body },
            .{ .items = null, .body = val_body },
        },
    }));
    try block.ret(sw_expr);

    const func_desc = try bld.func(&.{
        try bld.param("unused", u32_ty, .{}),
        try bld.param("input", u32_ty, .{}),
        try bld.param("compute", null, .{}),
        try bld.param("stack_val", u32_ty, .{}),
        try bld.param("ready", u32_ty, .{}),
    }, u32_ty, &block, .{});

    try helpers.expectRenderedAstGen(alloc, func_desc, "run", .public,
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

    // 2. Mutable []Expression slice fast path preserves clone_memo DAG sharing and avoids
    // throwaway per-element 40 B boxes.
    const shared_callee = Expr.ident("helper");
    const shared_call: Expr = .{ .call = .{ .callee = &shared_callee, .arguments = &.{} } };
    var mut_args = [_]Expr{ shared_call, shared_call, shared_call };
    const before_mut = bld.owned_ptrs.count();
    const mut_call = try bld.call(compute, mut_args[0..]);
    const args = mut_call.call.arguments;
    try testing.expectEqual(args[0].call.callee, args[1].call.callee);
    try testing.expectEqual(args[1].call.callee, args[2].call.callee);
    // Owned entries added: shared_callee text ("helper"), boxed shared_callee, cloned args slice,
    // and outer call Expression (4 total; no per-element throwaway boxes).
    try testing.expectEqual(@as(usize, 4), bld.owned_ptrs.count() - before_mut);

    // 3. Pointer-to-array (*const [N]T) no-copy sequence normalization.
    const const_args = [_]Expr{ input.*, call_expr.* };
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
    const meta_decl = try bld.decl(Expr.typeOf(usize), @as(usize, 16), .{
        .doc_comment = &doc_buf,
    });
    const placed_var = try bld.decl(u32_ty, @as(u32, 0), .{
        .kind = .variable,
        .modifier = .@"export",
        .is_threadlocal = true,
        .alignment = Expr.intPtr(16),
        .@"addrspace" = Expr.tagPtr("generic"),
        .@"linksection" = Expr.strPtr(".data"),
    });
    const extern_decl = try bld.decl(Expr.ident("c_int"), null, .{
        .kind = .variable,
        .modifier = .{ .@"extern" = "\"c\"" },
    });
    const multi_struct = try bld.structInit(
        Expr.ident("Cfg"),
        &.{.{ .name = "width", .value = Expr.int(4) }},
        .{ .trailing_comma = true },
    );
    const multi_array = try bld.arrayInit(null, .{ 1, 2 }, .{ .trailing_comma = true });
    @memset(&doc_buf, 'Z');

    var decl_ctx = try AstContext.init(alloc);
    defer decl_ctx.deinit(alloc);
    for ([_]struct { *const Decl, []const u8 }{
        .{ meta_decl, "trace_width" },
        .{ placed_var, "lane_state" },
        .{ extern_decl, "errno_sym" },
        .{ try bld.decl(null, multi_struct, .{}), "cfg" },
        .{ try bld.decl(null, multi_array, .{}), "pair" },
    }) |entry| try decl_ctx.emitChecked(alloc, entry[0], entry[1], .public);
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
    try testing.expectError(error.InvalidIdentifier, bld.body(Expr{ .identifier = "bad id" }));
    var blk = bld.blockBuilder(null);
    try testing.expectError(error.InvalidIdentifier, blk.discard(Expr{ .identifier = "1bad" }));

    // Zero-alloc pre-checks on Builder.decl invalid combinations.
    var zero = helpers.ZeroAlloc.init(testing.allocator);
    var fail_bld = Builder.init(zero.allocator());
    defer fail_bld.deinit();
    const bare_ext: Decl.Modifier = .{ .@"extern" = null };
    inline for (.{
        .{ error.InvalidLiteral, fail_bld.decl(null, 1, .{ .doc_comment = "bad\tdoc" }) },
        .{ error.InvalidLiteral, fail_bld.decl(u32_ty, null, .{
            .modifier = .{ .@"extern" = "unquoted" },
        }) },
        .{ error.InvalidDeclaration, fail_bld.decl(u32_ty, null, .{}) },
        .{ error.InvalidDeclaration, fail_bld.decl(u32_ty, 1, .{ .is_threadlocal = true }) },
        .{ error.InvalidDeclaration, fail_bld.decl(u32_ty, 1, .{ .modifier = bare_ext }) },
        .{ error.InvalidDeclaration, fail_bld.decl(null, null, .{ .modifier = bare_ext }) },
    }) |case| try testing.expectError(case[0], case[1]);
    try zero.expectNone();
}

test "ContainerBuilder.constDecl validates name before allocating, decl and union deep-clone" {
    const alloc = testing.allocator;

    // 1. P1 regression: constDecl validates raw_name before allocating or validating value.
    {
        var zero = helpers.ZeroAlloc.init(alloc);
        var fail_bld = Builder.init(zero.allocator());
        defer fail_bld.deinit();
        var struct_bld = fail_bld.containerBuilder(.{ .@"struct" = .{} }, null);
        inline for (.{ @as(u32, 42), std.math.nan(f64) }) |val| {
            const res = struct_bld.constDecl(.public, "", null, val);
            try testing.expectError(error.EmptyIdentifier, res);
        }
        try zero.expectNone();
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
        var exprs = [_]Expr{
            .{ .identifier = &type_buf },       .{ .identifier = &ext_type_buf },
            .{ .integer_literal = &align_buf }, .{ .enum_literal = &addr_buf },
            .{ .string_literal = &sect_buf },   .{ .integer_literal = &val_buf },
        };
        const placed_decl = try bld.decl(&exprs[0], &exprs[5], .{
            .doc_comment = &doc_placed,
            .kind = .variable,
            .modifier = .@"export",
            .alignment = &exprs[2],
            .@"addrspace" = &exprs[3],
            .@"linksection" = &exprs[4],
        });
        const ext_decl = try bld.decl(&exprs[1], null, .{
            .doc_comment = &doc_ext,
            .kind = .variable,
            .modifier = .{ .@"extern" = &lib_buf },
        });
        for ([_][]u8{
            &doc_placed, &doc_ext,  &type_buf, &ext_type_buf,
            &align_buf,  &addr_buf, &sect_buf, &lib_buf,
            &val_buf,
        }) |buf| @memset(buf, 'Z');
        @memset(&exprs, Expr.int(999));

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
        var tag_expr: Expr = .{ .identifier = &tag_buf };
        var union_bld = bld.containerBuilder(
            .{ .@"union" = .{ .enum_type = tag_expr } },
            &union_doc,
        );
        try union_bld.field("item", u32_ty, null, .{});
        const union_desc = try union_bld.finish();
        @memset(&union_doc, 'Z');
        @memset(&tag_buf, 'Z');
        tag_expr = Expr.int(999);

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
        try bad_union.field("item", u32_ty, null, .{});
        const before_owned = bld.owned_ptrs.count();
        try testing.expectError(error.InvalidIdentifier, bad_union.finish());
        try testing.expectEqual(before_owned, bld.owned_ptrs.count());
    }
}

test "BlockBuilder and ContainerBuilder finish isolates frozen slices from later mutation" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // Post-finish appends force ArrayList reallocation (0xAA poison in Debug/ReleaseSafe).
    var blk_bld = bld.blockBuilder(null);
    try blk_bld.ret(1);
    const frozen_blk = try blk_bld.finish();
    const frozen_fn = try bld.func(&.{}, u32_ty, &blk_bld, .{});
    for (2..8) |num| try blk_bld.ret(num);
    blk_bld.list.items[0] = .{ .expression = .{ .identifier = "bad id; inject" } };

    try helpers.expectRenderedNamed(frozen_fn, "firstOnly", .public,
        \\pub fn firstOnly() u32 {
        \\    return 1;
        \\}
    );
    const recloned_blk = try bld.create(Block, frozen_blk);
    try testing.expectEqual(frozen_blk.statements.ptr, recloned_blk.statements.ptr);
    try testing.expectError(
        error.InvalidIdentifier,
        bld.create(Block, .{ .statements = blk_bld.list.items }),
    );

    var cont_bld = bld.containerBuilder(.{ .@"struct" = .{} }, null);
    try cont_bld.field("first", u32_ty, null, .{});
    const frozen_cont = try cont_bld.finish();
    for ([_][]const u8{ "second", "third", "fourth", "fifth" }) |name|
        try cont_bld.field(name, u32_ty, null, .{});
    cont_bld.members.items[0] = .{ .field = .{
        .name = "bad field",
        .type_expression = u32_ty,
    } };

    try helpers.expectRenderedNamed(frozen_cont, "Frozen", .public,
        \\pub const Frozen = struct {
        \\    first: u32,
        \\};
    );
    const recloned_cont = try bld.create(Container, frozen_cont.*);
    try testing.expectEqual(frozen_cont.members.ptr, recloned_cont.members.ptr);
    const tampered_cont: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = cont_bld.members.items,
    };
    try testing.expectError(error.InvalidIdentifier, bld.create(Container, tampered_cont));
}

test "Builder.cloneVal rejects cyclic and over-deep external descriptors" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // Direct self-cycle via .one pointer.
    var self_expr: Expr = Expr.int(0);
    self_expr = .{ .grouped = &self_expr };
    try testing.expectError(error.CycleDetected, bld.create(Expr, self_expr));

    // Mutual 2-cycle via .optional_type.
    var node_a: Expr = Expr.int(0);
    var node_b: Expr = .{ .optional_type = &node_a };
    node_a = .{ .optional_type = &node_b };
    try testing.expectError(error.CycleDetected, bld.create(Expr, node_a));

    // Slice-mediated Block cycle.
    var blk_stmts = [_]Stmt{.{ .expression = Expr.int(0) }};
    const cyc_blk: Block = .{ .statements = &blk_stmts };
    blk_stmts[0] = .{ .expression = .{ .block = &cyc_blk } };
    try testing.expectError(error.CycleDetected, bld.create(Block, cyc_blk));

    // Slice-mediated Container cycle.
    var members = [_]Container.Member{undefined};
    const cyc_cont: Container = .{ .kind = .{ .@"struct" = .{} }, .members = &members };
    const cyc_decl: Decl = .{ .value = .{ .container = &cyc_cont } };
    members[0] = Container.Member.pubConst("Self", &cyc_decl);
    try testing.expectError(error.CycleDetected, bld.create(Container, cyc_cont));

    // Acyclic depth 512 succeeds; depth 513 returns DepthLimitExceeded.
    var chain: [514]Expr = undefined;
    chain[0] = Expr.ident("leaf");
    for (1..chain.len) |idx| chain[idx] = .{ .optional_type = &chain[idx - 1] };
    _ = try bld.create(Expr, chain[512]);
    try testing.expectError(error.DepthLimitExceeded, bld.create(Expr, chain[513]));

    // Builder remains usable after rejected cycles/depths (no stale visiting sentinels).
    const recovered = try bld.ident("ok");
    const rec_decl: Decl = .{ .value = recovered.* };
    try helpers.expectRenderedNamed(rec_decl, "v", .public, "pub const v = ok;");
}

test "Builder deinit is idempotent, foldBinary checks empty slices, and body accepts primitives" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // Idempotent double-deinit and safe post-deinit reuse.
    _ = try bld.ident("before_deinit");
    bld.deinit();
    bld.deinit();
    const reused = try bld.ident("after_deinit");
    try testing.expectEqualStrings("after_deinit", reused.identifier);

    // foldBinary rejects an empty runtime slice with error.EmptyOperandList instead of panicking.
    const empty_slice: []const Expr = &.{};
    try testing.expectError(error.EmptyOperandList, bld.foldBinary(.add, empty_slice));

    // Builder.body normalizes primitive bool, int, and float operands into expression statements.
    const if_int = try bld.stmt(.@"if", &.{
        .condition = try bld.ident("cond"),
        .then_body = try bld.body(1),
        .else_branch = .{ .body = try bld.body(@as(i64, -7)) },
    });
    const if_bool = try bld.stmt(.@"if", &.{
        .condition = try bld.ident("cond"),
        .then_body = try bld.body(true),
        .else_branch = .{ .body = try bld.body(1.5) },
    });
    const fn_desc = try bld.func(&.{}, null, .{ if_int, if_bool }, .{});
    try helpers.expectRenderedNamed(fn_desc, "primBodies", .public,
        \\pub fn primBodies() void {
        \\    if (cond) 1 else -7;
        \\    if (cond) true else 1.5;
        \\}
    );

    // Builder rejects pointer-discard captures (`|*_|`) before allocating.
    try testing.expectError(
        error.InvalidIdentifier,
        bld.make(Ctrl.Capture, .{ .name = "_", .by_pointer = true }),
    );
}

test "Builder type, postfix, structInit, control-flow, SwitchBuilder, and Container helpers" {
    const alloc = testing.allocator;
    var bld = Builder.init(alloc);
    defer bld.deinit();

    // 1. Type combinators + toExpr(*const Container / *const FunctionDeclaration).
    const many_ty = try bld.manyPtr(u8_ty, .{
        .is_const = true,
        .is_volatile = true,
        .sentinel = Expr.intPtr(0),
        .alignment = Expr.intPtr(4),
    });
    const c_ptr_ty = try bld.cPtr(u8_ty, .{ .is_const = true });
    const slice_ty = try bld.slice(u32_ty, .{
        .is_const = true,
        .is_allowzero = true,
        .alignment = Expr.intPtr(8),
        .@"addrspace" = Expr.tagPtr("generic"),
        .sentinel = Expr.intPtr(0),
    });
    const arr_sent = try bld.arraySentinel(4, 0, u8_ty);
    const err_set = try bld.errSet(&.{ "Bad", "const" });
    const empty_err = try bld.errSet(&.{});
    const err_union = try bld.errUnion(err_set, slice_ty);
    const cb_ty = try bld.fnType(
        &.{try bld.param(null, u32_ty, .{})},
        null,
        .{ .is_var_args = true, .calling_convention = Expr.tagPtr("c") },
    );

    var inner_rec = bld.containerBuilder(.{ .@"struct" = .{} }, null);
    try inner_rec.field("value", u32_ty, 0, .{});
    const inner_ptr = try inner_rec.finish();
    const fn_ptr = try bld.func(&.{}, u32_ty, &.{}, .{});

    var types_cont = bld.containerBuilder(.{ .@"struct" = .{} }, "Type showcase.");
    try types_cont.constDecl(.public, "Many", null, many_ty);
    try types_cont.constDecl(.public, "CPtr", null, c_ptr_ty);
    try types_cont.constDecl(.public, "ErrUnion", null, err_union);
    try types_cont.constDecl(.public, "EmptyErr", null, empty_err);
    try types_cont.constDecl(.public, "ArrSent", null, arr_sent);
    try types_cont.constDecl(.public, "Cb", null, cb_ty);
    try types_cont.decl(.public, "Inner", null, inner_ptr, .{ .doc_comment = "Nested struct." });
    try types_cont.constDecl(.public, "FnSig", null, fn_ptr);
    try types_cont.varDecl(.private, "counter", u32_ty, 0);
    try types_cont.testDecl("inner check", .{try bld.stmtExpr(try bld.thisExpr())});
    try types_cont.testDeclIdent("Inner", .{try bld.stmtReturn(null)});
    try helpers.expectRenderedNamed(
        try types_cont.finish(),
        "Types",
        .public,
        "pub const Types = struct {\n" ++
            "    //! Type showcase.\n" ++
            "    pub const Many = [*:0]align(4) const volatile u8;\n" ++
            "    pub const CPtr = [*c]const u8;\n" ++
            "    pub const ErrUnion = error{ Bad, @\"const\" }!" ++
            "[:0]align(8) addrspace(.generic) allowzero const u32;\n" ++
            "    pub const EmptyErr = error{};\n" ++
            "    pub const ArrSent = [4:0]u8;\n" ++
            "    pub const Cb = fn (u32, ...) callconv(.c) void;\n" ++
            "    /// Nested struct.\n" ++
            "    pub const Inner = struct {\n" ++
            "        value: u32 = 0,\n" ++
            "    };\n" ++
            "    pub const FnSig = fn () u32;\n" ++
            "    var counter: u32 = 0;\n" ++
            "    test \"inner check\" {\n" ++
            "        @This();\n" ++
            "    }\n" ++
            "    test Inner {\n" ++
            "        return;\n" ++
            "    }\n" ++
            "};",
    );

    // 2. Postfix (unwrap, subslice, fieldPath), ergonomic structInit (anonymous, pairs, empty).
    const base = Expr.ident("items");
    const chained = try bld.fieldPath(try bld.unwrap(base), &.{ "meta", "len" });
    const same_base = try bld.fieldPath(base, &.{});
    try testing.expectEqualStrings("items", same_base.identifier);
    const anon_init = try bld.structInit(null, .{
        .flag = true,
        .count = chained,
        .sub = try bld.subslice(base, 0, 2, 0),
        .open = try bld.subslice(base, 1, null, null),
        .empty = try bld.structInit(null, .{}, .{}),
    }, .{ .trailing_comma = true });
    const pair_init = try bld.structInit(Expr.ident("Cfg"), .{
        .{ "a-b", 1 },
        .{ "const", try bld.errorVal("const") },
    }, .{});
    const init_arr = try bld.arrayInit(null, .{ anon_init, pair_init }, .{
        .trailing_comma = true,
    });
    const init_decl = try bld.decl(null, init_arr, .{});
    try helpers.expectRenderedNamed(init_decl, "inits", .public,
        \\pub const inits = .{
        \\    .{
        \\        .flag = true,
        \\        .count = items.?.meta.len,
        \\        .sub = items[0..2 :0],
        \\        .open = items[1..],
        \\        .empty = .{},
        \\    },
        \\    Cfg{ .@"a-b" = 1, .@"const" = error.@"const" },
        \\};
    );

    // 3. Control-flow combinators, BlockBuilder, SwitchBuilder + post-finish UAF isolation.
    var sw_bld = try bld.switchBuilder(null, Expr.ident("tag"));
    try sw_bld.case(0, 10);
    const val_plus_one = try bld.binary(.add, Expr.ident("val"), 1);
    try sw_bld.caseRange(1, 3, try bld.cap("val", false), val_plus_one, .{});
    try sw_bld.caseItems(.{ 4, try bld.switchRange(5, 6) }, null, 20, .{ .is_inline = true });
    try sw_bld.elseCase(Builder.unreachableExpr());
    const frozen_sw = try sw_bld.finish();
    for (0..8) |extra_idx| try sw_bld.case(extra_idx + 10, extra_idx);
    sw_bld.prongs.items[0].capture = .{ .name = "bad id" };

    var inner_blk = bld.blockBuilder("inner_blk");
    try inner_blk.breakStmt("inner_blk", 7);
    const blk_val: Block = .{ .statements = &.{try bld.stmtAssign(Expr.ident("idx"), 2)} };
    const ptr_blk_body = try bld.body(&blk_val);
    try testing.expect(ptr_blk_body == .block);

    var body_bld = bld.blockBuilder(null);
    const num = try body_bld.letTyped("num", u32_ty, try bld.ifExpr(
        Expr.ident("flag"),
        try bld.tryExpr(Expr.ident("fallible")),
        try bld.catchExpr(Expr.ident("fallible"), "err", Expr.ident("err")),
        .{ .payload_capture = try bld.cap("val", false), .else_capture = "none" },
    ));
    const idx = try body_bld.localDecl(
        .variable,
        "idx",
        usize_ty,
        0,
        .{ .alignment = Expr.intPtr(4) },
    );
    try body_bld.whileStmt(
        try bld.binary(.less_than, idx, num),
        .{try bld.stmtContinue(null, null)},
        .{
            .continue_expression = try bld.contAssign(idx, try bld.binary(.add, idx, 1)),
            .else_body = try bld.body(try bld.stmtAssign(idx, 0)),
        },
    );
    try body_bld.forStmt(
        .{ try bld.forExpr(base), try bld.forRange(0, null) },
        &.{ try bld.cap("elem", true), try bld.cap("_", false) },
        .{try bld.stmtExpr(frozen_sw)},
        .{ .else_body = try bld.body(try bld.stmtAssign(idx, 1)) },
    );
    try body_bld.blockStmt(&inner_blk);
    try body_bld.retVoid();

    const cf_fn = try bld.func(&.{}, null, &body_bld, .{});
    try helpers.expectRenderedNamed(cf_fn, "runAll", .public,
        \\pub fn runAll() void {
        \\    const num: u32 = if (flag) |val| try fallible else |none| fallible catch |err| err;
        \\    var idx: usize align(4) = 0;
        \\    while (idx < num) : (idx = idx + 1) {
        \\        continue;
        \\    } else idx = 0;
        \\    for (items, 0..) |*elem, _| {
        \\        switch (tag) {
        \\            0 => 10,
        \\            1...3 => |val| val + 1,
        \\            inline 4, 5...6 => 20,
        \\            else => unreachable,
        \\        }
        \\    } else idx = 1;
        \\    inner_blk: {
        \\        break :inner_blk 7;
        \\    }
        \\    return;
        \\}
    );

    // 4. Error paths on new Builder helpers (including eager structural pre-checks).
    try testing.expectError(error.InvalidLiteral, bld.externLib(""));
    try testing.expectError(error.InvalidLiteral, bld.externLib("a\x00b"));
    try testing.expectError(error.InvalidLiteral, bld.importExpr(""));
    try testing.expectError(error.InvalidLiteral, bld.importExpr("a\x00b"));
    try testing.expectError(error.InvalidLiteral, bld.testDecl("", &.{}));
    try testing.expectError(error.InvalidLiteral, bld.testDecl("a\x00b", &.{}));
    var labeled_blk = bld.blockBuilder("bad_lbl");
    try testing.expectError(error.InvalidDeclaration, bld.testDecl(null, &labeled_blk));
    try testing.expectError(
        error.InvalidComptimeDeclaration,
        bld.stmtDeclWithOptions(.constant, "x", u32_ty, 1, .{ .is_comptime = true }),
    );
    try testing.expectError(error.InvalidIdentifier, bld.cap("_", true));
    try testing.expectError(
        error.InvalidDeclaration,
        bld.stmtIf(Expr.ident("cond"), 1, null, .{ .else_capture = "err" }),
    );
    try testing.expectError(
        error.InvalidDeclaration,
        bld.stmtWhile(Expr.ident("cond"), &.{}, .{ .else_capture = "err" }),
    );
    try testing.expectError(error.EmptyForInputs, bld.stmtFor(.{}, &.{}, &.{}, .{}));
    try testing.expectError(
        error.CaptureCountMismatch,
        bld.stmtFor(.{Expr.ident("items")}, &.{}, &.{}, .{}),
    );
    const bad_branch = try bld.stmtDecl(.constant, "local", null, 1);
    try testing.expectError(error.InvalidBranchStatement, bld.stmtDefer(bad_branch));
    try testing.expectError(error.InvalidBranchStatement, bld.stmtErrdefer(bad_branch));
    try testing.expectError(error.InvalidBranchStatement, bld.stmtComptime(bad_branch));
    try testing.expectError(
        error.InvalidBranchStatement,
        bld.stmtIf(Expr.ident("cond"), bad_branch, null, .{}),
    );
    var err_sw = try bld.switchBuilder(null, Expr.ident("tag"));
    try testing.expectError(error.InvalidSwitchProng, err_sw.caseItems(.{}, null, 1, .{}));
    try testing.expectError(error.InvalidBranchStatement, err_sw.case(0, bad_branch));
}

fn fileBuilderScenario(alloc: Allocator) !void {
    var file = try zast.FileBuilder.init(alloc);
    defer file.deinit();

    try file.comment("Generated file.");
    try file.doc("FileBuilder test module.");
    try file.constDecl(.public, "prior", null, 1);
    const prior_imp = try file.importDecl("prior", "prior_mod");
    try testing.expectEqualStrings("prior_0", prior_imp.identifier);
    const std_mod = try file.importDecl("std", "std");
    const std_dup = try file.importDecl("std", "std");
    try testing.expectEqual(std_mod, std_dup);
    const other_std = try file.importDecl("std", "other_std");
    try testing.expectEqualStrings("std_0", other_std.identifier);
    const raw_quoted = try file.importDecl("@\"std\"", "quoted_mod");
    try testing.expectEqualStrings("@\"@\\\"std\\\"\"", raw_quoted.identifier);

    var rec = file.builder.containerBuilder(.{ .@"struct" = .{} }, null);
    try rec.field("count", Expr.ident("u32"), 0, .{});
    try file.container(.public, "Record", &rec, .{ .doc_comment = "A documented record." });
    try file.constDecl(.public, "debug", null, try file.builder.field(std_mod, "debug"));
    try file.varDecl(.private, "hits", Expr.ident("usize"), 0);
    var fn_body = file.builder.blockBuilder(null);
    try fn_body.ret(try file.builder.field(other_std, "value"));
    try file.func(.public, "getVal", &.{}, Expr.ident("u32"), &fn_body, .{});
    try file.testDecl("smoke", .{try file.builder.stmtReturn(null)});
    try file.testDeclIdent("Record", .{try file.builder.stmtReturn(null)});

    const rendered = try file.finishRenderAlloc();
    defer alloc.free(rendered);
    try testing.expectEqualStrings(
        \\// Generated file.
        \\//! FileBuilder test module.
        \\pub const prior = 1;
        \\const prior_0 = @import("prior_mod");
        \\const std = @import("std");
        \\const std_0 = @import("other_std");
        \\const @"@\"std\"" = @import("quoted_mod");
        \\/// A documented record.
        \\pub const Record = struct {
        \\    count: u32 = 0,
        \\};
        \\pub const debug = std.debug;
        \\var hits: usize = 0;
        \\pub fn getVal() u32 {
        \\    return std_0.value;
        \\}
        \\test "smoke" {
        \\    return;
        \\}
        \\test Record {
        \\    return;
        \\}
        \\
    , rendered);
    file.deinit();
    file.deinit();
}

test "FileBuilder unifies Builder and AstContext with deduplicated imports and OOM safety" {
    try fileBuilderScenario(testing.allocator);
    try helpers.checkAllocationFailures(fileBuilderScenario, .{});

    const alloc = testing.allocator;
    var file = try zast.FileBuilder.init(alloc);
    defer file.deinit();
    try testing.expectError(error.InvalidLiteral, file.importDecl("bad", ""));
    try testing.expectError(error.InvalidLiteral, file.importDecl("bad", "a\x00b"));
    try testing.expect(!file.builder.scope.contains("bad"));

    const bare_struct: Container = .{ .kind = .{ .@"struct" = .{} } };
    try file.container(.public, "Empty", bare_struct, .{});
    var owned = try file.finishOwned();
    defer owned.deinit(alloc);
    const rendered = try owned.renderAlloc(alloc);
    defer alloc.free(rendered);
    try testing.expectEqualStrings("pub const Empty = struct {};\n", rendered);

    // Finalized and post-deinit calls fail closed with InvalidLifecycle and leave scope intact.
    try testing.expectError(error.InvalidLifecycle, file.importDecl("late", "late_mod"));
    try testing.expect(!file.builder.scope.contains("late"));
    const bad_cont: Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .field = .{ .name = "bad id", .type_expression = u8_ty } }},
    };
    try testing.expectError(error.InvalidLifecycle, file.container(.public, "A", bad_cont, .{}));
    try testing.expectError(error.InvalidLifecycle, file.container(.public, "A", &bad_cont, .{}));

    file.deinit();
    try testing.expectError(error.InvalidLifecycle, file.comment("after deinit"));
    try testing.expectError(error.InvalidLifecycle, file.doc("after deinit"));
    try testing.expectError(error.InvalidLifecycle, file.importDecl("x", "std"));
    try testing.expectError(error.InvalidLifecycle, file.constDecl(.public, "x", null, 1));
    file.deinit();
}

fn fileBuilderResetScenario(alloc: Allocator) !void {
    var file = try zast.FileBuilder.init(alloc);
    defer file.deinit();

    const std_first = try file.importDecl("std", "std");
    try file.constDecl(.public, "first", null, try file.builder.field(std_first, "debug"));

    // Resetting or deinitializing public `file.builder` must not leave `file.imports` dangling
    // or cause a duplicate `@import("std")` declaration.
    _ = file.builder.reset(.free_all);
    const std_after_free = try file.importDecl("std", "std");
    try testing.expectEqualStrings("std", std_after_free.identifier);
    try file.constDecl(.public, "second", null, try file.builder.field(std_after_free, "mem"));

    _ = file.builder.reset(.retain_capacity);
    const std_after_retain = try file.importDecl("std", "std");
    try file.constDecl(.public, "third", null, try file.builder.field(std_after_retain, "math"));

    file.builder.deinit();
    const std_after_deinit = try file.importDecl("std", "std");
    try file.constDecl(.public, "fourth", null, try file.builder.field(std_after_deinit, "fmt"));

    const rendered = try file.finishRenderAlloc();
    defer alloc.free(rendered);
    try testing.expectEqualStrings(
        \\const std = @import("std");
        \\pub const first = std.debug;
        \\pub const second = std.mem;
        \\pub const third = std.math;
        \\pub const fourth = std.fmt;
        \\
    , rendered);
}

test "FileBuilder reset/deinit, reentrant emit, block comments, and char surrogates" {
    try fileBuilderResetScenario(testing.allocator);
    try helpers.checkAllocationFailures(fileBuilderResetScenario, .{});

    const alloc = testing.allocator;

    // Reentrant custom root emitter mutating `file.builder.scope` during `FileBuilder.emit`.
    const ReentrantEmitter = struct {
        file: *zast.FileBuilder,

        pub fn emit(
            self: @This(),
            emit_alloc: Allocator,
            ctx: *zast.AstContext,
            name: []const u8,
            visibility: Decl.Visibility,
        ) !void {
            _ = try self.file.builder.reserveName(name);
            _ = try self.file.builder.freshName("reentrant");
            const desc: Decl = .{ .value = Expr.int(7) };
            _ = try ctx.emitChild(emit_alloc, .member, .{
                .descriptor = desc,
                .name = name,
                .visibility = visibility,
            });
            const decl_idx: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(ctx.nodes.len - 1));
            try ctx.emitter(emit_alloc).addDeclaration(decl_idx);
        }
    };
    {
        var file = try zast.FileBuilder.init(alloc);
        defer file.deinit();
        try file.emit(.public, "reentrant_decl", ReentrantEmitter{ .file = &file });
        const rendered = try file.finishRenderAlloc();
        defer alloc.free(rendered);
        try testing.expectEqualStrings("pub const reentrant_decl = 7;\n", rendered);
    }

    // In-block `//` comments: empty block, leading, intermediate, multiline, trailing, and errors.
    {
        var bld = Builder.init(alloc);
        defer bld.deinit();

        var only_cmt = bld.blockBuilder(null);
        try only_cmt.comment("empty body note");
        const empty_fn = try bld.func(&.{}, null, &only_cmt, .{});
        try helpers.expectRenderedNamed(empty_fn, "emptyNote", .public,
            \\pub fn emptyNote() void {
            \\    // empty body note
            \\}
        );

        var body_bld = bld.blockBuilder(null);
        try body_bld.comment("Compute doubled input.");
        const doubled = try body_bld.let("doubled", try bld.binary(.mul, Expr.ident("input"), 2));
        try body_bld.comment("Line one\n\nLine two");
        try body_bld.ret(doubled);
        try body_bld.comment("Trailing block comment");
        const cmt_fn = try bld.func(
            &.{try bld.param("input", u32_ty, .{})},
            u32_ty,
            &body_bld,
            .{},
        );
        try helpers.expectRenderedNamed(cmt_fn, "commented", .public,
            \\pub fn commented(input: u32) u32 {
            \\    // Compute doubled input.
            \\    const doubled = input * 2;
            \\    // Line one
            \\    //
            \\    // Line two
            \\    return doubled;
            \\    // Trailing block comment
            \\}
        );

        // Invalid comment text and single-branch comment rejections.
        try testing.expectError(error.InvalidLiteral, bld.stmtComment("bad\x01"));
        try testing.expectError(error.InvalidLiteral, bld.stmt(.comment, "bad\r"));
        try testing.expectError(error.InvalidLiteral, body_bld.comment("bad\t"));
        const cmt_stmt = try bld.stmtComment("valid");
        try testing.expectError(error.InvalidBranchStatement, bld.stmtDefer(cmt_stmt));
        try testing.expectError(
            error.InvalidBranchStatement,
            bld.stmtIf(Expr.ident("cond"), cmt_stmt, null, .{}),
        );
        var raw_ctx = try zast.AstContext.init(alloc);
        defer raw_ctx.deinit(alloc);
        try testing.expectError(
            error.InvalidBranchStatement,
            raw_ctx.emitChild(alloc, .node, cmt_stmt),
        );

        // Lone UTF-16 surrogates rejected by Literal.char and Builder.char (SEC-P3-1).
        try testing.expectError(error.InvalidLiteral, Literal.char(alloc, 0xd800));
        try testing.expectError(error.InvalidLiteral, Literal.char(alloc, 0xdfff));
        try testing.expectError(error.InvalidLiteral, bld.char(0xd800));
        try testing.expectError(error.InvalidLiteral, bld.char(0xdfff));
        const below = try bld.char(0xd7ff);
        const above = try bld.char(0xe000);
        try testing.expect(below.* == .char_literal and above.* == .char_literal);
    }

    // NameScope peekFresh / commitFresh abort + OOM coverage.
    {
        const peekCommit = struct {
            fn run(step_alloc: Allocator) !void {
                var scope: Identifier.NameScope = .empty;
                defer scope.deinit(step_alloc);
                _ = try scope.reserve(step_alloc, "item_0");
                const aborted = try scope.peekFresh(step_alloc, "item");
                try testing.expectEqualStrings("item_1", aborted.raw);
                step_alloc.free(aborted.raw);
                try testing.expect(!scope.contains("item_1"));
                const chosen = try scope.peekFresh(step_alloc, "item");
                const committed = try scope.commitFresh(step_alloc, "item", chosen);
                try testing.expectEqualStrings("item_1", committed);
                try testing.expectEqualStrings("item_2", try scope.fresh(step_alloc, "item"));
            }
        }.run;
        try peekCommit(alloc);
        try helpers.checkAllocationFailures(peekCommit, .{});
    }
}

test "FileBuilder prevents post-reset alias collisions and poisons context on post-emit OOM" {
    const alloc = testing.allocator;

    // B3: resetting or deinitializing `file.builder` re-seeds previously emitted names so
    // subsequent `importDecl` calls never emit duplicate top-level bindings.
    {
        var file = try zast.FileBuilder.init(alloc);
        defer file.deinit();
        const mod_first = try file.importDecl("std", "std");
        try file.constDecl(.public, "alias_a", null, try file.builder.field(mod_first, "debug"));
        try file.constDecl(.public, "shared", null, 1);

        _ = file.builder.reset(.free_all);
        const mod_second = try file.importDecl("std", "other_std");
        const mod_shared = try file.importDecl("shared", "shared_mod");
        try file.constDecl(.public, "alias_b", null, try file.builder.field(mod_second, "mem"));
        try file.constDecl(.public, "alias_c", null, try file.builder.field(mod_shared, "val"));

        file.builder.deinit();
        const mod_third = try file.importDecl("std", "third_std");
        try file.constDecl(.public, "alias_d", null, try file.builder.field(mod_third, "fmt"));

        const rendered = try file.finishRenderAlloc();
        defer alloc.free(rendered);
        try testing.expectEqualStrings(
            \\const std = @import("std");
            \\pub const alias_a = std.debug;
            \\pub const shared = 1;
            \\const std_0 = @import("other_std");
            \\const shared_0 = @import("shared_mod");
            \\pub const alias_b = std_0.mem;
            \\pub const alias_c = shared_0.val;
            \\const std_1 = @import("third_std");
            \\pub const alias_d = std_1.fmt;
            \\
        , rendered);

        const sentinel = try alloc.dupeSentinel(u8, rendered, 0);
        defer alloc.free(sentinel);
        var tree = try std.zig.Ast.parse(alloc, sentinel, .{});
        defer tree.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), tree.errors.len);
        var zir = try std.zig.AstGen.generate(alloc, tree);
        defer zir.deinit(alloc);
        try testing.expect(!zir.hasCompileErrors());
    }

    // B4: any OOM after `emitChecked` mutates `context` poisons `context.state = .failed`.
    {
        var long_alias_buf: [5000]u8 = @splat('a');
        long_alias_buf[1] = '-';
        const long_alias: []const u8 = &long_alias_buf;
        for (0..128) |fail_idx| {
            var failing = testing.FailingAllocator.init(alloc, .{
                .fail_index = fail_idx,
                .resize_fail_index = 0,
            });
            const fail_alloc = failing.allocator();
            var file = zast.FileBuilder.init(fail_alloc) catch continue;
            defer file.deinit();
            if (file.importDecl(long_alias, "some_mod")) |_| {
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                if (file.context.declarations.items.len > 0)
                    try testing.expectEqual(
                        zast.AstContext.LifecycleState.failed,
                        file.context.state,
                    );
            }
        }
        for (0..64) |fail_idx| {
            var failing = testing.FailingAllocator.init(alloc, .{
                .fail_index = fail_idx,
                .resize_fail_index = 0,
            });
            const fail_alloc = failing.allocator();
            var file = zast.FileBuilder.init(fail_alloc) catch continue;
            defer file.deinit();
            const desc: Decl = .{ .value = Expr.int(1) };
            if (file.emit(.public, "const", desc)) |_| {
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                if (file.context.declarations.items.len > 0)
                    try testing.expectEqual(
                        zast.AstContext.LifecycleState.failed,
                        file.context.state,
                    );
            }
        }
    }
}
