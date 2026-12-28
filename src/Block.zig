//! An ordered, borrowed statement list enclosed in `{ ... }`.
//!
//! Used for function bodies and nested scopes; `Container` handles type members.
//! No allocator is stored and no deinit is needed on the description itself.
//! The supported statements are the 10 `Block.Statement` variants defined below,
//! covering expressions (including `return`, `break`, `continue`, nested blocks,
//! and `[label:] switch`), local declarations, plain and compound assignments,
//! control-flow statements (`if`, `[label:] [inline] for`, `[label:] [inline] while`),
//! `comptime`, `defer`, `errdefer`, and inline `//` block `.comment` lines.
//!
//! ## Ownership and errors
//!
//! Descriptions borrow their strings and child descriptions until emission ends.
//! Emission copies spellings into an `AstContext` and allocates its nodes with the
//! supplied allocator. No description here needs its own `deinit`.
//!
//! Allocating emitters may leave partial syntax on failure; discard that output.
//! Spellings and semantic validity remain the caller's responsibility.
//!
//! ## Usage
//!
//! Import this struct with `const Block = @import("zast").Block;`.
//! Examples assume `AstContext = @import("zast").AstContext`,
//! `Expression = @import("zast").Expression`, an `allocator`, and a context
//! initialized with `AstContext.init(allocator)`.
//! `AstContext` contains a complete example of finalizing and rendering it.
//!
//! ## Example
//!
//! ```zig
//! const answer_val: Expression = .{ .integer_literal = "42" };
//! const answer_ident: Expression = .{ .identifier = "answer" };
//! const statements = [_]Block.Statement{
//!     .{ .declaration = .{ .name = "answer", .value = &answer_val } },
//!     .{ .expression = .{ .@"return" = &answer_ident } },
//! };
//! const body: Block = .{ .statements = &statements };
//! const body_node = try context.emitChild(allocator, .node, body);
//! // Attach body_node to a function declaration.
//! ```
//!
//! ## Expected output
//!
//! Formatted function body:
//!
//! ```zig
//! {
//!     const answer = 42;
//!     return answer;
//! }
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const AstContext = @import("AstContext.zig");
const ChildNodes = @import("ChildNodes.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const descriptor_check = @import("descriptor_check.zig");
const expr_mod = @import("Expression.zig");
const Expression = expr_mod.Expression;
const EmitError = errors.EmitError;
const Emitter = AstContext.Emitter;
const NodeIndex = std.zig.Ast.Node.Index;
const NodeTag = std.zig.Ast.Node.Tag;
const TokenTag = std.zig.Token.Tag;

/// Compound assignment operator (`+=`, `-%=`, `|=`, etc.) for `Assignment`.
///
/// Variant names match `Expression.BinaryOperator` and map to
/// `std.zig.Ast.Node.Tag.assign_<name>` one-to-one.
pub const CompoundAssignOperator = enum {
    /// `target += value`.
    add,
    /// `target -= value`.
    sub,
    /// `target *= value`.
    mul,
    /// `target /= value`.
    div,
    /// `target %= value`.
    mod,
    /// `target +%= value` (wrapping addition).
    add_wrap,
    /// `target -%= value` (wrapping subtraction).
    sub_wrap,
    /// `target *%= value` (wrapping multiplication).
    mul_wrap,
    /// `target +|= value` (saturating addition).
    add_sat,
    /// `target -|= value` (saturating subtraction).
    sub_sat,
    /// `target *|= value` (saturating multiplication).
    mul_sat,
    /// `target &= value`.
    bit_and,
    /// `target |= value`.
    bit_or,
    /// `target ^= value`.
    bit_xor,
    /// `target <<= value`.
    shl,
    /// `target <<|= value` (saturating shift left).
    shl_sat,
    /// `target >>= value`.
    shr,

    fn tags(operator: CompoundAssignOperator) struct { TokenTag, NodeTag } {
        return switch (operator) {
            inline else => |tag| comptime tags_blk: {
                const bin_op = @field(Expression.BinaryOperator, @tagName(tag));
                const tok_name = @tagName(expr_mod.binary_meta[@backingInt(bin_op)][0]) ++ "_equal";
                break :tags_blk .{
                    @field(TokenTag, tok_name),
                    @field(NodeTag, "assign_" ++ @tagName(tag)),
                };
            },
        };
    }
};

/// `target = value` or `target op= value`, shared by `Block.Statement.assignment`
/// and `ControlFlow.ContinueExpression`.
///
/// Zig checks that `target` is writable, or `_` to discard a plain assignment.
/// Destructuring assignments are not represented here.
pub const Assignment = struct {
    /// Optional compound operator (`+=`, `+%=`, etc.); `null` emits plain `=`.
    operator: ?CompoundAssignOperator = null,
    /// Writable expression, such as a local variable, field access, array
    /// index, pointer dereference, or unwrapped optional. Lower-precedence
    /// expressions (such as value `if`) and block/switch-leading targets are
    /// grouped automatically so `=` cannot reparse into the target.
    target: Expression,
    /// New value, which can include a call, `try`, or value `if` expression.
    value: Expression,

    /// Emit `target = value` or `target op= value` without a trailing `;` and return its node.
    ///
    /// ### Errors
    ///
    /// Uses the supplied allocator; allocation, context, and child validation
    /// errors propagate and may leave partial output.
    pub fn emit(self: Assignment, out: Emitter) EmitError!NodeIndex {
        const group = self.target.precedence().below(.bool_or) or
            expr_mod.startsWithBlockOrSwitch(self.target);
        const target = try expr_mod.emitGroupedIf(self.target, out, group);
        const tok_tag, const node_tag = if (self.operator) |compound| compound.tags() else .{
            TokenTag.equal, NodeTag.assign,
        };
        const op_tok = try out.token(tok_tag, null);
        const val = try expr_mod.emit(self.value, out);
        return out.addNode(node_tag, op_tok, .{ .node_and_node = .{ target, val } });
    }
};

/// Optional target label and payload expression for `Expression.@"break"` and
/// `Expression.@"continue"`.
pub const Jump = struct {
    /// Optional target block, loop, or switch label without leading `:`.
    label: ?[]const u8 = null,
    /// Optional break value or labeled-switch continue target expression.
    value: ?Expression = null,
};

/// Grammar context controlling semicolon termination for `Statement.emit`.
///
/// - `block_statement`: block bodies and `else` branches (`expectStatement`).
/// - `single_branch`: `defer`, `errdefer`, `comptime`, and unbraced `if`/`for`/`while`
///   bodies without `else` (only `.block` omits `;`; other expressions end with `;`).
/// - `unterminated`: unbraced `then`/loop bodies before `else` and `switch` prongs.
pub const StatementMode = enum { block_statement, single_branch, unterminated };

/// A borrowed statement description for a `Block`, not a container field.
///
/// Models Zig's 9 true statement forms (expressions, local declarations,
/// assignments, `if`, `for`, `while`, `comptime`, `defer`, and `errdefer`) plus
/// inline `//` block `.comment` entries (which emit source comments inside `{ ... }`
/// without allocating an AST node). Value-producing forms that Zig parses as
/// expressions (`return`, `break`, `continue`, nested `block`, and `[label:] switch`)
/// live on `Expression` and attach here through `.expression`.
///
/// Expressions (except block/switch-ending ones at block level), declarations,
/// and assignments end with `;`; nested `.block` and `.@"switch"` expressions
/// end with `}` without `;` in `.block_statement` mode; control-flow statements
/// (`if`, `for`, `while`) inherit termination from their final branch.
/// Child descriptions must remain valid until emission finishes and be acyclic.
pub const Statement = union(enum) {
    /// An expression used as a statement (including `return`, `break`, `continue`,
    /// nested `{ ... }` blocks, and `[label:] switch`); Zig checks whether its
    /// result may be ignored.
    expression: Expression,
    /// A compact local `const`/`var` binding (`Declaration.Local`), omitting global-only
    /// qualifiers at compile time.
    declaration: Declaration.Local,
    /// `target = value;` or `target op= value;`. Assignment is a statement, not a value expression.
    ///
    /// Zig checks that `target` is writable, or `_` to discard a plain assignment.
    /// Set `Assignment.operator` for compound assignments (`+=`, `+%=`, `|=`, etc.);
    /// destructuring assignments are not represented here.
    ///
    /// Example: `.{ .assignment = .{ .target = .{ .identifier = "count" },
    /// .value = .{ .integer_literal = "42" } } }` emits `count = 42;`.
    assignment: Assignment,
    /// Borrowed statement conditional `if (cond) [|val|] then_body [else [|err|] else_body]`.
    @"if": *const ControlFlow.If,
    /// Borrowed loop `[label:] [inline] for (inputs...) |captures...| body [else else_body]`.
    @"for": *const ControlFlow.For,
    /// Borrowed loop `[label:] [inline] while (cond) [|val|] [: (cont)] body [else [|err|] else_body]`.
    @"while": *const ControlFlow.While,
    /// Compile-time statement `comptime { ... }` or `comptime expr;`.
    @"comptime": ControlFlow.Body,
    /// Scope-exit cleanup `defer { ... }` or `defer expr;` (block-level only).
    @"defer": ControlFlow.Body,
    /// Error-path cleanup `errdefer { ... }` or `errdefer expr;` (block-level only).
    @"errdefer": ControlFlow.Body,
    /// Inline `//` line comment emitted directly into `AstContext.source` inside a `{ ... }`
    /// block (emits no AST node; disallowed as a standalone non-block branch statement).
    comment: []const u8,

    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(Statement) <= 96);
    }

    /// Local constant binding `const name = value.*;`.
    pub fn let(name: []const u8, value: *const Expression) Statement {
        return .{ .declaration = .{ .name = name, .value = value } };
    }

    /// Plain assignment statement `target = value;`.
    pub fn assign(target: Expression, value: Expression) Statement {
        return .{ .assignment = .{ .target = target, .value = value } };
    }

    /// Return statement `return;` or `return value.*;`.
    pub fn ret(value: ?*const Expression) Statement {
        return .{ .expression = .{ .@"return" = value } };
    }

    /// Emit this statement for `mode` and return its node index.
    ///
    /// Pass `.block_statement` for block bodies and `else` branches, `.single_branch`
    /// for `defer`/`errdefer`/`comptime` and unbraced single branches, or `.unterminated`
    /// before `else` and inside `switch` prongs. Performs no name resolution,
    /// return-type checks, or reachability checks.
    ///
    /// ### Errors
    ///
    /// Rejects statement kinds disallowed outside `.block_statement` with
    /// `error.InvalidBranchStatement` before writing syntax. Allocation, context,
    /// and child validation errors propagate and may leave partial output.
    pub fn emit(statement: Statement, out: Emitter, mode: StatementMode) EmitError!NodeIndex {
        if (mode != .block_statement)
            try descriptor_check.branchStatement(.{ .statement = &statement }, false);
        const node = switch (statement) {
            .declaration => |local| return local.emit(out),
            inline .@"if", .@"for", .@"while" => |control| return ControlFlow.emit(control.*, out),
            inline .@"comptime", .@"defer", .@"errdefer" => |body, kind| {
                try descriptor_check.branchStatement(body, false);
                const tok = try out.token(@field(TokenTag, "keyword_" ++ @tagName(kind)), null);
                const inner = try ControlFlow.emitBody(body, out, .single_branch);
                return out.addNode(@field(NodeTag, @tagName(kind)), tok, .{ .node = inner });
            },
            .expression => |expr| expr_blk: {
                const grouped = expr_mod.needsStatementGrouping(expr);
                const inner = try expr_mod.emitGroupedIf(expr, out, grouped);
                if (!grouped and ((mode == .block_statement and expr_mod.endsWithBlock(expr)) or
                    (mode == .single_branch and expr == .block))) return inner;
                break :expr_blk inner;
            },
            .assignment => |payload| try payload.emit(out),
            .comment => return error.InvalidBranchStatement,
        };
        if (mode != .unterminated) try out.syntax(.semicolon);
        return node;
    }
};

/// Optional block label (`label: { ... }`) without trailing `:`.
label: ?[]const u8 = null,
/// Borrowed statements in source order, including nested child descriptions.
statements: []const Statement = &.{},

/// Emit optional `label:`, braces, and statements, returning a block node without registration.
///
/// Prefer `AstContext.emitChild` with `.node`. The caller supplies the function
/// prototype, enclosing statement list, or expression slot and attaches this node
/// there. A block is not a container member or root declaration.
///
/// Zero through two statements use inline node slots; longer blocks reserve
/// a contiguous `extra_data` range before children can grow that buffer.
/// Inline `.comment` entries write raw `//` lines into `AstContext.source`
/// without allocating AST child slots (line-text validation runs in `Validation`,
/// `AstContext.emitChecked`, `Builder.stmtComment`, and `BlockBuilder.comment`).
/// The last emitted statement determines the AST's trailing-semicolon variant.
///
/// ### Errors
///
/// Allocation and child type errors propagate and may leave partial output.
pub fn emit(body: @This(), out: Emitter) EmitError!NodeIndex {
    var stmt_count: usize = 0;
    for (body.statements) |stmt| stmt_count += @intFromBool(stmt != .comment);
    var children = try ChildNodes.init(out, stmt_count, 2);
    _ = try out.optLabel(body.label);
    const open = try out.token(.l_brace, null);
    for (body.statements) |stmt| switch (stmt) {
        .comment => |text| try out.comment(text),
        else => children.appendAssumeCapacity(out, try stmt.emit(out, .block_statement)),
    };
    const semi = out.lastTokenTag() == .semicolon;
    try out.syntax(.r_brace);
    const two: NodeTag = if (semi) .block_two_semicolon else .block_two;
    const multi: NodeTag = if (semi) .block_semicolon else .block;
    return children.finish(out, open, two, multi, .direct);
}
