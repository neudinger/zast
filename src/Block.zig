//! An ordered, borrowed statement list enclosed in `{ ... }`.
//!
//! Used for function bodies and nested scopes; `Container` handles type members.
//! No allocator is stored and no deinit is needed on the description itself.
//! The supported statements are the `Block.Statement` variants defined below,
//! including control-flow statements (`if`, `for`, `inline for`, `while`,
//! `inline while`, `switch`), `comptime`, `defer`, `errdefer`, compound
//! assignments, labeled blocks, and labeled `break`/`continue`.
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
const descriptor_check = @import("descriptor_check.zig");
const expression_module = @import("Expression.zig");
const Expression = expression_module.Expression;
const emitJump = expression_module.emitJump;
/// Standard AST node and token definitions used by this emitter.
const Ast = std.zig.Ast;
/// This file is the component struct; descriptions own no allocations.
const Self = @This();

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

    fn tags(operator: CompoundAssignOperator) struct { std.zig.Token.Tag, Ast.Node.Tag } {
        return switch (operator) {
            inline else => |tag| .{
                comptime @field(
                    std.zig.Token.Tag,
                    @tagName(expression_module.binaryTokenTag(
                        @field(Expression.BinaryOperator, @tagName(tag)),
                    )) ++ "_equal",
                ),
                @field(Ast.Node.Tag, "assign_" ++ @tagName(tag)),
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
    pub fn emit(
        assignment: Assignment,
        allocator: std.mem.Allocator,
        context: *AstContext,
    ) anyerror!Ast.Node.Index {
        const group_target = @backingInt(assignment.target.precedence()) <
            @backingInt(Expression.Precedence.bool_or) or
            expression_module.startsWithBlockOrSwitch(assignment.target);
        const target_node = try expression_module.emitGroupedIf(
            assignment.target,
            allocator,
            context,
            group_target,
        );
        const token_tag, const node_tag = if (assignment.operator) |compound|
            compound.tags()
        else
            .{ std.zig.Token.Tag.equal, Ast.Node.Tag.assign };
        const op_token = try context.token(allocator, token_tag, null);
        const value_node = try assignment.value.emit(allocator, context);
        return context.addNode(allocator, node_tag, op_token, .{
            .node_and_node = .{ target_node, value_node },
        });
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

/// Target label and optional payload expression for `Block.Statement.labeled_break`
/// and `Block.Statement.labeled_continue`.
pub const LabeledJump = struct {
    /// Target block, loop, or switch label without leading `:`.
    label: []const u8,
    /// Optional break value or labeled-switch continue target expression.
    value: ?Expression = null,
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

/// Grammar context controlling semicolon termination for `Statement.emitWithMode`.
///
/// - `block_statement`: block bodies and `else` branches (`expectStatement`).
/// - `single_branch`: `defer`, `errdefer`, `comptime`, and unbraced `if`/`for`/`while`
///   bodies without `else` (only `.block` omits `;`; other expressions end with `;`).
/// - `unterminated`: unbraced `then`/loop bodies before `else` and `switch` prongs.
pub const StatementMode = enum { block_statement, single_branch, unterminated };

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
    /// `target = value;` or `target op= value;`. Assignment is a statement, not a value expression.
    ///
    /// Zig checks that `target` is writable, or `_` to discard a plain assignment.
    /// Set `Assignment.operator` for compound assignments (`+=`, `+%=`, `|=`, etc.);
    /// destructuring assignments are not represented here.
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
    /// Statement `[label:] switch (cond) { prongs... }`.
    @"switch": ControlFlow.Switch,
    /// Compile-time statement `comptime { ... }` or `comptime expr;`.
    @"comptime": ControlFlow.Body,
    /// Scope-exit cleanup `defer { ... }` or `defer expr;` (block-level only).
    @"defer": ControlFlow.Body,
    /// Error-path cleanup `errdefer { ... }` or `errdefer expr;` (block-level only).
    @"errdefer": ControlFlow.Body,
    /// `break expression;`, or `break;` when the payload is null.
    @"break": ?Expression,
    /// `continue;` statement without a target label.
    @"continue": void,
    /// `break :label [value];` targeting an enclosing labeled block or loop.
    labeled_break: LabeledJump,
    /// `continue :label [value];` targeting an enclosing labeled loop or switch.
    labeled_continue: LabeledJump,

    /// Emit this statement for `mode`, reporting whether its final token is `;`.
    ///
    /// Rejects statement kinds disallowed outside `.block_statement` with
    /// `error.InvalidBranchStatement` before writing syntax.
    pub fn emitWithMode(
        statement: Statement,
        allocator: std.mem.Allocator,
        context: *AstContext,
        mode: StatementMode,
    ) anyerror!StatementEmitResult {
        const node = switch (statement) {
            .block => |body| return .{
                .node = try body.emit(allocator, context),
                .ends_with_semicolon = false,
            },
            .declaration => |binding| {
                if (mode != .block_statement) return error.InvalidBranchStatement;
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
            inline .@"if", .@"for", .@"while", .@"switch" => |control| {
                if (mode != .block_statement) return error.InvalidBranchStatement;
                return control.emitStatement(allocator, context);
            },
            inline .@"comptime", .@"defer", .@"errdefer" => |body, kind| {
                if (mode != .block_statement) return error.InvalidBranchStatement;
                try descriptor_check.branchStatement(body, false);
                const keyword = @field(std.zig.Token.Tag, "keyword_" ++ @tagName(kind));
                const tag = @field(Ast.Node.Tag, @tagName(kind));
                const keyword_token = try context.token(allocator, keyword, null);
                const body_res = try body.emitBranch(allocator, context, .single_branch);
                return .{
                    .node = try context.addNode(allocator, tag, keyword_token, .{
                        .node = body_res.node,
                    }),
                    .ends_with_semicolon = body_res.ends_with_semicolon,
                };
            },
            .expression => |expr| {
                const grouped = expression_module.needsStatementGrouping(expr);
                const expr_node = try expression_module.emitGroupedIf(
                    expr,
                    allocator,
                    context,
                    grouped,
                );
                const omit_semi = mode == .unterminated or (!grouped and switch (mode) {
                    .block_statement => expression_module.endsWithBlock(expr),
                    .single_branch => expr == .block,
                    .unterminated => unreachable,
                });
                if (omit_semi) return .{ .node = expr_node, .ends_with_semicolon = false };
                _ = try context.token(allocator, .semicolon, null);
                return .{ .node = expr_node, .ends_with_semicolon = true };
            },
            .assignment => |payload| try payload.emit(allocator, context),
            .return_value => |val| try emitJump(allocator, context, .@"return", null, val),
            .@"break" => |val| try emitJump(allocator, context, .@"break", null, val),
            .@"continue" => try emitJump(allocator, context, .@"continue", null, null),
            inline .labeled_break, .labeled_continue => |jmp, kind| try emitJump(
                allocator,
                context,
                if (kind == .labeled_break) .@"break" else .@"continue",
                jmp.label,
                jmp.value,
            ),
        };
        const terminate = mode != .unterminated;
        if (terminate) _ = try context.token(allocator, .semicolon, null);
        return .{ .node = node, .ends_with_semicolon = terminate };
    }

    /// Emit this statement and report whether its final token is `;`.
    ///
    /// Pass `terminate = true` for normal statements and `else` branches, or
    /// `terminate = false` for unbraced `then` branches preceding `else` and
    /// `switch` prong bodies (where `.declaration`, `.@"defer"`, `.@"errdefer"`,
    /// `.@"comptime"`, and nested control-flow statements are rejected with
    /// `error.InvalidBranchStatement` before writing syntax).
    ///
    /// ### Errors
    ///
    /// Returns `error.InvalidBranchStatement` when `terminate == false` on
    /// forbidden statement kinds, or when `comptime`/`defer`/`errdefer` wraps a
    /// disallowed statement. Allocation, context, and child validation errors
    /// propagate and may leave partial output.
    pub fn emitInternal(
        statement: Statement,
        allocator: std.mem.Allocator,
        context: *AstContext,
        terminate: bool,
    ) anyerror!StatementEmitResult {
        return statement.emitWithMode(
            allocator,
            context,
            if (terminate) .block_statement else .unterminated,
        );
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
};

/// Optional block label (`label: { ... }`) without trailing `:`.
label: ?[]const u8 = null,
/// Borrowed statements in source order, including nested child descriptions.
statements: []const Statement = &.{},

/// Emit optional `label:`, braces, and statements, returning a block node without registration.
///
/// The caller supplies the function prototype, enclosing statement list, or
/// expression slot and attaches this node there. A block is not a container
/// member or root declaration.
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
    if (body.label) |name| {
        _ = try context.token(allocator, .identifier, name);
        _ = try context.token(allocator, .colon, null);
    }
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
