//! Shared rendering and parser-differential oracle helpers for component tests (`test_*.zig`).
//!
//! ## Emission contract
//!
//! Built-in descriptors (`Declaration`, `Container`, `FunctionDeclaration`) and
//! custom root emitters providing `emit(allocator, context, name, visibility)`
//! are emitted via `AstContext.emitChecked` / `AstContext.emitRoot`, which
//! appends a complete named declaration and registers its node in the context.
//! Verification helpers independently parse expected and actual Zig source,
//! reject syntax errors, and compare normalized ASTs alongside formatted text.
//! Parsing checks **syntax only**, not semantics or types; compile generated
//! modules separately to verify runtime behavior.
//!
//! ## Ownership and errors
//!
//! Borrowed inputs remain valid until rendering returns. The allocator owns
//! temporary AST buffers, returned source text, and `ParsedAst` storage, and
//! temporary buffers are freed on both success and failure. Callers free
//! returned buffers and `ParsedAst` values with the same allocator.
//!
//! ## Example
//!
//! Place these statements inside a test block beside this file (`zig build test`):
//!
//! ```zig
//! const std = @import("std");
//! const zast = @import("zast");
//! const helpers = @import("helpers.zig");
//! const allocator = std.testing.allocator;
//! const answer: zast.Declaration = .{ .value = .{ .integer_literal = "42" } };
//! const rendered = try helpers.renderNamedDescription(allocator, answer, "answer", .public);
//! defer allocator.free(rendered);
//! try helpers.expectFormattedSource(allocator, "pub const answer=42;", rendered);
//! ```
//!
//! ### Expected output
//!
//! ```zig
//! pub const answer = 42;
//! ```

const std = @import("std");
const zast = @import("zast");
const ast_compare = @import("ast_compare.zig");
const Ast = std.zig.Ast;
const Token = std.zig.Token;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const AstContext = zast.AstContext;
const OwnedAst = AstContext.OwnedAst;
const Vis = zast.Declaration.Visibility;
const Target = zast.Validation.Target;
const ValOpts = zast.Validation.Options;
const Diag = zast.Diagnostics.Diagnostic;
const Code = zast.Diagnostics.Code;
const Expr = zast.Expression;

/// Independently parsed `std.zig.Ast` paired with its owned sentinel-terminated source buffer.
///
/// Reuses `zast.AstContext.OwnedAst`, forwarding its `tree` and `source` fields and its
/// `deinit(allocator)` and `renderAlloc(allocator)` methods. Checks syntax only.
pub const ParsedAst = OwnedAst;

/// Serialize a valid `.zig`-mode `std.zig.Ast` into a canonical structural S-expression.
///
/// Returns `error.UnsupportedNodeTag` for `.zon` or out-of-scope tags,
/// `error.DepthLimitExceeded` for cycles/deep nesting, or `error.InvalidNodeIndex`.
pub const writeCanonicalAst = ast_compare.writeCanonicalAst;

/// Compare two valid `.zig`-mode `std.zig.Ast` trees structurally using canonical forms.
///
/// Ignores offsets, comments, commas, qualifier order, and inline vs. out-of-line layouts;
/// returns `error.AstMismatch`, `error.UnsupportedNodeTag`, `error.DepthLimitExceeded`, or OOM.
pub const compareNormalizedAst = ast_compare.compareNormalizedAst;

/// Return `true` if any node in `tree` has `expected_tag`.
pub fn hasNodeTag(tree: *const Ast, expected_tag: Ast.Node.Tag) bool {
    return std.mem.findScalar(Ast.Node.Tag, tree.nodes.items(.tag), expected_tag) != null;
}

/// Return the initializer expression node of the first root variable declaration in `tree`.
pub fn rootInitNode(tree: *const Ast) Ast.Node.Index {
    return tree.fullVarDecl(tree.rootDecls()[0]).?.ast.init_node.unwrap().?;
}

/// Assert that `node`'s main token slice in `tree` equals `expected`.
pub fn expectIdent(tree: *const Ast, node: Ast.Node.Index, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, tree.tokenSlice(tree.nodeMainToken(node)));
}

/// Assert that an optional node is `.none` when `expected == null`, or matches `expected`.
pub fn expectOptIdent(tree: *const Ast, node: Ast.Node.OptionalIndex, expected: ?[]const u8) !void {
    if (expected) |name| {
        try expectIdent(tree, node.unwrap().?, name);
    } else try testing.expectEqual(Ast.Node.OptionalIndex.none, node);
}

/// Render a description as a public declaration named `Generated`.
///
/// Follows `renderNamedDescription`'s emission contract and ownership rules.
pub fn renderDescription(allocator: Allocator, description: anytype) ![]u8 {
    return renderNamedDescription(allocator, description, "Generated", .public);
}

/// Emit a root declaration with preflight validation disabled (`.validation = null`).
pub fn emitUncheckedDecl(
    alloc: Allocator,
    ctx: *AstContext,
    desc: anytype,
    name: []const u8,
    vis: Vis,
) !void {
    const item = .{ .descriptor = desc, .name = name, .visibility = vis };
    try ctx.emitRoot(alloc, .decl, item, .{ .validation = null });
}

fn emitOwned(alloc: Allocator, desc: anytype, name: []const u8, vis: Vis, checked: bool) !OwnedAst {
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    if (checked)
        try ctx.emitChecked(alloc, desc, name, vis)
    else
        try emitUncheckedDecl(alloc, &ctx, desc, name, vis);
    return ctx.finishOwned(alloc);
}

/// Emit an unchecked named declaration into a fresh context and return its `OwnedAst`.
pub fn emitUncheckedOwned(alloc: Allocator, desc: anytype, name: []const u8, vis: Vis) !OwnedAst {
    return emitOwned(alloc, desc, name, vis, false);
}

/// Emit a named declaration via `emitChecked` and finalize into an `OwnedAst`.
///
/// Uses `AstContext.init`, `emitChecked`, and `finishOwned`. Callers release the
/// returned `OwnedAst` with `deinit(allocator)`.
pub fn emitOwnedDeclaration(alloc: Allocator, desc: anytype, name: []const u8, vis: Vis) !OwnedAst {
    return emitOwned(alloc, desc, name, vis, true);
}

/// Emit named declarations into a fresh context, finalize its root, and render.
///
/// Accepts any built-in root descriptor (`Declaration`, `Container`, `FunctionDeclaration`)
/// or a custom emitter value/pointer with `emit(allocator, *zast.AstContext, name, visibility)`.
/// The name must already be valid Zig identifier spelling. Custom emitters may register
/// multiple root declarations.
///
/// ### Ownership and errors
///
/// Uses `AstContext.init`, `emitChecked`, and `finishOwned`. The returned source belongs
/// to the caller and must be freed with `allocator`. Allocation and emission errors
/// propagate; temporary AST buffers are cleaned up on both success and failure.
pub fn renderNamedDescription(alloc: Allocator, desc: anytype, name: []const u8, vis: Vis) ![]u8 {
    var owned = try emitOwnedDeclaration(alloc, desc, name, vis);
    defer owned.deinit(alloc);
    return owned.renderAlloc(alloc);
}

/// Finalize `context`, render its AST, assert non-empty output, and free temporary buffers.
pub fn finishAndRender(allocator: Allocator, context: *AstContext) !void {
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try testing.expect(rendered.len > 0);
}

/// Emit, render, assert non-empty output, and free a named declaration (for OOM sweeps).
pub fn renderAndFree(alloc: Allocator, desc: anytype, name: []const u8, vis: Vis) !void {
    const rendered = try renderNamedDescription(alloc, desc, name, vis);
    defer alloc.free(rendered);
    try testing.expect(rendered.len > 0);
}

/// Emit `description` as public declaration `Generated`, verifying token/AST and format parity.
pub fn expectRendered(description: anytype, expected_source: [:0]const u8) !void {
    try expectRenderedNamed(description, "Generated", .public, expected_source);
}

/// Emit `desc` as a named declaration with `alloc`, verifying raw token/AST parity and formatting.
pub fn expectRenderedAlloc(
    alloc: Allocator,
    desc: anytype,
    name: []const u8,
    vis: Vis,
    want: [:0]const u8,
) !void {
    var owned = try emitOwnedDeclaration(alloc, desc, name, vis);
    defer owned.deinit(alloc);
    try expectConstructedAst(alloc, &owned.tree, want);
}

/// Emit `desc` as a named declaration, verifying raw token/AST parity and formatting.
pub fn expectRenderedNamed(desc: anytype, name: []const u8, vis: Vis, want: [:0]const u8) !void {
    return expectRenderedAlloc(testing.allocator, desc, name, vis, want);
}

/// Emit `desc` as a named declaration, verifying AST parity, formatting, and clean AstGen lowering.
pub fn expectRenderedAstGen(
    alloc: Allocator,
    desc: anytype,
    name: []const u8,
    vis: Vis,
    want: [:0]const u8,
) !void {
    var owned = try emitOwnedDeclaration(alloc, desc, name, vis);
    defer owned.deinit(alloc);
    try expectConstructedAst(alloc, &owned.tree, want);
    try expectAstGenCleanTree(alloc, owned.tree);
}

/// Emit `desc` as a named declaration, asserting `expected_tag` on the root declaration or its
/// initializer node and verifying raw token/AST parity and formatting.
pub fn expectRenderedTag(
    desc: anytype,
    name: []const u8,
    vis: Vis,
    target: enum { root_decl, root_init },
    want_tag: Ast.Node.Tag,
    want: [:0]const u8,
) !void {
    const alloc = testing.allocator;
    var owned = try emitOwnedDeclaration(alloc, desc, name, vis);
    defer owned.deinit(alloc);
    const node = if (target == .root_decl) owned.tree.rootDecls()[0] else rootInitNode(&owned.tree);
    try testing.expectEqual(want_tag, owned.tree.nodeTag(node));
    try expectConstructedAst(alloc, &owned.tree, want);
}

/// Guard asserting a failing allocator (`fail_index = 0`) records zero allocation attempts.
pub const ZeroAlloc = struct {
    failing: testing.FailingAllocator,

    pub fn init(backing: Allocator) ZeroAlloc {
        return .{ .failing = testing.FailingAllocator.init(backing, .{ .fail_index = 0 }) };
    }
    pub fn allocator(self: *ZeroAlloc) Allocator {
        return self.failing.allocator();
    }
    pub fn expectNone(self: *const ZeroAlloc) !void {
        try testing.expectEqual(@as(usize, 0), self.failing.alloc_index);
    }
};

/// Copy `rendered` into a zero-terminated slice, parse as Zig, and reject syntax errors.
///
/// Returns `error.ParseFailed` on parser errors or OOM. Caller frees the returned `ParsedAst`.
pub fn parseActual(allocator: Allocator, rendered: []const u8) !ParsedAst {
    const sentinel = try allocator.dupeSentinel(u8, rendered, 0);
    errdefer allocator.free(sentinel);
    var parsed_tree = try Ast.parse(allocator, sentinel, .{ .mode = .zig });
    errdefer parsed_tree.deinit(allocator);
    if (parsed_tree.errors.len != 0) return error.ParseFailed;
    return .{ .tree = parsed_tree, .source = sentinel };
}

/// Parse expected and actual Zig, compare normalized ASTs, and assert formatted equality.
///
/// Canonicalizes `expected_source` (parse + render + re-parse) before comparison; returns
/// `error.ExpectedParseFailed`, `error.ParseFailed`, `compareNormalizedAst` errors, or test diff.
pub fn expectFormattedSource(alloc: Allocator, expected: [:0]const u8, rendered: []const u8) !void {
    const exp_rendered = exp_blk: {
        var exp_tree = try Ast.parse(alloc, expected, .{ .mode = .zig });
        defer exp_tree.deinit(alloc);
        if (exp_tree.errors.len != 0) return error.ExpectedParseFailed;
        break :exp_blk try exp_tree.renderAlloc(alloc);
    };
    defer alloc.free(exp_rendered);
    var canonical = parseActual(alloc, exp_rendered) catch |err|
        return if (err == error.ParseFailed) error.ExpectedParseFailed else err;
    defer canonical.deinit(alloc);
    var actual = try parseActual(alloc, rendered);
    defer actual.deinit(alloc);
    try compareNormalizedAst(alloc, &canonical.tree, &actual.tree);
    try testing.expectEqualStrings(exp_rendered, rendered);
}

/// Re-parse a constructed AST's raw source and check token tags, token starts, and structure.
///
/// Returns `error.ParseFailed`, `error.TokenTagMismatch`, `error.TokenStartMismatch`, or compare
/// errors.
pub fn verifyConstructedAst(allocator: Allocator, tree: *const Ast) !void {
    var raw = try Ast.parse(allocator, tree.source, .{ .mode = .zig });
    defer raw.deinit(allocator);
    if (raw.errors.len != 0) return error.ParseFailed;
    if (!std.mem.eql(Token.Tag, raw.tokens.items(.tag), tree.tokens.items(.tag)))
        return error.TokenTagMismatch;
    if (!std.mem.eql(Ast.ByteOffset, raw.tokens.items(.start), tree.tokens.items(.start)))
        return error.TokenStartMismatch;
    try compareNormalizedAst(allocator, &raw, tree);
}

/// Verify raw token/AST parity with `verifyConstructedAst` and format against `expected_source`.
pub fn expectConstructedAst(alloc: Allocator, tree: *const Ast, expected: [:0]const u8) !void {
    try verifyConstructedAst(alloc, tree);
    const rendered = try tree.renderAlloc(alloc);
    defer alloc.free(rendered);
    try expectFormattedSource(alloc, expected, rendered);
}

/// Parse two Zig snippets independently and compare their normalized AST structure.
///
/// Returns `error.ParseFailed` on syntax errors, `compareNormalizedAst` errors, or OOM.
pub fn compareNormalizedSource(alloc: Allocator, expected: []const u8, actual: []const u8) !void {
    var exp_ast = try parseActual(alloc, expected);
    defer exp_ast.deinit(alloc);
    var act_ast = try parseActual(alloc, actual);
    defer act_ast.deinit(alloc);
    try compareNormalizedAst(alloc, &exp_ast.tree, &act_ast.tree);
}

/// Assert that a parsed or constructed `tree` lowers through Zig `AstGen` without compile errors.
pub fn expectAstGenCleanTree(allocator: Allocator, tree: Ast) !void {
    var zir = try std.zig.AstGen.generate(allocator, tree);
    defer zir.deinit(allocator);
    try testing.expect(!zir.hasCompileErrors());
}

/// Assert that `source` parses cleanly and lowers through Zig `AstGen` without compile errors.
pub fn expectAstGenClean(allocator: Allocator, source: [:0]const u8) !void {
    var tree = try Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), tree.errors.len);
    try expectAstGenCleanTree(allocator, tree);
}

/// Sweep `scenario(allocator, args...)` across every allocation failure with resizing disabled.
pub fn checkAllocationFailures(comptime scenario: anytype, args: anytype) !void {
    const Runner = struct {
        fn run(backing: Allocator, forwarded: @TypeOf(args)) !void {
            var failing = testing.FailingAllocator.init(backing, .{ .resize_fail_index = 0 });
            try @call(.auto, scenario, .{failing.allocator()} ++ forwarded);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Runner.run, .{args});
}

/// Assert that `context` still holds only its reserved `.root` node with zero written
/// tokens, source bytes, extra-data words, or root declarations.
pub fn expectUntouchedContext(context: *const AstContext) !void {
    try testing.expectEqual(@as(usize, 1), context.nodes.len);
    try testing.expectEqual(@as(usize, 0), context.tokens.len);
    try testing.expectEqual(@as(usize, 0), context.source.items.len);
    try testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
    try testing.expectEqual(@as(usize, 0), context.declarations.items.len);
}

fn expectDiagnostic(maybe_diag: ?Diag, code: Code, path: []const u8) !void {
    const info = maybe_diag orelse return error.TestUnexpectedResult;
    try testing.expectEqual(code, info.code);
    try testing.expect(info.detail.len > 0);
    try testing.expectEqualStrings(path, info.path);
}

/// Assert that `ctx.emitRoot` rejects `item` with `opts`, `err`, diagnostic `code`, and `path`.
pub fn expectEmitRootRejected(
    ctx: *AstContext,
    comptime kind: AstContext.RootKind,
    item: anytype,
    opts: ?ValOpts,
    err: anyerror,
    code: Code,
    path: []const u8,
) !void {
    const alloc = testing.allocator;
    var diag: ?Diag = null;
    defer if (diag) |*entry| entry.deinit(alloc);
    try testing.expectError(err, ctx.emitRoot(alloc, kind, item, .{
        .validation = opts,
        .diagnostic = &diag,
    }));
    try expectDiagnostic(diag, code, path);
}

fn expectFreshRootRejected(
    comptime kind: AstContext.RootKind,
    item: anytype,
    opts: ?ValOpts,
    err: anyerror,
    diag_want: ?struct { Code, []const u8 },
) !void {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    if (diag_want) |want| {
        try expectEmitRootRejected(&ctx, kind, item, opts, err, want[0], want[1]);
    } else try testing.expectError(err, ctx.emitRoot(alloc, kind, item, .{ .validation = opts }));
    try testing.expectEqual(AstContext.LifecycleState.building, ctx.state);
    try expectUntouchedContext(&ctx);
}

/// Assert that checked `AstContext.emitRoot(.doc, ...)` rejects `doc`, leaving a fresh context
/// untouched and in `.building`.
pub fn expectDocRejected(doc: []const u8, err: anyerror, code: Code, path: []const u8) !void {
    return expectFreshRootRejected(.doc, doc, .{}, err, .{ code, path });
}

/// Assert that `AstContext.emitChild` rejects `item` on a fresh context without mutating buffers.
pub fn expectChildRejected(
    comptime kind: AstContext.ChildKind,
    item: anytype,
    err: anyerror,
) !void {
    const alloc = testing.allocator;
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try testing.expectError(err, ctx.emitChild(alloc, kind, item));
    try expectUntouchedContext(&ctx);
}

/// Assert that `Validation.validate` rejects `target` with `options`, `expected_error`,
/// diagnostic `expected_code`, a non-empty detail string, and formatted path `expected_path`.
pub fn expectValidationRejectedOpts(
    target: Target,
    opts: ValOpts,
    err: anyerror,
    code: Code,
    path: []const u8,
) !void {
    var diag: ?Diag = null;
    defer if (diag) |*item| item.deinit(testing.allocator);
    try testing.expectError(err, zast.Validation.validate(testing.allocator, target, opts, &diag));
    try expectDiagnostic(diag, code, path);
}

/// Assert that `Validation.validate` rejects `target` with default options, `expected_error`,
/// diagnostic `expected_code`, a non-empty detail string, and formatted path `expected_path`.
pub fn expectValidationRejected(target: Target, err: anyerror, code: Code, path: []const u8) !void {
    return expectValidationRejectedOpts(target, .{}, err, code, path);
}

/// Assert that checked `AstContext.emitRoot(.decl, ...)` rejects `description` with `options`,
/// `expected_error`, diagnostic `expected_code`, and `expected_path`, leaving the context
/// untouched and in `.building`.
pub fn expectCheckedRejectedNamed(
    desc: anytype,
    name: []const u8,
    opts: ValOpts,
    err: anyerror,
    code: Code,
    path: []const u8,
) !void {
    const item = .{ .descriptor = desc, .name = name, .visibility = Vis.public };
    return expectFreshRootRejected(.decl, item, opts, err, .{ code, path });
}

/// Assert that `AstContext.emitChecked` rejects `description` with `expected_error`,
/// leaving a fresh context untouched and still in `.building`.
pub fn expectCheckedRejected(desc: anytype, name: []const u8, err: anyerror) !void {
    const item = .{ .descriptor = desc, .name = name, .visibility = Vis.public };
    return expectFreshRootRejected(.decl, item, .{}, err, null);
}

/// Assert that both `Validation.validate` and `AstContext.emitChecked` reject `target`/`desc`.
pub fn expectRejectedBoth(
    target: Target,
    desc: anytype,
    name: []const u8,
    err: anyerror,
    code: Code,
    path: []const u8,
) !void {
    try expectValidationRejected(target, err, code, path);
    try expectCheckedRejected(desc, name, err);
}

/// Assert that `Validation.validate` and checked `emitRoot(.@"test", ...)` reject `test_decl`.
pub fn expectCheckedTestRejected(
    test_decl: zast.Declaration.Test,
    err: anyerror,
    code: Code,
    path: []const u8,
) !void {
    try expectValidationRejected(.{ .@"test" = &test_decl }, err, code, path);
    return expectFreshRootRejected(.@"test", test_decl, .{}, err, null);
}

/// Root emitter wrapping `emitChild(.type_expr, ...)` for an anonymous type descriptor.
pub fn AnonTypeEmitter(comptime Descriptor: type) type {
    return struct {
        declaration: *const Descriptor,

        pub fn emit(
            desc: @This(),
            alloc: Allocator,
            ctx: *AstContext,
            name: []const u8,
            vis: Vis,
        ) !void {
            const out = ctx.emitter(alloc);
            if (vis == .public) try out.syntax(.keyword_pub);
            const decl_tok = try out.token(.keyword_const, null);
            _ = try out.token(.identifier, name);
            try out.syntax(.equal);
            const type_node = try ctx.emitChild(alloc, .type_expr, desc.declaration);
            try testing.expectEqual(@as(usize, 0), ctx.declarations.items.len);
            try out.syntax(.semicolon);
            const decl_node = try out.addNode(.simple_var_decl, decl_tok, .{
                .opt_node_and_opt_node = .{ .none, type_node.toOptional() },
            });
            try out.addDeclaration(decl_node);
        }
    };
}

/// Emit `expr` as `pub const Generated = <expr>;` and compare against `want_expr`.
pub fn expectExpr(alloc: Allocator, expr: Expr, want_expr: []const u8) !void {
    const src = try std.fmt.allocPrintSentinel(alloc, "pub const Generated = {s};", .{
        want_expr,
    }, 0);
    defer alloc.free(src);
    errdefer std.debug.print("Expression case ({s}): {s}\n", .{ @tagName(expr), src });
    try expectRenderedAlloc(alloc, zast.Declaration{ .value = expr }, "Generated", .public, src);
}

/// Verify a list of `{ expr, expected_rhs }` pairs via `expectExpr`.
pub fn expectExprCases(allocator: Allocator, cases: []const struct { Expr, []const u8 }) !void {
    for (cases) |case| try expectExpr(allocator, case[0], case[1]);
}

const ReflectedErrSet = error{ Invalid, Missing };
const LargeReflectedErrSet =
    error{ Err00, Err01, Err02, Err03, Err04, Err05, Err06, Err07, Err08 } ||
    error{ Err09, Err10, Err11, Err12, Err13, Err14, Err15, Err16, Err17 } ||
    error{ Err18, Err19, Err20, Err21, Err22, Err23, Err24, Err25, Err26 } ||
    error{ Err27, Err28, Err29, Err30, Err31, Err32, Err33, Err34, Err35 };

/// Shared Zig type-reflection parity table (`{ type, expected_type_source }`) for
/// `Expression.typeOf` and `Builder.typeOf`.
pub const type_of_cases = .{
    .{ void, "void" },                                 .{ bool, "bool" },
    .{ u8, "u8" },                                     .{ usize, "usize" },
    .{ f64, "f64" },                                   .{ noreturn, "noreturn" },
    .{ type, "type" },                                 .{ anyopaque, "anyopaque" },
    .{ *anyopaque, "*anyopaque" },                     .{ *const anyopaque, "*const anyopaque" },
    .{ ?u64, "?u64" },                                 .{ []const u8, "[]const u8" },
    .{ [:0]const u8, "[:0]const u8" },                 .{ [*:0]const u8, "[*:0]const u8" },
    .{ [*c]const u8, "[*c]const u8" },                 .{ *const [3]u64, "*const [3]u64" },
    .{ [4:0]u8, "[4:0]u8" },                           .{ [2:-1]i8, "[2:-1]i8" },
    .{ [2:true]bool, "[2:true]bool" },                 .{ [2:null]?*u8, "[2:null]?*u8" },
    .{ []const []const ?u32, "[]const []const ?u32" },
    .{
        *allowzero align(8) volatile u32,
        "*allowzero align(8) volatile u32",
    },
    .{ anyerror!u32, "anyerror!u32" },
    .{
        ReflectedErrSet![:0]const u8,
        "error{ Invalid, Missing }![:0]const u8",
    },
    .{
        LargeReflectedErrSet,
        "error{ Err00, Err01, Err02, Err03, Err04, Err05, Err06, Err07, " ++
            "Err08, Err09, Err10, Err11, Err12, Err13, Err14, Err15, Err16, Err17, Err18, " ++
            "Err19, Err20, Err21, Err22, Err23, Err24, Err25, Err26, Err27, Err28, Err29, " ++
            "Err30, Err31, Err32, Err33, Err34, Err35 }",
    },
    .{ error{type}, "error{ @\"type\" }" },            .{ error{@"while"}, "error{ @\"while\" }" },
    .{ error{_}, "error{ @\"_\" }" },                  .{ error{@"a-b"}, "error{ @\"a-b\" }" },
    .{
        *const fn (noalias *u32, ...) callconv(.c) void,
        "*const fn (noalias *u32, ...) callconv(.c) void",
    },
    .{
        *const fn (u32) callconv(.@"inline") u32,
        "*const fn (u32) callconv(.@\"inline\") u32",
    },
};
