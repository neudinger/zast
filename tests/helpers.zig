//! Shared rendering and parser-differential oracle helpers for component tests (`test_*.zig`).
//!
//! ## Emission contract
//!
//! Built-in descriptors (`Declaration`, `Container`, `FunctionDeclaration`) and
//! custom root emitters providing `emit(allocator, context, name, visibility)`
//! are emitted via `AstContext.emitChecked` / `AstContext.emitDecl`, which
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

/// Independently parsed `std.zig.Ast` paired with its owned sentinel-terminated source buffer.
///
/// Reuses `zast.AstContext.OwnedAst`, forwarding its `tree` and `source` fields and its
/// `deinit(allocator)` and `renderAlloc(allocator)` methods. Checks syntax only.
pub const ParsedAst = zast.AstContext.OwnedAst;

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

/// Render a description as a public declaration named `Generated`.
///
/// Follows `renderNamedDescription`'s emission contract and ownership rules.
pub fn renderDescription(allocator: std.mem.Allocator, description: anytype) ![]u8 {
    return renderNamedDescription(allocator, description, "Generated", .public);
}

/// Emit a named declaration via `emitChecked` and finalize into an `OwnedAst`.
///
/// Uses `AstContext.init`, `emitChecked`, and `finishOwned`. Callers release the
/// returned `OwnedAst` with `deinit(allocator)`.
pub fn emitOwnedDeclaration(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
    visibility: zast.Declaration.Visibility,
) !zast.AstContext.OwnedAst {
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, description, name, visibility);
    return context.finishOwned(allocator);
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
pub fn renderNamedDescription(
    allocator: std.mem.Allocator,
    description: anytype,
    name: []const u8,
    visibility: zast.Declaration.Visibility,
) ![]u8 {
    var owned = try emitOwnedDeclaration(allocator, description, name, visibility);
    defer owned.deinit(allocator);
    return owned.renderAlloc(allocator);
}

/// Copy `rendered` into a zero-terminated slice, parse as Zig, and reject syntax errors.
///
/// Returns `error.ParseFailed` on parser errors or OOM. Caller frees the returned `ParsedAst`.
pub fn parseActual(allocator: std.mem.Allocator, rendered: []const u8) !ParsedAst {
    const sentinel_source = try allocator.dupeSentinel(u8, rendered, 0);
    errdefer allocator.free(sentinel_source);
    var parsed_tree = try Ast.parse(allocator, sentinel_source, .{ .mode = .zig });
    errdefer parsed_tree.deinit(allocator);
    if (parsed_tree.errors.len != 0) return error.ParseFailed;
    return .{ .tree = parsed_tree, .source = sentinel_source };
}

/// Parse expected and actual Zig, compare normalized ASTs, and assert formatted equality.
///
/// Canonicalizes `expected_source` (parse + render + re-parse) before comparison; returns
/// `error.ExpectedParseFailed`, `error.ParseFailed`, `compareNormalizedAst` errors, or test diff.
pub fn expectFormattedSource(
    allocator: std.mem.Allocator,
    expected_source: [:0]const u8,
    rendered: []const u8,
) !void {
    const expected_rendered = expected_blk: {
        var expected_tree = try Ast.parse(allocator, expected_source, .{ .mode = .zig });
        defer expected_tree.deinit(allocator);
        if (expected_tree.errors.len != 0) return error.ExpectedParseFailed;
        break :expected_blk try expected_tree.renderAlloc(allocator);
    };
    defer allocator.free(expected_rendered);

    var canonical_expected = parseActual(allocator, expected_rendered) catch |failure| {
        return if (failure == error.ParseFailed) error.ExpectedParseFailed else failure;
    };
    defer canonical_expected.deinit(allocator);

    var actual_parsed = try parseActual(allocator, rendered);
    defer actual_parsed.deinit(allocator);

    try compareNormalizedAst(allocator, &canonical_expected.tree, &actual_parsed.tree);
    try std.testing.expectEqualStrings(expected_rendered, rendered);
}

/// Re-parse a constructed AST's raw source and check token tags, token starts, and structure.
///
/// Returns `error.ParseFailed`, `error.TokenTagMismatch`, `error.TokenStartMismatch`, or compare
/// errors.
pub fn verifyConstructedAst(allocator: std.mem.Allocator, constructed_tree: *const Ast) !void {
    var parsed_raw = try Ast.parse(allocator, constructed_tree.source, .{ .mode = .zig });
    defer parsed_raw.deinit(allocator);
    if (parsed_raw.errors.len != 0) return error.ParseFailed;

    const raw_tags = parsed_raw.tokens.items(.tag);
    if (!std.mem.eql(Token.Tag, raw_tags, constructed_tree.tokens.items(.tag))) {
        return error.TokenTagMismatch;
    }
    const raw_starts = parsed_raw.tokens.items(.start);
    if (!std.mem.eql(Ast.ByteOffset, raw_starts, constructed_tree.tokens.items(.start))) {
        return error.TokenStartMismatch;
    }
    try compareNormalizedAst(allocator, &parsed_raw, constructed_tree);
}

/// Verify raw token/AST parity with `verifyConstructedAst` and format against `expected_source`.
pub fn expectConstructedAst(
    allocator: std.mem.Allocator,
    constructed_tree: *const Ast,
    expected_source: [:0]const u8,
) !void {
    try verifyConstructedAst(allocator, constructed_tree);
    const rendered = try constructed_tree.renderAlloc(allocator);
    defer allocator.free(rendered);
    try expectFormattedSource(allocator, expected_source, rendered);
}

/// Parse two Zig snippets independently and compare their normalized AST structure.
///
/// Returns `error.ParseFailed` on syntax errors, `compareNormalizedAst` errors, or OOM.
pub fn compareNormalizedSource(
    allocator: std.mem.Allocator,
    expected_source: []const u8,
    actual_source: []const u8,
) !void {
    var expected_parsed = try parseActual(allocator, expected_source);
    defer expected_parsed.deinit(allocator);

    var actual_parsed = try parseActual(allocator, actual_source);
    defer actual_parsed.deinit(allocator);

    try compareNormalizedAst(allocator, &expected_parsed.tree, &actual_parsed.tree);
}

/// Assert that `context` still holds only its reserved `.root` node with zero written
/// tokens, source bytes, extra-data words, or root declarations.
pub fn expectUntouchedContext(context: *const zast.AstContext) !void {
    try std.testing.expectEqual(@as(usize, 1), context.nodes.len);
    try std.testing.expectEqual(@as(usize, 0), context.tokens.len);
    try std.testing.expectEqual(@as(usize, 0), context.source.items.len);
    try std.testing.expectEqual(@as(usize, 0), context.extra_data.items.len);
    try std.testing.expectEqual(@as(usize, 0), context.declarations.items.len);
}

/// Assert that `Validation.validate` rejects `target` with `expected_error`, diagnostic
/// `expected_code`, a non-empty detail string, and formatted path `expected_path`.
pub fn expectValidationRejected(
    target: anytype,
    expected_error: anyerror,
    expected_code: zast.Diagnostics.Code,
    expected_path: []const u8,
) !void {
    const allocator = std.testing.allocator;
    var diag: ?zast.Diagnostics.Diagnostic = null;
    defer if (diag) |*item| item.deinit(allocator);
    try std.testing.expectError(
        expected_error,
        zast.Validation.validate(allocator, target, .{}, &diag),
    );
    const info = diag orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected_code, info.code);
    try std.testing.expect(info.detail.len > 0);
    try std.testing.expectEqualStrings(expected_path, info.path);
}

/// Assert that `AstContext.emitChecked` rejects `description` with `expected_error`,
/// leaving a fresh context untouched and still in `.building`.
pub fn expectCheckedRejected(
    description: anytype,
    name: []const u8,
    expected_error: anyerror,
) !void {
    const allocator = std.testing.allocator;
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    try std.testing.expectError(
        expected_error,
        context.emitChecked(allocator, description, name, .public),
    );
    try std.testing.expectEqual(zast.AstContext.LifecycleState.building, context.state);
    try expectUntouchedContext(&context);
}

/// Independently parsed expected declaration for one generated `Expression`.
pub const ExpressionCase = struct {
    /// Borrowed expression and children, valid until `expect` returns.
    expression: zast.Expression,
    /// Expected public declaration named `Generated`; printed on failure.
    source: [:0]const u8,

    /// Render and compare one case, releasing all temporary allocations.
    pub fn expect(case: ExpressionCase, allocator: std.mem.Allocator) !void {
        errdefer std.debug.print(
            "Expression case ({s}): {s}\n",
            .{ @tagName(case.expression), case.source },
        );
        const rendered = try renderDescription(
            allocator,
            zast.Declaration{ .value = case.expression },
        );
        defer allocator.free(rendered);
        try expectFormattedSource(allocator, case.source, rendered);
    }
};
