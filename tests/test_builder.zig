//! Unit, parser-differential, lifetime, determinism, and OOM tests for
//! `Identifier`, `NameScope`, `Literal`, and `Builder`.

const std = @import("std");
const testing = std.testing;
const zast = @import("zast");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;
const Builder = zast.Builder;
const Identifier = zast.Identifier;
const Literal = zast.Literal;
const NameScope = zast.NameScope;

fn expectSingleToken(
    allocator: std.mem.Allocator,
    spelling: []const u8,
    expected_tag: std.zig.Token.Tag,
) !void {
    const z_buf = try allocator.allocSentinel(u8, spelling.len, 0);
    defer allocator.free(z_buf);
    @memcpy(z_buf, spelling);
    var tokenizer = std.zig.Tokenizer.init(z_buf);
    const first = tokenizer.next();
    const second = tokenizer.next();
    try testing.expectEqual(expected_tag, first.tag);
    try testing.expectEqual(@as(usize, 0), first.loc.start);
    try testing.expectEqual(spelling.len, first.loc.end);
    try testing.expectEqual(std.zig.Token.Tag.eof, second.tag);
}

fn emitDeclAndExpect(
    allocator: std.mem.Allocator,
    declaration: anytype,
    name: []const u8,
    expected_source: [:0]const u8,
) !void {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, declaration, name, .public);
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
}

test "Identifier escape and escapeCapture handle keywords, primitives, punctuation, and errors" {
    const allocator = testing.allocator;
    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "counter", .want = "counter" },
        .{ .raw = "_hidden", .want = "_hidden" },
        .{ .raw = "const", .want = "@\"const\"" },
        .{ .raw = "error", .want = "@\"error\"" },
        .{ .raw = "anytype", .want = "@\"anytype\"" },
        .{ .raw = "comptime", .want = "@\"comptime\"" },
        .{ .raw = "align", .want = "@\"align\"" },
        .{ .raw = "type", .want = "@\"type\"" },
        .{ .raw = "u32", .want = "@\"u32\"" },
        .{ .raw = "true", .want = "@\"true\"" },
        .{ .raw = "null", .want = "@\"null\"" },
        .{ .raw = "_", .want = "@\"_\"" },
        .{ .raw = "a-b", .want = "@\"a-b\"" },
        .{ .raw = "4four", .want = "@\"4four\"" },
        .{ .raw = "a b", .want = "@\"a b\"" },
        .{ .raw = "a\"b\nc", .want = "@\"a\\\"b\\nc\"" },
        .{ .raw = "caf\xc3\xa9", .want = "@\"caf\xc3\xa9\"" },
        .{ .raw = "\xff", .want = "@\"\\xff\"" },
    };
    for (cases) |entry| {
        const escaped = try Identifier.escape(allocator, entry.raw);
        defer allocator.free(escaped);
        try testing.expectEqualStrings(entry.want, escaped);
        try Identifier.validate(escaped);
        try expectSingleToken(allocator, escaped, .identifier);
    }

    const discard_cap = try Identifier.escapeCapture(allocator, "_");
    defer allocator.free(discard_cap);
    try testing.expectEqualStrings("_", discard_cap);

    const kw_cap = try Identifier.escapeCapture(allocator, "const");
    defer allocator.free(kw_cap);
    try testing.expectEqualStrings("@\"const\"", kw_cap);

    try testing.expectError(error.EmptyIdentifier, Identifier.escape(allocator, ""));
    try testing.expectError(error.EmptyIdentifier, Identifier.escapeCapture(allocator, ""));
    try testing.expectError(error.InvalidIdentifier, Identifier.escape(allocator, "\x00"));
    try testing.expectError(error.InvalidIdentifier, Identifier.escape(allocator, "a\x00b"));
    try testing.expectError(error.InvalidIdentifier, Identifier.escapeCapture(allocator, "a\x00b"));
}

test "Identifier validate and validateBuiltin enforce exact single-token rules" {
    const allocator = testing.allocator;
    const valid_ids = [_][]const u8{
        "counter",
        "_",
        "u32",
        "type",
        "true",
        "false",
        "null",
        "undefined",
        "@\"const\"",
        "@\"a-b\"",
        "@\"\\xff\"",
        "@\"caf\xc3\xa9\"",
    };
    for (valid_ids) |spelling| {
        try Identifier.validate(spelling);
        try expectSingleToken(allocator, spelling, .identifier);
    }

    try testing.expectError(error.EmptyIdentifier, Identifier.validate(""));
    const invalid_ids = [_][]const u8{
        "const",
        "error",
        "anytype",
        "comptime",
        "123",
        "a-b",
        "a + b",
        "a; b",
        " foo",
        "foo ",
        "\xef\xbb\xbffoo",
        "@\"\"",
        "@\"\\x00\"",
        "@\"\\u{0}\"",
        "@\"a\x00b\"",
        "@\"unterminated",
        "@\"bad\\escape\"",
        "@\"a\" @\"b\"",
        "@\"line\nbreak\"",
        "@\"tab\tchar\"",
        "@\"trailing\\",
        "@import",
    };
    for (invalid_ids) |spelling| {
        try testing.expectError(error.InvalidIdentifier, Identifier.validate(spelling));
    }

    const valid_builtins = [_][]const u8{
        "@import",
        "@Vector",
        "@intCast",
        "@This",
        "@export",
        "@extern",
        "@_x1",
    };
    for (valid_builtins) |spelling| {
        try Identifier.validateBuiltin(spelling);
        try expectSingleToken(allocator, spelling, .builtin);
    }

    try testing.expectError(error.EmptyIdentifier, Identifier.validateBuiltin(""));
    const invalid_builtins = [_][]const u8{
        "import",
        "@",
        "@123",
        "@\"foo\"",
        "@import(\"std\")",
        " @import",
        "@import ",
        "@a-b",
    };
    for (invalid_builtins) |spelling| {
        try testing.expectError(error.InvalidIdentifier, Identifier.validateBuiltin(spelling));
    }
}

test "Literal handles wide ints, signed minInt, bigint strings, strings, chars, and primitives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Unsigned decimal and hex across widths up to u256 + comptime_int.
    const bn254_scalar: u256 =
        0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
    const goldilocks: u64 = 0xffffffff00000001;

    try testing.expectEqualStrings("0", (try Literal.uint(alloc, 0)).integer_literal);
    try testing.expectEqualStrings(
        "18446744073709551615",
        (try Literal.uint(alloc, std.math.maxInt(u64))).integer_literal,
    );
    try testing.expectEqualStrings(
        "0xffffffff00000001",
        (try Literal.uintHex(alloc, goldilocks)).integer_literal,
    );
    try testing.expectEqualStrings(
        "0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47",
        (try Literal.uintHex(alloc, bn254_scalar)).integer_literal,
    );
    try testing.expectEqualStrings(
        "21888242871839275222246405745257275088696311157297823662689037894645226208583",
        (try Literal.uint(alloc, bn254_scalar)).integer_literal,
    );

    // Signed minInt values encode negation structurally without overflow.
    const min_i64 = try Literal.int(alloc, std.math.minInt(i64));
    try testing.expectEqual(zast.UnaryOperator.negation, min_i64.unary.operator);
    try testing.expectEqualStrings("9223372036854775808", min_i64.unary.operand.integer_literal);

    const min_i128 = try Literal.int(alloc, std.math.minInt(i128));
    try testing.expectEqualStrings(
        "170141183460469231731687303715884105728",
        min_i128.unary.operand.integer_literal,
    );

    const min_i256 = try Literal.int(alloc, std.math.minInt(i256));
    try testing.expectEqualStrings(
        "57896044618658097711785492504343953926634992332820282019728792003956564819968",
        min_i256.unary.operand.integer_literal,
    );

    const neg_comptime = try Literal.int(alloc, -42);
    try testing.expectEqualStrings("42", neg_comptime.unary.operand.integer_literal);
    try testing.expectEqualStrings("7", (try Literal.int(alloc, @as(i32, 7))).integer_literal);
    try testing.expectEqualStrings("0", (try Literal.int(alloc, @as(u0, 0))).integer_literal);
    try testing.expectEqualStrings(
        "1",
        (try Literal.int(alloc, @as(i1, -1))).unary.operand.integer_literal,
    );

    // Arbitrary-width bigint decimal and hex strings.
    const big_dec = try Literal.bigUintDecimal(
        alloc,
        "115792089237316195423570985008687907853269984665640564039457584007913129639935",
    );
    try Literal.validateIntegerLiteral(big_dec.integer_literal);
    try expectSingleToken(testing.allocator, big_dec.integer_literal, .number_literal);

    const big_hex_bare = try Literal.bigUintHex(alloc, "dead_beef_0001");
    try testing.expectEqualStrings("0xdead_beef_0001", big_hex_bare.integer_literal);
    const big_hex_prefixed = try Literal.bigUintHex(alloc, "0xffffffff00000001");
    try testing.expectEqualStrings("0xffffffff00000001", big_hex_prefixed.integer_literal);

    for ([_][]const u8{ "", "01", "-1", "0x10", "1.5", "1__2", "1_", "1 2" }) |bad_dec| {
        try testing.expectError(error.InvalidLiteral, Literal.bigUintDecimal(alloc, bad_dec));
    }
    for ([_][]const u8{ "", "0x", "0X10", "0x0x1", "0x_1", "0x1_", "0x1__2", "gg", " 1" }) |bad| {
        try testing.expectError(error.InvalidLiteral, Literal.bigUintHex(alloc, bad));
    }

    // String escaping round-trips identically through std.zig.string_literal.parseAlloc.
    const raw_samples = [_][]const u8{
        "",
        "hello",
        "quote \" slash \\ nl \n cr \r tab \t nul \x00 ctrl \x07 \x7f",
        "utf8 caf\xc3\xa9 \xe2\x9a\xa1 raw \xff line \xe2\x80\xa8 bom \xef\xbb\xbf",
    };
    for (raw_samples) |raw| {
        const expr = try Literal.string(alloc, raw);
        try Literal.validateStringLiteral(expr.string_literal);
        try expectSingleToken(testing.allocator, expr.string_literal, .string_literal);
        const decoded = try std.zig.string_literal.parseAlloc(
            testing.allocator,
            expr.string_literal,
        );
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(raw, decoded);
    }

    // Char escaping round-trips through std.zig.parseCharLiteral.
    for ([_]u21{ 'a', '\'', '\\', '\n', '\r', '\t', 0, 0x7f, '⚡', 0x10ffff }) |codepoint| {
        const expr = try Literal.char(alloc, codepoint);
        try Literal.validateCharLiteral(expr.char_literal);
        try expectSingleToken(testing.allocator, expr.char_literal, .char_literal);
        try testing.expectEqual(
            std.zig.ParsedCharLiteral{ .success = codepoint },
            std.zig.parseCharLiteral(expr.char_literal),
        );
    }
    try testing.expectError(error.InvalidLiteral, Literal.char(alloc, 0x110000));

    // Zero-allocation primitive literals.
    try testing.expectEqualStrings("true", Literal.boolean(true).identifier);
    try testing.expectEqualStrings("false", Literal.boolean(false).identifier);
    try testing.expectEqualStrings("null", Literal.null_value.identifier);
    try testing.expectEqualStrings("undefined", Literal.undefined_value.identifier);

    // Validators accept legal forms and reject malformed tokens.
    try Literal.validateNumberLiteral("3.14e-2");
    try Literal.validateNumberLiteral("0x1.fp+3");
    try testing.expectError(error.InvalidLiteral, Literal.validateIntegerLiteral("3.14"));
    try testing.expectError(error.InvalidLiteral, Literal.validateNumberLiteral("01"));
    try testing.expectError(error.InvalidLiteral, Literal.validateNumberLiteral("1 + 2"));
    try testing.expectError(error.InvalidLiteral, Literal.validateStringLiteral("\"unterminated"));
    try testing.expectError(error.InvalidLiteral, Literal.validateStringLiteral("\"\\y\""));
    try testing.expectError(error.InvalidLiteral, Literal.validateStringLiteral("\"a\" \"b\""));
    try testing.expectError(error.InvalidLiteral, Literal.validateStringLiteral("\"\n\""));
    try testing.expectError(error.InvalidLiteral, Literal.validateCharLiteral("''"));
    try testing.expectError(error.InvalidLiteral, Literal.validateCharLiteral("'ab'"));
    try testing.expectError(error.InvalidLiteral, Literal.validateCharLiteral("'\\y'"));
    try testing.expectError(error.InvalidLiteral, Literal.validateCharLiteral("'a' 'b'"));
    try testing.expectError(error.InvalidLiteral, Literal.validateCharLiteral("'\\u{110000}'"));
    // Truncated and invalid raw UTF-8 sequences must return InvalidLiteral without panicking.
    const invalid_utf8_chars = [_][]const u8{
        "'\xc3'",
        "'\xe2\x82'",
        "'\xf0\x9f\x98'",
        "'\xff'",
        "'\x80'",
        "'\xc0\xaf'",
    };
    for (invalid_utf8_chars) |bad_utf8| {
        try testing.expectError(error.InvalidLiteral, Literal.validateCharLiteral(bad_utf8));
    }
}

test "Identifier.decode and NameScope normalize plain and quoted identifier collisions" {
    const allocator = testing.allocator;
    const decode_cases = [_]struct { spelling: []const u8, want: []const u8 }{
        .{ .spelling = "tmp_0", .want = "tmp_0" },
        .{ .spelling = "@\"tmp_0\"", .want = "tmp_0" },
        .{ .spelling = "@\"\\x74mp_0\"", .want = "tmp_0" },
        .{ .spelling = "@\"const\"", .want = "const" },
        .{ .spelling = "@\"a-b\"", .want = "a-b" },
        .{ .spelling = "@\"caf\xc3\xa9\"", .want = "caf\xc3\xa9" },
    };
    for (decode_cases) |entry| {
        const decoded = try Identifier.decode(allocator, entry.spelling);
        defer allocator.free(decoded);
        try testing.expectEqualStrings(entry.want, decoded);
    }
    try testing.expectError(error.EmptyIdentifier, Identifier.decode(allocator, ""));
    for ([_][]const u8{ "const", "a-b", "@\"\"", "@\"\\x00\"", "@\"unterminated" }) |bad| {
        try testing.expectError(error.InvalidIdentifier, Identifier.decode(allocator, bad));
    }

    var scope: NameScope = .empty;
    defer scope.deinit(allocator);

    // Quoted and hex-escaped spellings normalize to the same identity as plain identifiers.
    try testing.expectEqualStrings("tmp_0", try scope.reserveRaw(allocator, "@\"tmp_0\""));
    try testing.expectEqualStrings("tmp_0", try scope.reserve(allocator, "tmp_0"));
    try testing.expect(scope.contains("tmp_0"));
    try testing.expect(scope.contains("@\"tmp_0\""));
    try testing.expect(scope.contains("@\"\\x74mp_0\""));

    try testing.expectEqualStrings("tmp_1", try scope.reserveRaw(allocator, "@\"\\x74mp_1\""));
    try testing.expect(scope.contains("tmp_1"));
    try testing.expectEqualStrings("tmp_2", try scope.fresh(allocator, "tmp"));

    // Primitive reserved via reserveRaw stays consistent with escaped binding spelling.
    try testing.expectEqualStrings("@\"u32\"", try scope.reserveRaw(allocator, "u32"));
    try testing.expectEqualStrings("@\"u32\"", try scope.reserve(allocator, "u32"));
    try testing.expect(scope.contains("u32"));
    try testing.expect(scope.contains("@\"u32\""));

    // Raw names starting with `@` (and invalid quoted prefixes) match raw and escaped lookups.
    try testing.expectEqualStrings("@\"@path\"", try scope.reserve(allocator, "@path"));
    try testing.expect(scope.contains("@path"));
    try testing.expect(scope.contains("@\"@path\""));
    try testing.expect(!scope.contains("@other"));

    _ = try scope.reserve(allocator, "@\"unterminated");
    try testing.expect(scope.contains("@\"unterminated"));
    try testing.expect(scope.contains("@\"@\\\"unterminated\""));

    // Identifiers > 256 bytes exercise the zero-allocation streaming comparison fallback.
    const long_raw = "long_ident_" ++ @as([280]u8, @splat('x'));
    _ = try scope.reserve(allocator, long_raw);
    const long_quoted = "@\"" ++ long_raw ++ "\"";
    const other_long_quoted = "@\"" ++ @as([291]u8, @splat('y')) ++ "\"";
    try testing.expect(scope.contains(long_raw));
    try testing.expect(scope.contains(long_quoted));
    try testing.expect(!scope.contains(other_long_quoted));
}

test "NameScope generates deterministic collision-free names across repeated runs" {
    const allocator = testing.allocator;
    var first_names: [6][]const u8 = undefined;
    var first_scope: NameScope = .empty;
    defer first_scope.deinit(allocator);

    const reserved_kw = try first_scope.reserve(allocator, "const");
    try testing.expectEqualStrings("@\"const\"", reserved_kw);
    try testing.expect(first_scope.contains("@\"const\""));
    // Idempotent reservation returns existing slice.
    try testing.expectEqualStrings("@\"const\"", try first_scope.reserve(allocator, "const"));
    try testing.expectEqualStrings("@\"u32\"", try first_scope.reserveRaw(allocator, "u32"));
    _ = try first_scope.reserve(allocator, "tmp_0");
    _ = try first_scope.reserve(allocator, "tmp_2");
    _ = try first_scope.reserve(allocator, "a-b_0");

    first_names[0] = try first_scope.fresh(allocator, "tmp");
    first_names[1] = try first_scope.fresh(allocator, "tmp");
    first_names[2] = try first_scope.fresh(allocator, "tmp");
    first_names[3] = try first_scope.fresh(allocator, "a-b");
    first_names[4] = try first_scope.fresh(allocator, "const");
    first_names[5] = try first_scope.fresh(allocator, "1lane");

    try testing.expectEqualStrings("tmp_1", first_names[0]);
    try testing.expectEqualStrings("tmp_3", first_names[1]);
    try testing.expectEqualStrings("tmp_4", first_names[2]);
    try testing.expectEqualStrings("@\"a-b_1\"", first_names[3]);
    try testing.expectEqualStrings("const_0", first_names[4]);
    try testing.expectEqualStrings("@\"1lane_0\"", first_names[5]);

    try testing.expectError(error.EmptyIdentifier, first_scope.fresh(allocator, ""));
    try testing.expectError(error.InvalidIdentifier, first_scope.fresh(allocator, "a\x00b"));
    try testing.expectError(error.EmptyIdentifier, first_scope.reserve(allocator, ""));
    try testing.expectError(error.InvalidIdentifier, first_scope.reserveRaw(allocator, "a; b"));

    // Second independent run produces the exact same sequence.
    var second_scope: NameScope = .empty;
    defer second_scope.deinit(allocator);
    _ = try second_scope.reserve(allocator, "const");
    _ = try second_scope.reserveRaw(allocator, "u32");
    _ = try second_scope.reserve(allocator, "tmp_0");
    _ = try second_scope.reserve(allocator, "tmp_2");
    _ = try second_scope.reserve(allocator, "a-b_0");

    const prefixes = [_][]const u8{ "tmp", "tmp", "tmp", "a-b", "const", "1lane" };
    for (prefixes, first_names) |prefix, expected| {
        const actual = try second_scope.fresh(allocator, prefix);
        try testing.expectEqualStrings(expected, actual);
    }
}

/// Build a function inside a separate stack frame using temporary stack buffers and slices
/// that go out of scope (and are clobbered) before emission.
fn buildDynamicFunctionInLoop(
    builder: *Builder,
    scratch: std.mem.Allocator,
) !*const zast.FunctionDeclaration {
    const field_ty = try builder.ident("Field");
    const type_ty = try builder.identRaw("type");
    const input_id = try builder.ident("input");
    const mul_fn = try builder.field(field_ty, "mul");
    const add_fn = try builder.field(field_ty, "add");

    _ = try builder.reserveName("Field");
    _ = try builder.reserveName("input");

    var stmts: std.ArrayList(zast.Block.Statement) = .empty;
    defer stmts.deinit(scratch);

    // Shared subexpression reused across multiple nodes.
    const shared_base = try builder.index(input_id, try builder.uint(0));
    var running = shared_base;

    for (1..4) |step| {
        // Temporary stack-formatted name and temporary stack argument array.
        var name_buf: [16]u8 = undefined;
        const prefix = std.fmt.bufPrint(&name_buf, "step", .{}) catch unreachable;
        const temp_name = try builder.freshName(prefix);
        const elem = try builder.index(input_id, try builder.uint(step));
        var temp_args = [_]*const zast.Expression{ running, elem };
        const product = try builder.call(mul_fn, &temp_args);
        // Clobber stack buffers before moving on.
        @memset(&name_buf, 'Z');
        temp_args = .{ try builder.uint(99), try builder.uint(99) };

        try stmts.append(scratch, try builder.stmtDeclRaw(.constant, temp_name, null, product));
        running = try builder.identRaw(temp_name);
    }

    // Re-reference `shared_base` again to verify DAG sharing emits fresh nodes cleanly.
    const final_expr = try builder.call(add_fn, &.{ running, shared_base });
    try stmts.append(scratch, try builder.stmtReturn(final_expr));

    const slice_in = try builder.expr(.pointer_type, .{
        .kind = .{ .slice = null },
        .child_type = field_ty,
        .is_const = true,
    });
    var temp_params = [_]zast.FunctionDeclaration.Parameter{
        try builder.param("Field", type_ty, .{ .qualifier = .@"comptime" }),
        try builder.param("input", slice_in, .{}),
    };
    const result = try builder.func(&temp_params, field_ty, stmts.items, .{});
    temp_params[0].name = "CLOBBERED";
    return result;
}

test "Builder deep-copies dynamic loop descriptors and shares DAG expressions safely" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const generated_fn = try buildDynamicFunctionInLoop(&builder, allocator);
    try emitDeclAndExpect(allocator, generated_fn, "foldField",
        \\pub fn foldField(comptime Field: type, input: []const Field) Field {
        \\    const step_0 = Field.mul(input[0], input[1]);
        \\    const step_1 = Field.mul(step_0, input[2]);
        \\    const step_2 = Field.mul(step_1, input[3]);
        \\    return Field.add(step_2, input[0]);
        \\}
    );

    // Resetting clears the embedded NameScope and releases/reuses arena storage cleanly.
    try testing.expect(builder.reset(.retain_capacity));
    try testing.expectEqualStrings("step_0", try builder.freshName("step"));
}

test "Builder constructs types, operators, access, control flow, and declarations accurately" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const u8_ty = try builder.identRaw("u8");
    const usize_ty = try builder.identRaw("usize");
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const four = try builder.uint(4);

    // Enum, union, and struct declarations with escaped names and nested types.
    const status_enum = try builder.create(zast.Container, .{
        .kind = .{ .@"enum" = .{ .backing_type = u8_ty, .non_exhaustive = true } },
        .members = &.{
            .{ .field = .{ .name = try builder.escape("const"), .value = zero } },
            .{ .field = .{ .name = "ready", .value = one } },
        },
    });
    try emitDeclAndExpect(allocator, status_enum, "Status",
        \\pub const Status = enum(u8) {
        \\    @"const" = 0,
        \\    ready = 1,
        \\    _,
        \\};
    );

    const payload_union = try builder.create(zast.Container, .{
        .kind = .{ .@"union" = .inferred },
        .members = &.{
            .{ .field = .{ .name = "empty" } },
            .{ .field = .{ .name = "code", .type_expression = u8_ty } },
        },
    });
    try emitDeclAndExpect(allocator, payload_union, "Payload",
        \\pub const Payload = union(enum) {
        \\    empty,
        \\    code: u8,
        \\};
    );

    // Function exercising operators, access, initializers, control flow, anytype, and literals.
    const err_set = try builder.expr(.error_set_type, &.{
        "Invalid",
        try builder.escape("const"),
    });
    const ret_ty = try builder.expr(.error_union_type, .{
        .error_set = err_set,
        .payload_type = usize_ty,
    });
    const items_ty = try builder.expr(.pointer_type, .{
        .kind = .{ .slice = zero },
        .child_type = u8_ty,
        .is_const = true,
    });
    const opt_ptr_ty = try builder.expr(.optional_type, try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = u8_ty,
    }));
    const arr_ty = try builder.expr(.array_type, .{ .length = four, .child_type = u8_ty });

    const items = try builder.ident("items");
    const maybe_out = try builder.ident("maybe_out");
    const reader = try builder.ident("reader");
    const total = try builder.ident("total");
    const idx = try builder.ident("index");
    const slot = try builder.ident("slot");

    const head_slice = try builder.expr(.slice, .{
        .base = items,
        .start = zero,
        .end = one,
        .sentinel = zero,
    });
    const deref_out = try builder.deref(try builder.expr(.unwrap_optional, maybe_out));
    const init_struct = try builder.expr(.struct_init, .{
        .fields = &.{
            .{ .name = try builder.escape("const"), .value = Builder.boolean(true) },
            .{ .name = "label", .value = try builder.string("a\"b\n") },
            .{ .name = "tag", .value = try builder.enumLit("ready") },
            .{ .name = "mark", .value = try builder.char('\n') },
            .{ .name = "neg", .value = try builder.int(std.math.minInt(i64)) },
            .{ .name = "empty", .value = Builder.nullExpr() },
        },
        .trailing_comma = true,
    });
    const init_arr = try builder.expr(.array_init, .{
        .type_expression = arr_ty,
        .elements = &.{ zero, one },
    });
    const hex_ff = try builder.uintHex(@as(u64, 0xff));
    const builtin_len = try builder.builtinCall("@intCast", &.{hex_ff});
    const grouped_sum = try builder.expr(.grouped, try builder.binary(.add, total, one));
    const negated = try builder.unary(.bit_not, grouped_sum);
    const cond_val = try builder.expr(.@"if", .{
        .condition = try builder.binary(.equal_equal, idx, zero),
        .then_expression = zero,
        .else_expression = try builder.unary(
            .@"try",
            try builder.call(try builder.field(reader, "get"), &.{idx}),
        ),
    });

    const loop_for = try builder.stmt(.@"for", .{
        .inputs = &.{
            .{ .expression = items },
            .{ .range = .{ .start = zero, .end = null } },
        },
        .captures = &.{ .{ .name = "slot", .by_pointer = false }, .{ .name = "index" } },
        .body = try builder.bodyBlock(&.{
            try builder.stmt(.@"if", .{
                .condition = try builder.binary(.equal_equal, slot, zero),
                .then_body = try builder.bodyStmt(try builder.stmt(.@"continue", .{})),
            }),
            try builder.stmtAssign(total, cond_val),
        }),
    });
    const loop_inline = try builder.stmt(.@"for", .{
        .is_inline = true,
        .inputs = &.{.{ .range = .{ .start = zero, .end = four } }},
        .captures = &.{.{ .name = "_" }},
        .body = try builder.bodyBlock(&.{try builder.stmtAssign(
            try builder.identRaw("_"),
            try builder.unary(.address_of, total),
        )}),
    });
    const loop_while = try builder.stmt(.@"while", .{
        .condition = try builder.binary(.less_than, total, four),
        .continue_expression = .{ .assignment = .{
            .target = total.*,
            .value = (try builder.binary(.add, total, one)).*,
        } },
        .body = try builder.bodyBlock(&.{try builder.stmt(.@"break", .{})}),
    });

    const kitchen_fn = try builder.func(&.{
        try builder.param("items", items_ty, .{}),
        try builder.param("maybe_out", opt_ptr_ty, .{}),
        try builder.param("reader", null, .{}),
        try builder.param("_", usize_ty, .{}),
    }, ret_ty, &.{
        try builder.stmtDecl(.variable, "total", usize_ty, zero),
        try builder.stmtDecl(.constant, "head", null, head_slice),
        try builder.stmtAssign(deref_out, try builder.index(items, zero)),
        try builder.stmtDecl(.constant, "cfg", null, init_struct),
        try builder.stmtDecl(.constant, "buf", null, init_arr),
        try builder.stmtDecl(.constant, "casted", null, builtin_len),
        try builder.stmtDecl(.constant, "inv", null, negated),
        try builder.stmt(.block, .{
            .statements = &.{try builder.stmt(.expression, Builder.undefExpr())},
        }),
        loop_for,
        loop_inline,
        loop_while,
        try builder.stmtReturn(total),
    }, .{});

    const record = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{
            .{ .field = .{ .name = "count", .type_expression = usize_ty, .value = zero } },
            .{ .declaration = .{
                .name = "Prime",
                .declaration = .{
                    .kind = .constant,
                    .value = try builder.bigUintHex("ffffffff00000001"),
                },
                .visibility = .public,
            } },
            .{ .declaration = .{
                .name = "Kind",
                .declaration = .{
                    .kind = .constant,
                    .value = try builder.fromType(status_enum),
                },
                .visibility = .public,
            } },
            .{ .function = .{
                .name = "run",
                .declaration = kitchen_fn,
                .visibility = .public,
            } },
        },
    });

    try emitDeclAndExpect(allocator, record, "Record",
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

    // Invalid inputs rejected cleanly without corrupting the builder.
    try testing.expectError(error.InvalidIdentifier, builder.identRaw("a; b"));
    try testing.expectError(error.InvalidIdentifier, builder.builtinCall("bad", &.{}));
    try testing.expectError(
        error.InvalidIdentifier,
        builder.create(zast.Container, .{
            .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "a; b" } } },
            .members = &.{},
        }),
    );
    try testing.expectError(error.InvalidLiteral, builder.bigUintDecimal("01"));
    try testing.expectError(error.InvalidLiteral, builder.char(0x110000));
}

test "Builder stmtDeclRaw preserves freshName spellings without double-escaping" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const u32_ty = try builder.identRaw("u32");
    const first_temp = try builder.freshName("a-b");
    const second_temp = try builder.freshName("a-b");
    const keyword_temp = try builder.freshName("const");

    try testing.expectEqualStrings("@\"a-b_0\"", first_temp);
    try testing.expectEqualStrings("@\"a-b_1\"", second_temp);
    try testing.expectEqualStrings("const_0", keyword_temp);

    const sum_first = try builder.binary(
        .add,
        try builder.identRaw(first_temp),
        try builder.identRaw(second_temp),
    );
    const total = try builder.binary(.add, sum_first, try builder.identRaw(keyword_temp));
    const calc_fn = try builder.func(&.{}, u32_ty, &.{
        try builder.stmtDeclRaw(.constant, first_temp, null, try builder.uint(1)),
        try builder.stmtDeclRaw(.variable, second_temp, u32_ty, try builder.uint(2)),
        try builder.stmtDeclRaw(.constant, keyword_temp, null, try builder.uint(3)),
        try builder.stmtReturn(total),
    }, .{});

    try emitDeclAndExpect(allocator, calc_fn, "compute",
        \\pub fn compute() u32 {
        \\    const @"a-b_0" = 1;
        \\    var @"a-b_1": u32 = 2;
        \\    const const_0 = 3;
        \\    return @"a-b_0" + @"a-b_1" + const_0;
        \\}
    );

    const zero = try builder.uint(0);
    try testing.expectError(error.EmptyIdentifier, builder.stmtDeclRaw(.constant, "", null, zero));
    try testing.expectError(error.EmptyIdentifier, builder.stmtDeclRaw(.variable, "", null, zero));
    for ([_][]const u8{ "_", "u32", "const", "a-b", "a; b" }) |bad_binding| {
        try testing.expectError(
            error.InvalidIdentifier,
            builder.stmtDeclRaw(.constant, bad_binding, null, zero),
        );
        try testing.expectError(
            error.InvalidIdentifier,
            builder.stmtDeclRaw(.variable, bad_binding, null, zero),
        );
    }
}

test "Builder escape and escapeCapture reuse arena slices in O(1) without double-escaping" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const escaped_kw = try builder.escape("const");
    const escaped_cap_kw = try builder.escapeCapture("const");
    const escaped_discard = try builder.escapeCapture("_");
    try testing.expectEqualStrings("@\"const\"", escaped_kw);
    try testing.expectEqualStrings("@\"const\"", escaped_cap_kw);
    try testing.expectEqualStrings("_", escaped_discard);

    const zero = try builder.uint(0);
    const val = try builder.ident("val");
    const decl_stmt = try builder.stmt(.declaration, .{
        .name = escaped_kw,
        .declaration = .{ .kind = .constant, .value = zero },
    });
    const catch_expr = try builder.expr(.@"catch", .{
        .left = val,
        .capture = escaped_cap_kw,
        .right = zero,
    });
    const for_stmt = try builder.stmt(.@"for", .{
        .inputs = &.{.{ .expression = val }},
        .captures = &.{.{ .name = escaped_discard }},
        .body = try builder.bodyBlock(&.{}),
    });

    // Owned escaped slices are reused in O(1) without re-allocating or double-escaping.
    try testing.expectEqual(escaped_kw.ptr, decl_stmt.declaration.name.ptr);
    try testing.expectEqual(escaped_cap_kw.ptr, catch_expr.@"catch".capture.?.ptr);
    try testing.expectEqual(escaped_discard.ptr, for_stmt.@"for".captures[0].name.ptr);

    const demo_fn = try builder.func(
        &.{try builder.param("val", null, .{})},
        try builder.identRaw("u32"),
        &.{
            decl_stmt,
            for_stmt,
            try builder.stmtReturn(catch_expr),
        },
        .{},
    );
    try emitDeclAndExpect(allocator, demo_fn, "escapeReuse",
        \\pub fn escapeReuse(val: anytype) u32 {
        \\    const @"const" = 0;
        \\    for (val) |_| {}
        \\    return val catch |@"const"| 0;
        \\}
    );
}

fn buildFromMutableStackBuffers(builder: *Builder) !struct {
    record: *const zast.Container,
    tagged: *const zast.Container,
    status: *const zast.Container,
} {
    var ident_buf = "alpha".*;
    var field_buf = "value".*;
    var type_buf = "u32".*;
    var tag_buf = "u8".*;
    var param_buf = "input".*;
    var local_buf = "local".*;
    var cap_buf = "item".*;

    var stack_ident: zast.Expression = .{ .identifier = &ident_buf };
    var stack_type: zast.Expression = .{ .identifier = &type_buf };
    var stack_tag: zast.Expression = .{ .identifier = &tag_buf };
    var stack_field_acc: zast.Expression = .{ .field_access = .{
        .base = &stack_ident,
        .name = &field_buf,
    } };
    var stack_inner_stmt: zast.Block.Statement = .{ .return_value = stack_field_acc };
    var stack_inner_stmts = [_]zast.Block.Statement{stack_inner_stmt};
    var stack_nested_block: zast.Block = .{ .statements = &stack_inner_stmts };
    var stack_body_stmts = [_]zast.Block.Statement{
        .{ .declaration = .{
            .name = &local_buf,
            .declaration = .{
                .kind = .constant,
                .type_expression = stack_type,
                .value = stack_ident,
            },
        } },
        .{ .@"for" = .{
            .inputs = &.{.{ .expression = stack_ident }},
            .captures = &.{.{ .name = &cap_buf }},
            .body = .{ .statement = &stack_inner_stmt },
        } },
        .{ .block = &stack_nested_block },
    };
    var stack_params = [_]zast.FunctionDeclaration.Parameter{
        .{ .name = &param_buf, .type_spec = .{ .explicit = stack_type } },
    };

    const copied_fn = try builder.func(&stack_params, &stack_type, &stack_body_stmts, .{});
    var stack_decl: zast.Declaration = .{
        .kind = .constant,
        .type_expression = stack_type,
        .value = stack_ident,
    };
    var stack_members = [_]zast.Container.Member{
        .{ .field = .{ .name = &field_buf, .type_expression = stack_type, .value = stack_ident } },
        .{ .declaration = .{
            .name = &local_buf,
            .declaration = stack_decl,
            .visibility = .public,
        } },
        .{ .function = .{ .name = &param_buf, .declaration = copied_fn, .visibility = .public } },
    };
    const record = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{} },
        .members = &stack_members,
    });

    var stack_union_members = [_]zast.Container.Member{
        .{ .field = .{ .name = &field_buf, .type_expression = stack_type } },
    };
    const tagged = try builder.create(zast.Container, .{
        .kind = .{ .@"union" = .{ .backing_type = stack_tag } },
        .members = &stack_union_members,
    });

    var stack_enum_members = [_]zast.Container.Member{
        .{ .field = .{ .name = &field_buf, .value = .{ .integer_literal = "1" } } },
    };
    const status = try builder.create(zast.Container, .{
        .kind = .{ .@"enum" = .{
            .backing_type = .{ .identifier = &tag_buf },
            .non_exhaustive = true,
        } },
        .members = &stack_enum_members,
    });

    // Clobber every mutable buffer, slice, and struct before returning.
    @memset(&ident_buf, 'Z');
    @memset(&field_buf, 'Z');
    @memset(&type_buf, 'Z');
    @memset(&tag_buf, 'Z');
    @memset(&param_buf, 'Z');
    @memset(&local_buf, 'Z');
    @memset(&cap_buf, 'Z');
    stack_ident = .{ .integer_literal = "999" };
    stack_type = .{ .integer_literal = "999" };
    stack_tag = .{ .integer_literal = "999" };
    stack_field_acc = .{ .integer_literal = "999" };
    stack_inner_stmt = .{ .@"continue" = .{} };
    stack_inner_stmts[0] = .{ .@"continue" = .{} };
    stack_nested_block = .{ .statements = &.{} };
    stack_body_stmts[0] = .{ .@"continue" = .{} };
    stack_params[0] = .{ .name = "CLOBBER", .type_spec = .@"anytype" };
    stack_decl = .{ .kind = .variable, .value = .{ .integer_literal = "0" } };
    stack_members[0] = .{ .field = .{ .name = "CLOBBER" } };
    stack_union_members[0] = .{ .field = .{ .name = "CLOBBER" } };
    stack_enum_members[0] = .{ .field = .{ .name = "CLOBBER" } };

    return .{ .record = record, .tagged = tagged, .status = status };
}

test "Builder deep-copies external buffers across expressions, statements, and aggregates" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const built = try buildFromMutableStackBuffers(&builder);
    try emitDeclAndExpect(allocator, built.record, "Record",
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
    try emitDeclAndExpect(allocator, built.tagged, "Tagged",
        \\pub const Tagged = union(enum(u8)) {
        \\    value: u32,
        \\};
    );
    try emitDeclAndExpect(allocator, built.status, "Status",
        \\pub const Status = enum(u8) {
        \\    value = 1,
        \\    _,
        \\};
    );

    // Owned DAG expressions share subtrees in O(depth) without exponential re-cloning.
    var shared = try builder.ident("seed");
    for (0..30) |_| {
        shared = try builder.binary(.add, shared, shared);
    }
    try testing.expectEqual(zast.BinaryOperator.add, shared.binary.operator);
    try testing.expectEqual(shared.binary.left, shared.binary.right);
}

test "Builder aggregate constructors validate supplied identifier spellings" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const u32_ty = try builder.identRaw("u32");
    const u8_ty = try builder.identRaw("u8");
    const zero = try builder.uint(0);
    const valid_fn = try builder.func(&.{}, null, &.{}, .{});
    const valid_decl = try builder.create(zast.Declaration, .{ .kind = .constant, .value = zero });

    // Parameter validation in func.
    for ([_][]const u8{ "a-b", "const", "u32", "a; b" }) |bad_param| {
        try testing.expectError(
            error.InvalidIdentifier,
            builder.func(
                &.{.{ .name = bad_param, .type_spec = .{ .explicit = u32_ty.* } }},
                null,
                &.{},
                .{},
            ),
        );
    }
    try testing.expectError(
        error.EmptyIdentifier,
        builder.func(&.{.{ .name = "", .type_spec = .{ .explicit = u32_ty.* } }}, null, &.{}, .{}),
    );

    // Raw statement declaration and capture validation in Block / func.
    for ([_][]const u8{ "a-b", "_", "u32", "const" }) |bad_decl_name| {
        const bad_stmt: zast.Block.Statement = .{ .declaration = .{
            .name = bad_decl_name,
            .declaration = .{ .kind = .constant, .value = zero.* },
        } };
        try testing.expectError(
            error.InvalidIdentifier,
            builder.make(zast.Block, .{ .statements = &.{bad_stmt} }),
        );
        try testing.expectError(
            error.InvalidIdentifier,
            builder.func(&.{}, null, &.{bad_stmt}, .{}),
        );
    }
    const bad_capture_stmt: zast.Block.Statement = .{ .@"for" = .{
        .inputs = &.{.{ .expression = zero.* }},
        .captures = &.{.{ .name = "a-b" }},
        .body = .{ .block = .{ .statements = &.{} } },
    } };
    try testing.expectError(
        error.InvalidIdentifier,
        builder.stmt(.block, .{ .statements = &.{bad_capture_stmt} }),
    );

    // Field and member validation in struct, enum, and union containers.
    for ([_][]const u8{ "a-b", "const", "a; b" }) |bad_field| {
        try testing.expectError(
            error.InvalidIdentifier,
            builder.create(zast.Container, .{
                .kind = .{ .@"struct" = .{} },
                .members = &.{.{ .field = .{
                    .name = bad_field,
                    .type_expression = u32_ty,
                } }},
            }),
        );
        try testing.expectError(
            error.InvalidIdentifier,
            builder.create(zast.Container, .{
                .kind = .{ .@"enum" = .{ .backing_type = u8_ty } },
                .members = &.{.{ .field = .{ .name = bad_field } }},
            }),
        );
        try testing.expectError(
            error.InvalidIdentifier,
            builder.create(zast.Container, .{
                .kind = .{ .@"union" = .inferred },
                .members = &.{.{ .field = .{ .name = bad_field } }},
            }),
        );
    }
    try testing.expectError(
        error.EmptyIdentifier,
        builder.create(zast.Container, .{
            .kind = .{ .@"enum" = .{ .backing_type = u8_ty } },
            .members = &.{.{ .field = .{ .name = "" } }},
        }),
    );
    for ([_][]const u8{ "a-b", "const", "a; b" }) |bad_backing| {
        try testing.expectError(
            error.InvalidIdentifier,
            builder.create(zast.Container, .{
                .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = bad_backing } } },
                .members = &.{},
            }),
        );
    }
    try testing.expectError(
        error.EmptyIdentifier,
        builder.create(zast.Container, .{
            .kind = .{ .@"enum" = .{ .backing_type = .{ .identifier = "" } } },
            .members = &.{},
        }),
    );
    for ([_][]const u8{ "a-b", "_", "u32", "const" }) |bad_member| {
        try testing.expectError(
            error.InvalidIdentifier,
            builder.create(zast.Container, .{
                .kind = .{ .@"struct" = .{} },
                .members = &.{.{ .function = .{
                    .name = bad_member,
                    .declaration = valid_fn,
                } }},
            }),
        );
        try testing.expectError(
            error.InvalidIdentifier,
            builder.create(zast.Container, .{
                .kind = .{ .@"struct" = .{} },
                .members = &.{.{ .declaration = .{
                    .name = bad_member,
                    .declaration = valid_decl.*,
                } }},
            }),
        );
    }
}

test "Builder validates nested external expression spellings recursively" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const u32_ty = try builder.identRaw("u32");
    const zero = try builder.uint(0);
    const callee = try builder.ident("add");

    // Multi-token identifier inside an external expression must be rejected across all entrypoints.
    const bad_ident: zast.Expression = .{ .identifier = "left + 1" };
    try testing.expectError(error.InvalidIdentifier, builder.stmtReturn(&bad_ident));
    try testing.expectError(error.InvalidIdentifier, builder.binary(.add, &bad_ident, zero));
    try testing.expectError(error.InvalidIdentifier, builder.call(callee, &.{&bad_ident}));
    try testing.expectError(
        error.InvalidIdentifier,
        builder.func(&.{}, u32_ty, &.{.{ .return_value = bad_ident }}, .{}),
    );
    try testing.expectError(
        error.InvalidIdentifier,
        builder.create(zast.Container, .{
            .kind = .{ .@"struct" = .{} },
            .members = &.{.{ .field = .{
                .name = "slot",
                .type_expression = u32_ty,
                .value = bad_ident,
            } }},
        }),
    );
    try testing.expectError(
        error.InvalidIdentifier,
        builder.create(zast.Container, .{
            .kind = .{ .@"enum" = .{ .backing_type = try builder.identRaw("u8") } },
            .members = &.{.{ .field = .{ .name = "first", .value = bad_ident } }},
        }),
    );
    try testing.expectError(
        error.InvalidIdentifier,
        builder.create(zast.Container, .{
            .kind = .{ .@"union" = .{ .enum_type = bad_ident } },
            .members = &.{},
        }),
    );

    // Every external expression spelling class is validated recursively.
    const invalid_ident_exprs = [_]zast.Expression{
        .{ .identifier = "const" },
        .{ .enum_literal = "a-b" },
        .{ .field_access = .{ .base = zero, .name = "a-b" } },
        .{ .builtin_call = .{ .name = "import", .arguments = &.{} } },
        .{ .error_set_type = &.{"a-b"} },
        .{ .struct_init = .{ .fields = &.{.{ .name = "a-b", .value = zero.* }} } },
        .{ .@"if" = &.{
            .condition = zero,
            .payload_capture = .{ .name = "u32" },
            .then_expression = zero,
            .else_expression = zero,
        } },
        .{ .@"if" = &.{
            .condition = zero,
            .then_expression = zero,
            .else_capture = "a-b",
            .else_expression = zero,
        } },
    };
    for (invalid_ident_exprs) |bad_expr| {
        try testing.expectError(error.InvalidIdentifier, builder.stmtReturn(&bad_expr));
    }

    const invalid_lit_exprs = [_]zast.Expression{
        .{ .integer_literal = "01" },
        .{ .integer_literal = "1 + 2" },
        .{ .integer_literal = "3.14" },
        .{ .string_literal = "\"unterminated" },
        .{ .char_literal = "'\xc3'" },
        .{ .char_literal = "'ab'" },
    };
    for (invalid_lit_exprs) |bad_expr| {
        try testing.expectError(error.InvalidLiteral, builder.stmtReturn(&bad_expr));
    }
    try testing.expectError(
        error.EmptyIdentifier,
        builder.stmtReturn(&.{ .identifier = "" }),
    );
}

fn countDistinctCallSlices(
    allocator: std.mem.Allocator,
    expr: zast.Expression,
    seen: *std.AutoHashMapUnmanaged(usize, void),
) !void {
    if (expr != .call) return;
    const addr = @intFromPtr(expr.call.arguments.ptr);
    if (seen.contains(addr)) return;
    try seen.put(allocator, addr, {});
    for (expr.call.arguments) |arg| try countDistinctCallSlices(allocator, arg, seen);
}

test "Builder preserves shared call and argument slices without exponential cloning" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const u32_ty = try builder.identRaw("u32");
    const add_fn = try builder.ident("add");
    const seed = try builder.ident("seed");

    // 1. Builder-owned depth-16 shared call diamond reuses all 16 arena slices directly in func.
    const depth = 16;
    var owned_slices: [depth]usize = undefined;
    var owned_acc = seed;
    for (0..depth) |level| {
        owned_acc = try builder.call(add_fn, &.{ owned_acc, owned_acc });
        owned_slices[level] = @intFromPtr(owned_acc.call.arguments.ptr);
    }
    const owned_fn = try builder.func(&.{}, u32_ty, &.{try builder.stmtReturn(owned_acc)}, .{});
    var owned_seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer owned_seen.deinit(allocator);
    try countDistinctCallSlices(allocator, owned_fn.body.statements[0].return_value.?, &owned_seen);
    try testing.expectEqual(@as(usize, depth), owned_seen.count());
    for (owned_slices) |orig_addr| try testing.expect(owned_seen.contains(orig_addr));

    // 2. External depth-16 shared call diamond memoizes slices linearly (16, not 65,535) and
    //    remains deep-copied after stack buffers are clobbered.
    var ext_seed_buf = "seed".*;
    var ext_callee_buf = "add".*;
    const ext_callee: zast.Expression = .{ .identifier = &ext_callee_buf };
    var ext_args: [depth][2]zast.Expression = undefined;
    var ext_calls: [depth]zast.Expression = undefined;
    for (0..depth) |level| {
        const prev: zast.Expression = if (level == 0)
            .{ .identifier = &ext_seed_buf }
        else
            ext_calls[level - 1];
        ext_args[level] = .{ prev, prev };
        ext_calls[level] = .{ .call = .{ .callee = &ext_callee, .arguments = &ext_args[level] } };
    }
    const ext_fn = try builder.func(
        &.{},
        u32_ty,
        &.{.{ .return_value = ext_calls[depth - 1] }},
        .{},
    );
    // Clobber external stack arrays after func returns.
    @memset(&ext_seed_buf, 'Z');
    @memset(&ext_callee_buf, 'Z');
    for (&ext_args) |*pair| pair.* = .{ .{ .integer_literal = "9" }, .{ .integer_literal = "9" } };

    var ext_seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer ext_seen.deinit(allocator);
    try countDistinctCallSlices(allocator, ext_fn.body.statements[0].return_value.?, &ext_seen);
    try testing.expectEqual(@as(usize, depth), ext_seen.count());
    for (&ext_args) |*pair| try testing.expect(!ext_seen.contains(@intFromPtr(pair)));

    // Verify depth-2 external shared diamond renders the original pre-clobber identifiers.
    var small_seed = "val".*;
    var small_fn_name = "mix".*;
    const small_callee: zast.Expression = .{ .identifier = &small_fn_name };
    var small_args_0 = [_]zast.Expression{
        .{ .identifier = &small_seed },
        .{ .identifier = &small_seed },
    };
    const small_call_0: zast.Expression = .{ .call = .{
        .callee = &small_callee,
        .arguments = &small_args_0,
    } };
    var small_args_1 = [_]zast.Expression{ small_call_0, small_call_0 };
    const small_call_1: zast.Expression = .{ .call = .{
        .callee = &small_callee,
        .arguments = &small_args_1,
    } };
    const small_fn = try builder.func(&.{}, u32_ty, &.{.{ .return_value = small_call_1 }}, .{});
    @memset(&small_seed, 'Z');
    @memset(&small_fn_name, 'Z');
    small_args_0[0] = .{ .integer_literal = "0" };
    small_args_1[0] = .{ .integer_literal = "0" };
    try emitDeclAndExpect(allocator, small_fn, "diamond",
        \\pub fn diamond() u32 {
        \\    return mix(mix(val, val), mix(val, val));
        \\}
    );
}

fn allocationSweep(backing_allocator: std.mem.Allocator) !void {
    var failing = testing.FailingAllocator.init(backing_allocator, .{ .resize_fail_index = 0 });
    const allocator = failing.allocator();

    // 1. Standalone Identifier + NameScope cleanup.
    {
        const esc = try Identifier.escape(allocator, "const");
        defer allocator.free(esc);
        const decoded = try Identifier.decode(allocator, "@\"\\x74mp_0\"");
        defer allocator.free(decoded);
        var scope: NameScope = .empty;
        defer scope.deinit(allocator);
        _ = try scope.reserveRaw(allocator, "@\"tmp_0\"");
        _ = try scope.reserveRaw(allocator, "u32");
        _ = try scope.reserve(allocator, "@path");
        try testing.expect(scope.contains("@path"));
        _ = try scope.fresh(allocator, "tmp");
        _ = try scope.fresh(allocator, "a-b");
    }

    // 2. Literal + Builder + checked AstContext end-to-end cleanup.
    var builder = Builder.init(allocator);
    defer builder.deinit();
    _ = try builder.int(std.math.minInt(i128));
    _ = try builder.bigUintHex("0xffffffff00000001");
    _ = try builder.string("hello\nworld");
    _ = try builder.char('⚡');
    const escaped_tmp = try builder.freshName("a-b");
    _ = try builder.stmtDeclRaw(.variable, escaped_tmp, null, try builder.uint(1));
    _ = try buildFromMutableStackBuffers(&builder);
    const seed_callee: zast.Expression = .{ .identifier = "mix" };
    const leaf_args = [_]zast.Expression{ .{ .identifier = "x" }, .{ .identifier = "x" } };
    const leaf_call: zast.Expression = .{ .call = .{
        .callee = &seed_callee,
        .arguments = &leaf_args,
    } };
    const shared_args = [_]zast.Expression{ leaf_call, leaf_call };
    const shared_call: zast.Expression = .{ .call = .{
        .callee = &seed_callee,
        .arguments = &shared_args,
    } };
    _ = try builder.func(&.{}, null, &.{.{ .return_value = shared_call }}, .{});
    const func_decl = try buildDynamicFunctionInLoop(&builder, allocator);

    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    const root_name = try Identifier.escape(builder.allocator(), "foldField");
    try context.emitChecked(allocator, func_decl, root_name, .public);
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
}

test "Identifier, NameScope, Literal, and Builder clean up on every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationSweep, .{});
}

test "Builder deep-clones and validates container and function_type expressions" {
    const allocator = testing.allocator;
    var builder = Builder.init(allocator);
    defer builder.deinit();

    var field_name = "count".*;
    var field_type_name = "u32".*;
    var fields = [_]zast.Container.Member{.{ .field = .{
        .name = &field_name,
        .type_expression = .{ .identifier = &field_type_name },
    } }};
    var local_container: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &fields,
    };

    const via_expr = try builder.expr(.container, &local_container);
    const via_from_type = try builder.fromType(&local_container);
    try testing.expect(via_from_type.* == .container);

    var ret_name = "bool".*;
    var params = [_]zast.FunctionDeclaration.Parameter{.{
        .type_spec = .{ .explicit = .{ .identifier = &field_type_name } },
    }};
    var local_fn: zast.FunctionDeclaration = .{
        .parameters = &params,
        .return_type = .{ .identifier = &ret_name },
    };
    const fn_type_expr = try builder.expr(.function_type, &local_fn);

    // Mutate all caller-owned stack storage after importing into Builder.
    @memset(&field_name, 'X');
    @memset(&field_type_name, 'Y');
    @memset(&ret_name, 'Z');
    fields[0] = .{ .field = .{ .name = "mutated", .type_expression = .{ .identifier = "i8" } } };
    local_container.members = &.{};
    params[0] = .{ .type_spec = .{ .explicit = .{ .identifier = "i8" } } };
    local_fn.parameters = &.{};

    try emitDeclAndExpect(allocator, zast.Declaration{ .value = via_expr.* }, "ViaExpr",
        \\pub const ViaExpr = struct {
        \\    count: u32,
        \\};
    );
    try emitDeclAndExpect(allocator, zast.Declaration{ .value = via_from_type.* }, "ViaFromType",
        \\pub const ViaFromType = struct {
        \\    count: u32,
        \\};
    );
    try emitDeclAndExpect(allocator, zast.Declaration{ .value = fn_type_expr.* }, "FnType",
        \\pub const FnType = fn (u32) bool;
    );

    const invalid_container: zast.Container = .{
        .kind = .{ .@"struct" = .{} },
        .members = &.{.{ .field = .{
            .name = "bad field",
            .type_expression = .{ .identifier = "u32" },
        } }},
    };
    try testing.expectError(
        error.InvalidIdentifier,
        builder.expr(.container, &invalid_container),
    );
}

test "Builder leaf-first pre-check rejects invalid flat descriptors with zero allocations" {
    var zero_alloc = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var builder = Builder.init(zero_alloc.allocator());
    defer builder.deinit();

    const unowned_leaf: zast.Expression = .{ .identifier = "valid_leaf" };
    const unowned_param: zast.FunctionDeclaration.Parameter = .{
        .name = "arg",
        .type_spec = .{ .explicit = .{ .identifier = "u32" } },
    };

    try testing.expectError(
        error.InvalidIdentifier,
        builder.expr(.field_access, .{ .base = &unowned_leaf, .name = "bad name" }),
    );
    try testing.expectError(
        error.InvalidIdentifier,
        builder.expr(.builtin_call, .{
            .name = "missing_at",
            .arguments = &.{&unowned_leaf},
        }),
    );
    try testing.expectError(
        error.InvalidIdentifier,
        builder.expr(.error_set_type, &.{ "ValidErr", "bad err" }),
    );
    try testing.expectError(
        error.InvalidLiteral,
        builder.create(zast.FunctionDeclaration, .{
            .modifier = .{ .@"extern" = "unquoted" },
            .parameters = &.{unowned_param},
        }),
    );
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_index);
}
