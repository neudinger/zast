//! Postfix access, slicing, dereference, optional unwrap, and lvalue tests.
//!
//! ## Coverage
//!
//! - Exact AST tags, `main_token`, `Node.Data`, and `extra_data` layouts for
//!   `.array_access`, `.slice_open`, `.slice`, closed and open `.slice_sentinel`,
//!   `.deref`, and `.unwrap_optional`, including nested slices inside slice bounds.
//! - Dot-leading upper-bound grouping for ordinary and sentinel slices (`..(.expr)`).
//! - `.suffix` precedence chaining, weaker-base grouping, operator/type-annotation
//!   composition, and explicit `.grouped` behavior.
//! - Writable lvalue assignments in `Block.Statement.assignment`.
//! - Runtime behavioral assertions against the compiled `generated_smoke` module.
//! - Deterministic allocation-failure cleanup (`resize_fail_index = 0`).

const std = @import("std");
const testing = std.testing;
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const zast = @import("zast");
const generated_smoke = @import("generated_smoke");
const helpers = @import("helpers.zig");
const AstContext = zast.AstContext;
const Block = zast.Block;
const Expression = zast.Expression;

fn ref(comptime expr: Expression) *const Expression {
    const Holder = struct {
        const node = expr;
    };
    return &Holder.node;
}

fn ident(comptime name: []const u8) *const Expression {
    return ref(.{ .identifier = name });
}

fn bin(
    comptime operator: zast.BinaryOperator,
    comptime left: *const Expression,
    comptime right: *const Expression,
) *const Expression {
    return ref(.{ .binary = .{ .operator = operator, .left = left, .right = right } });
}

fn unr(
    comptime operator: zast.UnaryOperator,
    comptime operand: *const Expression,
) *const Expression {
    return ref(.{ .unary = .{ .operator = operator, .operand = operand } });
}

fn idx(comptime base: *const Expression, comptime index: *const Expression) *const Expression {
    return ref(.{ .array_access = .{ .base = base, .index = index } });
}

fn slc(
    comptime base: *const Expression,
    comptime start: *const Expression,
    comptime end: ?*const Expression,
    comptime sentinel: ?*const Expression,
) *const Expression {
    return ref(.{ .slice = .{ .base = base, .start = start, .end = end, .sentinel = sentinel } });
}

fn field(comptime base: *const Expression, comptime name: []const u8) *const Expression {
    return ref(.{ .field_access = .{ .base = base, .name = name } });
}

fn deref(comptime operand: *const Expression) *const Expression {
    return ref(.{ .deref = operand });
}

fn unwrap(comptime operand: *const Expression) *const Expression {
    return ref(.{ .unwrap_optional = operand });
}

fn assign(target: *const Expression, value: *const Expression) Block.Statement {
    return .{ .assignment = .{ .target = target.*, .value = value.* } };
}

const base_id = ident("items");
const index_id = ident("index");
const start_id = ident("start");
const end_id = ident("end");
const sent_id = ident("sentinel");
const ptr_id = ident("ptr");
const maybe_id = ident("maybe");
const left_id = ident("left");
const right_id = ident("right");
const val_id = ident("value");
const data_id = ident("data");
const zero_lit = ref(.{ .integer_literal = "0" });
const one_lit = ref(.{ .integer_literal = "1" });
const two_lit = ref(.{ .integer_literal = "2" });

fn emitNamedTree(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
) !AstContext.OwnedAst {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, description, name, .public);
    return context.finishOwned(allocator);
}

fn rootInitNode(tree: *const Ast) Ast.Node.Index {
    return tree.fullVarDecl(tree.rootDecls()[0]).?.ast.init_node.unwrap().?;
}

fn expectIdent(tree: *const Ast, node: Ast.Node.Index, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, tree.tokenSlice(tree.nodeMainToken(node)));
}

fn expectOptIdent(tree: *const Ast, node: Ast.Node.OptionalIndex, expected: ?[]const u8) !void {
    if (expected) |name| {
        try expectIdent(tree, node.unwrap().?, name);
    } else {
        try testing.expectEqual(Ast.Node.OptionalIndex.none, node);
    }
}

fn emitAndCheckAccess(
    allocator: std.mem.Allocator,
    expr: Expression,
    expected_tag: Ast.Node.Tag,
    expected_main_token: Token.Tag,
    expected_extra_words: usize,
    expected_expr: []const u8,
) !AstContext.OwnedAst {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, zast.Declaration{ .value = expr }, "Generated", .public);
    try testing.expectEqual(expected_extra_words, context.extra_data.items.len);
    var owned = try context.finishOwned(allocator);
    errdefer owned.deinit(allocator);

    const node = rootInitNode(&owned.tree);
    try testing.expectEqual(expected_tag, owned.tree.nodeTag(node));
    const main_token = owned.tree.nodeMainToken(node);
    try testing.expectEqual(expected_main_token, owned.tree.tokenTag(main_token));

    const expected_source = try std.fmt.allocPrintSentinel(
        allocator,
        "pub const Generated = {s};",
        .{expected_expr},
        0,
    );
    defer allocator.free(expected_source);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
    return owned;
}

fn expectConstructedExpression(
    allocator: std.mem.Allocator,
    expr: Expression,
    expected_expr: []const u8,
) !void {
    errdefer std.debug.print("Access case ({s}): {s}\n", .{ @tagName(expr), expected_expr });
    const expected_source = try std.fmt.allocPrintSentinel(
        allocator,
        "pub const Generated = {s};",
        .{expected_expr},
        0,
    );
    defer allocator.free(expected_source);

    var owned = try emitNamedTree(allocator, zast.Declaration{ .value = expr }, "Generated");
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &owned.tree, expected_source);
}

test "access, slice, deref, and unwrap emit exact Zig 0.17.0 tokens, tags, and extra_data" {
    const allocator = testing.allocator;

    // 1. `.array_access` -> `.l_bracket`, `.node_and_node`, 0 extra words.
    {
        var owned = try emitAndCheckAccess(
            allocator,
            idx(base_id, index_id).*,
            .array_access,
            .l_bracket,
            0,
            "items[index]",
        );
        defer owned.deinit(allocator);
        const lhs, const rhs = owned.tree.nodeData(rootInitNode(&owned.tree)).node_and_node;
        try expectIdent(&owned.tree, lhs, "items");
        try expectIdent(&owned.tree, rhs, "index");
    }

    // 2. All 4 slice combinations -> `.slice_open`, `.slice`, closed/open `.slice_sentinel`.
    const SliceRow = struct {
        Expression,
        Ast.Node.Tag,
        usize,
        ?[]const u8,
        ?[]const u8,
        []const u8,
    };
    const slice_cases = [_]SliceRow{
        .{ slc(base_id, start_id, null, null).*, .slice_open, 0, null, null, "items[start..]" },
        .{ slc(base_id, start_id, end_id, null).*, .slice, 2, "end", null, "items[start..end]" },
        .{
            slc(base_id, start_id, end_id, sent_id).*,
            .slice_sentinel,
            3,
            "end",
            "sentinel",
            "items[start..end :sentinel]",
        },
        .{
            slc(base_id, start_id, null, sent_id).*,
            .slice_sentinel,
            3,
            null,
            "sentinel",
            "items[start.. :sentinel]",
        },
    };
    for (slice_cases) |case| {
        var owned = try emitAndCheckAccess(
            allocator,
            case[0],
            case[1],
            .l_bracket,
            case[2],
            case[5],
        );
        defer owned.deinit(allocator);
        const info = owned.tree.fullSlice(rootInitNode(&owned.tree)).?;
        try expectIdent(&owned.tree, info.ast.sliced, "items");
        try expectIdent(&owned.tree, info.ast.start, "start");
        try expectOptIdent(&owned.tree, info.ast.end, case[3]);
        try expectOptIdent(&owned.tree, info.ast.sentinel, case[4]);
    }

    // 3. `.deref` -> single `.period_asterisk` token, `.node` payload, 0 extra words.
    {
        var owned = try emitAndCheckAccess(
            allocator,
            deref(ptr_id).*,
            .deref,
            .period_asterisk,
            0,
            "ptr.*",
        );
        defer owned.deinit(allocator);
        const node = rootInitNode(&owned.tree);
        try testing.expectEqualStrings(".*", owned.tree.tokenSlice(owned.tree.nodeMainToken(node)));
        try expectIdent(&owned.tree, owned.tree.nodeData(node).node, "ptr");
    }

    // 4. `.unwrap_optional` -> `.period` main token + `.question_mark` in `.node_and_token`.
    {
        var owned = try emitAndCheckAccess(
            allocator,
            unwrap(maybe_id).*,
            .unwrap_optional,
            .period,
            0,
            "maybe.?",
        );
        defer owned.deinit(allocator);
        const child, const question_token =
            owned.tree.nodeData(rootInitNode(&owned.tree)).node_and_token;
        try testing.expectEqual(Token.Tag.question_mark, owned.tree.tokenTag(question_token));
        try expectIdent(&owned.tree, child, "maybe");
    }
}

test "nested slices inside slice bounds preserve extra_data indices" {
    const outer = comptime slc(
        ident("buffer"),
        idx(slc(ident("starts"), zero_lit, one_lit, null), zero_lit),
        idx(slc(ident("ends"), one_lit, two_lit, null), zero_lit),
        idx(slc(ident("sentinels"), zero_lit, one_lit, null), zero_lit),
    ).*;
    try expectConstructedExpression(
        testing.allocator,
        outer,
        "buffer[starts[0..1][0]..ends[1..2][0] :sentinels[0..1][0]]",
    );
}

test "dot-leading slice upper bounds group cleanly for ordinary and sentinel slices" {
    const limit_struct = comptime ref(.{ .struct_init = .{
        .fields = &.{.{ .name = "limit", .value = two_lit.* }},
    } });
    const limit_field = comptime field(limit_struct, "limit");
    const tuple_init = comptime ref(.{ .array_init = .{ .elements = &.{ one_lit.*, two_lit.* } } });
    const tuple_idx = comptime idx(tuple_init, zero_lit);
    const enum_bound = comptime ref(.{ .enum_literal = "limit" });
    const nested_ptr = comptime deref(field(tuple_idx, "ptr"));
    const enum_call = comptime ref(.{ .call = .{ .callee = field(enum_bound, "len") } });
    const sat_bin = comptime bin(.add_sat, limit_field, one_lit);
    const add_bin = comptime bin(.add, limit_field, one_lit);
    const shl_bin = comptime ref(.{ .shift_left = .{ .left = tuple_idx, .right = one_lit } });
    const grp_limit = comptime ref(.{ .grouped = limit_field });

    const cases = [_]struct { Expression, []const u8 }{
        .{ slc(data_id, zero_lit, enum_bound, null).*, "data[0..(.limit)]" },
        .{ slc(data_id, zero_lit, limit_struct, null).*, "data[0..(.{ .limit = 2 })]" },
        .{ slc(data_id, zero_lit, limit_field, null).*, "data[0..(.{ .limit = 2 }.limit)]" },
        .{ slc(data_id, zero_lit, tuple_init, null).*, "data[0..(.{ 1, 2 })]" },
        .{ slc(data_id, zero_lit, tuple_idx, null).*, "data[0..(.{ 1, 2 }[0])]" },
        .{ slc(data_id, zero_lit, nested_ptr, null).*, "data[0..(.{ 1, 2 }[0].ptr.*)]" },
        .{ slc(data_id, zero_lit, enum_call, null).*, "data[0..(.limit.len())]" },
        .{ slc(data_id, zero_lit, sat_bin, null).*, "data[0..(.{ .limit = 2 }.limit +| 1)]" },
        .{ slc(data_id, zero_lit, add_bin, null).*, "data[0..(.{ .limit = 2 }.limit + 1)]" },
        .{ slc(data_id, zero_lit, shl_bin, null).*, "data[0..(.{ 1, 2 }[0] << 1)]" },
        .{ slc(data_id, zero_lit, grp_limit, null).*, "data[0..(.{ .limit = 2 }.limit)]" },
        // Sentinel slices (`..end :sentinel`) and non-dot upper bound.
        .{ slc(data_id, zero_lit, enum_bound, zero_lit).*, "data[0..(.limit) :0]" },
        .{ slc(data_id, zero_lit, limit_field, zero_lit).*, "data[0..(.{ .limit = 2 }.limit) :0]" },
        .{ slc(data_id, zero_lit, tuple_idx, zero_lit).*, "data[0..(.{ 1, 2 }[0]) :0]" },
        .{
            slc(data_id, zero_lit, sat_bin, zero_lit).*,
            "data[0..(.{ .limit = 2 }.limit +| 1) :0]",
        },
        .{ slc(data_id, zero_lit, end_id, zero_lit).*, "data[0..end :0]" },
    };
    for (cases) |case| try expectConstructedExpression(testing.allocator, case[0], case[1]);
}

test "postfix access precedence, chaining, grouping, and type composition preserve ASTs" {
    const allocator = testing.allocator;
    const sum = comptime bin(.add, left_id, right_id);
    const get_slice = comptime ref(.{
        .call = .{ .callee = ident("getSlice"), .arguments = &.{val_id.*} },
    });
    const try_opt = comptime ref(.{ .@"try" = ref(.{ .call = .{ .callee = ident("getOpt") } }) });
    const opts_init = comptime ref(.{ .struct_init = .{ .type_expression = ident("Options") } });
    const err_item = comptime ref(.{
        .error_union_type = .{ .error_set = ident("ErrorSet"), .payload_type = ident("Item") },
    });

    for ([_]Expression{
        idx(base_id, zero_lit).*,
        slc(base_id, start_id, end_id, null).*,
        deref(ptr_id).*,
        unwrap(maybe_id).*,
    }) |sample| {
        try testing.expectEqual(Expression.Precedence.suffix, sample.precedence());
    }

    const off_plus_one = comptime bin(.add, ident("offset"), one_lit);
    const cases = [_]struct { Expression, []const u8 }{
        // Flat suffix chaining.
        .{ idx(idx(ident("trace"), ident("row")), ident("col")).*, "trace[row][col]" },
        .{ idx(ident("current"), off_plus_one).*, "current[offset + 1]" },
        .{
            unwrap(deref(field(idx(get_slice, off_plus_one), "field"))).*,
            "getSlice(value)[offset + 1].field.*.?",
        },
        .{ idx(deref(ptr_id), zero_lit).*, "ptr.*[0]" },
        .{ slc(deref(ptr_id), start_id, end_id, null).*, "ptr.*[start..end]" },
        .{ deref(unwrap(maybe_id)).*, "maybe.?.*" },
        .{ idx(field(unwrap(maybe_id), "field"), zero_lit).*, "maybe.?.field[0]" },
        // Grouping bases weaker than `.suffix`.
        .{ idx(sum, index_id).*, "(left + right)[index]" },
        .{ slc(sum, start_id, end_id, null).*, "(left + right)[start..end]" },
        .{ deref(sum).*, "(left + right).*" },
        .{ unwrap(sum).*, "(left + right).?" },
        .{ deref(unr(.address_of, val_id)).*, "(&value).*" },
        .{ idx(unr(.negation, val_id), zero_lit).*, "(-value)[0]" },
        .{ unwrap(try_opt).*, "(try getOpt()).?" },
        .{ idx(opts_init, zero_lit).*, "(Options{})[0]" },
        .{ deref(opts_init).*, "(Options{}).*" },
        .{ deref(ref(.{ .optional_type = ident("Item") })).*, "(?Item).*" },
        .{ unwrap(err_item).*, "(ErrorSet!Item).?" },
        // Composition inside unary, binary, slice bounds, and type expressions.
        .{ unr(.negation, idx(base_id, index_id)).*, "-items[index]" },
        .{ unr(.address_of, idx(base_id, index_id)).*, "&items[index]" },
        .{ unr(.bool_not, idx(ident("flags"), index_id)).*, "!flags[index]" },
        .{ bin(.add, idx(base_id, zero_lit), idx(base_id, one_lit)).*, "items[0] + items[1]" },
        .{
            slc(ident("buffer"), off_plus_one, bin(.sub, ident("limit"), one_lit), null).*,
            "buffer[offset + 1 .. limit - 1]",
        },
        .{
            .{ .error_union_type = .{
                .error_set = idx(ident("errors"), zero_lit),
                .payload_type = ident("u32"),
            } },
            "errors[0]!u32",
        },
        .{ .{ .optional_type = idx(ident("types"), zero_lit) }, "?types[0]" },
        .{
            .{ .struct_init = .{ .type_expression = idx(ident("types"), zero_lit) } },
            "types[0]{}",
        },
        // Explicit `.grouped`.
        .{ idx(ref(.{ .grouped = base_id }), index_id).*, "(items)[index]" },
        .{ idx(base_id, ref(.{ .grouped = index_id })).*, "items[(index)]" },
    };
    for (cases) |case| try expectConstructedExpression(allocator, case[0], case[1]);

    // Suffix access inside `TypeExpr` slots emits without spurious parens.
    const alias_fn: zast.FunctionDeclaration = .{
        .parameters = &.{.{ .type_expression = idx(ident("types"), zero_lit).* }},
        .return_type = idx(ident("types"), one_lit).*,
    };
    var alias_owned = try emitNamedTree(
        allocator,
        zast.Declaration{ .value = Expression.fromType(&alias_fn) },
        "Alias",
    );
    defer alias_owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &alias_owned.tree,
        "pub const Alias = fn (types[0]) types[1];",
    );
}

test "lvalue assignments accept indexing, nested indexing, dereference, and unwrap targets" {
    const allocator = testing.allocator;
    const data_slice = comptime slc(data_id, zero_lit, two_lit, null);
    const statements = [_]Block.Statement{
        assign(idx(ident("constraints"), zero_lit), val_id),
        assign(idx(idx(ident("trace"), ident("row")), ident("col")), bin(.add, left_id, right_id)),
        assign(deref(ptr_id), val_id),
        assign(field(idx(base_id, index_id), "field"), val_id),
        assign(deref(unwrap(maybe_id)), val_id),
        assign(idx(field(unwrap(maybe_id), "field"), zero_lit), val_id),
        assign(idx(data_slice, zero_lit), val_id),
        assign(deref(data_slice), val_id),
    };
    var owned = try emitNamedTree(
        allocator,
        zast.FunctionDeclaration{ .body = .{ .statements = &statements } },
        "update",
    );
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(allocator, &owned.tree,
        \\pub fn update() void {
        \\    constraints[0] = value;
        \\    trace[row][col] = left + right;
        \\    ptr.* = value;
        \\    items[index].field = value;
        \\    maybe.?.* = value;
        \\    maybe.?.field[0] = value;
        \\    data[0..2][0] = value;
        \\    data[0..2].* = value;
        \\}
    );
}

test "generated smoke module compiles and executes reads, slices, and writes" {
    const smoke = generated_smoke;
    const sample = [_]u64{ 10, 20, 30, 40 };
    try testing.expectEqual(@as(u64, 30), smoke.readIndexed(&sample, 1));
    try testing.expectEqual(@as(u64, 40), smoke.callThenIndex(&sample, 2));

    var mutable = [_]u64{ 1, 2, 3 };
    smoke.writeIndexed(&mutable, 1, 99);
    try testing.expectEqualSlices(u64, &.{ 1, 99, 3 }, &mutable);

    var trace = [_][2]u64{ .{ 11, 12 }, .{ 21, 22 } };
    var out = [_]u64{0};
    smoke.copyNested(&trace, 1, 0, &out);
    try testing.expectEqual(@as(u64, 21), out[0]);

    try testing.expectEqualSlices(u64, &.{ 20, 30 }, smoke.sliceClosed(&sample, 1, 3));
    try testing.expectEqualSlices(u64, &.{ 30, 40 }, smoke.sliceOpen(&sample, 2));

    const text: [:0]const u8 = "hello\x00world";
    const closed_sent = smoke.sliceSentinelClosed(text, 0, 5);
    try testing.expectEqualStrings("hello", closed_sent);
    try testing.expectEqual(@as(u8, 0), closed_sent[closed_sent.len]);
    const open_sent = smoke.sliceSentinelOpen("hello", 2);
    try testing.expectEqualStrings("llo", open_sent);
    try testing.expectEqual(@as(u8, 0), open_sent[open_sent.len]);

    var slot: u64 = 7;
    try testing.expectEqual(@as(u64, 7), smoke.swapDeref(&slot, 42));
    try testing.expectEqual(@as(u64, 42), slot);

    try testing.expectEqual(@as(u64, 55), smoke.unwrapValue(55));
    smoke.writeOptionalPtr(&slot, 123);
    try testing.expectEqual(@as(u64, 123), slot);
}

fn accessAllocationScenario(backing_allocator: std.mem.Allocator) !void {
    var allocator_state = testing.FailingAllocator.init(
        backing_allocator,
        .{ .resize_fail_index = 0 },
    );
    const allocator = allocator_state.allocator();
    const rhs = comptime idx(
        slc(deref(unwrap(maybe_id)), bin(.add, start_id, one_lit), end_id, zero_lit),
        index_id,
    );
    const stmt = assign(idx(idx(ident("trace"), ident("row")), ident("col")), rhs);
    var owned = try emitNamedTree(
        allocator,
        zast.FunctionDeclaration{ .body = .{ .statements = &.{stmt} } },
        "apply",
    );
    defer owned.deinit(allocator);
    try helpers.expectConstructedAst(
        allocator,
        &owned.tree,
        "pub fn apply() void { trace[row][col] = maybe.?.*[start + 1 .. end :0][index]; }",
    );
}

test "nested access, slice, deref, unwrap, and assignment clean up every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, accessAllocationScenario, .{});
}
