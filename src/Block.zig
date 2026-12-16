//! An ordered, borrowed statement list enclosed in `{ ... }`.
//!
//! Used for function bodies and nested scopes; `Container` handles type members.
//! No allocator is stored and no deinit is needed on the description itself.
//! The supported statements are the `Block.Statement` variants defined below,
//! including control-flow statements (`if`, `for`, `inline for`, `while`,
//! `inline while`, `break`, and `continue`).
//! Labels, `switch`, `defer`, and `errdefer` are not represented by this API.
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
//! Examples assume `AstContext = @import("zast").AstContext`, an `allocator`, and
//! `var context: AstContext = .{};` with node zero reserved as `.root`.
//! `AstContext` contains a complete example of finalizing and rendering it.
//!
//! ## Example
//!
//! ```zig
//! const statements = [_]Block.Statement{
//!     .{ .declaration = .{
//!         .name = "answer",
//!         .declaration = .{ .value = .{ .integer_literal = "42" } },
//!     } },
//!     .{ .return_value = .{ .identifier = "answer" } },
//! };
//! const body: Block = .{ .statements = &statements };
//! const body_node = try body.emit(allocator, &context);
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
const AstContext = @import("AstContext.zig");
const ChildNodes = @import("ChildNodes.zig");
const ControlFlow = @import("ControlFlow.zig");
const Declaration = @import("Declaration.zig");
const expression_module = @import("Expression.zig");
const Expression = expression_module.Expression;
/// Standard AST node and token definitions used by this emitter.
const Ast = std.zig.Ast;
/// This file is the component struct; descriptions own no allocations.
const Self = @This();

/// `target = value`, shared by `Block.Statement.assignment` and
/// `ControlFlow.ContinueExpression`.
///
/// Zig checks that `target` is writable, or `_` to discard the value.
/// Compound and destructuring assignments are not represented here.
pub const Assignment = struct {
    /// Writable expression, such as a local variable, field access, array
    /// index, pointer dereference, or unwrapped optional. Lower-precedence
    /// expressions (such as value `if`) are grouped automatically so `=`
    /// cannot reparse into a branch of the target.
    target: Expression,
    /// New value, which can include a call, `try`, or value `if` expression.
    value: Expression,

    /// Emit `target = value` without a trailing `;` and return its `.assign` node.
    ///
    /// ### Errors
    ///
    /// Uses the supplied allocator; allocation, context, and child validation
    /// errors propagate and may leave partial output.
    pub fn emit(
        assignment: Assignment,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.Index {
        const target_node = try expression_module.emitAtPrecedence(
            assignment.target,
            allocator,
            context,
            .bool_or,
        );
        const equal_token = try context.token(allocator, .equal, null);
        const value_node = try assignment.value.emit(allocator, context);
        return context.addNode(allocator, .assign, equal_token, .{
            .node_and_node = .{ target_node, value_node },
        });
    }
};

/// Result of emitting one statement, reporting whether its final token is `;`.
///
/// Used by `Block.emit` and `ControlFlow` to select `.block*_semicolon` tags
/// accurately without double-emitting or omitting semicolons.
pub const StatementEmitResult = struct {
    /// Index of the emitted statement node in the target `AstContext`.
    node: Ast.Node.Index,
    /// `true` when the emitted statement's final token is `.semicolon`.
    ends_with_semicolon: bool,
};

/// A borrowed statement description for a `Block`, not a container field.
///
/// Expressions, declarations, assignments, returns, `break`, and `continue`
/// end with `;`; nested blocks end with `}` without `;`; control-flow
/// statements (`if`, `for`, `while`) inherit termination from their final branch.
/// Child descriptions must remain valid until emission finishes and be acyclic.
pub const Statement = union(enum) {
    /// An expression used as a statement; Zig must permit its result to be ignored.
    expression: Expression,
    /// A named local `const`/`var`. Its initializer and annotation reuse `Declaration`.
    declaration: struct {
        /// Complete identifier spelling for the local binding.
        name: []const u8,
        /// Binding kind, optional type annotation, and required initializer.
        declaration: Declaration,
    },
    /// `target = value;`. Assignment is a statement, not a value expression.
    ///
    /// Zig checks that `target` is writable, or `_` to discard the value.
    /// Compound and destructuring assignments are not supported here.
    ///
    /// Example: `.{ .assignment = .{ .target = .{ .identifier = "count" },
    /// .value = .{ .integer_literal = "42" } } }` emits `count = 42;`.
    assignment: Assignment,
    /// `return expression;`, or `return;` when the payload is null.
    return_value: ?Expression,
    /// A borrowed nested statement block. It is not registered as a root member.
    block: *const Self,
    /// Statement conditional `if (cond) [|val|] then_body [else [|err|] else_body]`.
    @"if": ControlFlow.If,
    /// Loop `[inline] for (inputs...) |captures...| body [else else_body]`.
    @"for": ControlFlow.For,
    /// Loop `[inline] while (cond) [|val|] [: (cont)] body [else [|err|] else_body]`.
    @"while": ControlFlow.While,
    /// `break expression;`, or `break;` when the payload is null.
    @"break": ?Expression,
    /// `continue;` statement without a target label.
    @"continue": void,

    /// Emit this statement and report whether its final token is `;`.
    ///
    /// Pass `terminate = true` for normal statements and `else` branches, or
    /// `terminate = false` for unbraced `then` branches preceding `else` (where
    /// `.declaration` and nested control-flow statements are rejected with
    /// `error.InvalidBranchStatement` before writing syntax).
    ///
    /// ### Errors
    ///
    /// Returns `error.InvalidBranchStatement` when `terminate == false` on
    /// `.declaration`, `.@"if"`, `.@"for"`, or `.@"while"`. Allocation, context,
    /// and child validation errors propagate and may leave partial output.
    pub fn emitInternal(
        statement: Statement,
        allocator: std.mem.Allocator,
        context: *AstContext,
        terminate: bool,
    ) anyerror!StatementEmitResult {
        const node = switch (statement) {
            .block => |body| return .{
                .node = try body.emit(allocator, context),
                .ends_with_semicolon = false,
            },
            .declaration => |binding| {
                if (!terminate) return error.InvalidBranchStatement;
                return .{
                    .node = try binding.declaration.emitNode(
                        allocator,
                        context,
                        binding.name,
                        .private,
                    ),
                    .ends_with_semicolon = true,
                };
            },
            inline .@"if", .@"for", .@"while" => |control| {
                if (!terminate) return error.InvalidBranchStatement;
                return control.emitStatement(allocator, context);
            },
            inline .expression, .assignment => |payload| try payload.emit(allocator, context),
            inline .return_value, .@"break", .@"continue" => |val, kind| try emitJump(
                allocator,
                context,
                kind,
                if (kind == .@"continue") null else val,
            ),
        };
        if (terminate) _ = try context.token(allocator, .semicolon, null);
        return .{ .node = node, .ends_with_semicolon = terminate };
    }

    /// Append this statement and return its node for the enclosing block.
    ///
    /// Compatible wrapper around `emitInternal`. Performs no name resolution,
    /// return-type checks, or reachability checks.
    ///
    /// ### Errors
    ///
    /// Uses the supplied allocator. Allocation, context, and child validation
    /// errors propagate and may leave partial output.
    pub fn emit(
        statement: Statement,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.Index {
        return (try statement.emitInternal(allocator, context, true)).node;
    }

    fn emitJump(
        allocator: std.mem.Allocator,
        context: *AstContext,
        comptime kind: std.meta.Tag(Statement),
        value: ?Expression,
    ) anyerror!Ast.Node.Index {
        const keyword: std.zig.Token.Tag, const tag: Ast.Node.Tag = switch (kind) {
            .return_value => .{ .keyword_return, .@"return" },
            .@"break" => .{ .keyword_break, .@"break" },
            .@"continue" => .{ .keyword_continue, .@"continue" },
            else => comptime unreachable,
        };
        const keyword_token = try context.token(allocator, keyword, null);
        const value_node = try Expression.emitOptional(value, allocator, context, &.{}, &.{});
        return context.addNode(allocator, tag, keyword_token, if (kind == .return_value)
            .{ .opt_node = value_node }
        else
            .{ .opt_token_and_opt_node = .{ .none, value_node } });
    }
};

/// Borrowed statements in source order, including nested child descriptions.
statements: []const Statement = &.{},

/// Emit braces and statements, returning a block node without registration.
///
/// The caller supplies the function prototype or enclosing statement list and
/// attaches this node there. A block is not a container member or root declaration.
///
/// Zero through two statements use inline node slots; longer blocks reserve
/// a contiguous `extra_data` range before children can grow that buffer.
/// The last statement determines the AST's trailing-semicolon variant.
///
/// ### Errors
///
/// Uses the supplied allocator; allocation and child type errors propagate
/// and may leave partial output.
pub fn emit(body: Self, allocator: std.mem.Allocator, context: *AstContext) anyerror!Ast.Node.Index {
    var children = try ChildNodes.init(allocator, context, body.statements.len, 2);
    const opening_token = try context.token(allocator, .l_brace, null);
    var trailing_semicolon = false;
    for (body.statements) |statement| {
        const emitted = try statement.emitInternal(allocator, context, true);
        children.appendAssumeCapacity(context, emitted.node);
        trailing_semicolon = emitted.ends_with_semicolon;
    }
    _ = try context.token(allocator, .r_brace, null);
    if (!children.uses_extra) {
        const tag: Ast.Node.Tag = if (trailing_semicolon) .block_two_semicolon else .block_two;
        return context.addNode(allocator, tag, opening_token, .{
            .opt_node_and_opt_node = .{ children.inline_nodes[0], children.inline_nodes[1] },
        });
    }
    const tag: Ast.Node.Tag = if (trailing_semicolon) .block_semicolon else .block;
    return context.addNode(allocator, tag, opening_token, .{
        .extra_range = children.range,
    });
}
