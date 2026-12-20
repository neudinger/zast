//! Run with `zig build run-switch-and-labels`.
//! Demonstrates `switch` expressions and statements (multi-item prongs, inclusive
//! ranges, `inline` prongs, value and pointer captures, labeled `switch` with
//! `continue :label value`), labeled `for` and `while` loops, labeled block
//! statements, `labeled_continue`, `labeled_break`, and `Expression.@"break"` /
//! `Expression.@"continue"` via `Builder`.
//!
//! Expected output:
//! ```zig
//! pub const Command = union(enum) {
//!     add: u32,
//!     sub: u32,
//!     clear,
//! };
//! pub fn runStateMachine(start_state: u8, counter: *u32) u32 {
//!     return state_switch: switch (start_state) {
//!         0, 1 => |code| continue :state_switch code +% 2,
//!         2...4 => |code| state_blk: {
//!             counter.* +%= code;
//!             break :state_blk code;
//!         },
//!         else => counter.*,
//!     };
//! }
//! pub fn applyCommand(command: *Command, total: *u32) void {
//!     switch (command.*) {
//!         inline .add, .sub => |*amount| {
//!             total.* +%= amount.*;
//!             amount.* = 0;
//!         },
//!         .clear => total.* = 0,
//!     }
//! }
//! pub fn scanRows(rows: []const []const ?u32, threshold: u32) ?u32 {
//!     var found: ?u32 = null;
//!     row_loop: for (rows) |row| {
//!         guard_blk: {
//!             if (row.len == 0) break :guard_blk;
//!             var column: usize = 0;
//!             col_loop: while (column < row.len) : (column += 1) {
//!                 const entry = row[column] orelse break :col_loop;
//!                 if (entry == 0) continue :row_loop;
//!                 if (entry >= threshold) {
//!                     found = entry;
//!                     break :row_loop;
//!                 }
//!             }
//!         }
//!     }
//!     return found;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const printDeclaration = @import("support.zig").printDeclaration;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var builder = zast.Builder.init(allocator);
    defer builder.deinit();

    const word_type = try builder.identRaw("u32");
    const opt_word = try builder.optType(word_type);
    const word_ptr = try builder.ptrType(word_type, .{});
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const two = try builder.uint(2);

    // 1. Tagged union used by the `switch` statement with `inline` pointer captures.
    const command_union = try builder.unionDecl(.inferred, &.{
        try builder.fieldDesc("add", word_type, null),
        try builder.fieldDesc("sub", word_type, null),
        try builder.fieldDesc("clear", null, null),
    });

    // 2. Labeled `switch` expression with multi-item, range, captures, and `continue :label val`.
    const counter_deref = try builder.deref(try builder.ident("counter"));
    const code = try builder.ident("code");
    const state_block = try builder.labeledBlock("state_blk", &.{
        try builder.stmtCompoundAssign(.add_wrap, counter_deref, code),
        try builder.stmtLabeledBreak("state_blk", code),
    });
    const labeled_switch = try builder.switchExpr(try builder.ident("start_state"), &.{
        try builder.switchProng(
            &.{ try builder.switchItemExpr(zero), try builder.switchItemExpr(one) },
            try builder.bodyExpr(
                try builder.continueExpr("state_switch", try builder.binary(.add_wrap, code, two)),
            ),
            .{ .capture = .{ .name = "code" } },
        ),
        try builder.switchProng(
            &.{try builder.switchItemRange(two, try builder.uint(4))},
            try builder.bodyExpr(try builder.blockExpr(state_block)),
            .{ .capture = .{ .name = "code" } },
        ),
        try builder.switchElse(try builder.bodyExpr(counter_deref), .{}),
    }, .{ .label = "state_switch" });
    const run_state_machine = try builder.func(&.{
        try builder.param("start_state", try builder.identRaw("u8"), .{}),
        try builder.param("counter", word_ptr, .{}),
    }, word_type, &.{
        try builder.stmtReturn(labeled_switch),
    });

    // 3. `switch` statement with `inline` multi-item prong and pointer capture `|*amount|`.
    const total_deref = try builder.deref(try builder.ident("total"));
    const amount_deref = try builder.deref(try builder.ident("amount"));
    const apply_command = try builder.func(&.{
        try builder.param("command", try builder.ptrType(try builder.ident("Command"), .{}), .{}),
        try builder.param("total", word_ptr, .{}),
    }, null, &.{
        try builder.stmtSwitch(try builder.deref(try builder.ident("command")), &.{
            try builder.switchProng(
                &.{
                    try builder.switchItemExpr(try builder.enumLit("add")),
                    try builder.switchItemExpr(try builder.enumLit("sub")),
                },
                try builder.bodyBlock(&.{
                    try builder.stmtCompoundAssign(.add_wrap, total_deref, amount_deref),
                    try builder.stmtAssign(amount_deref, zero),
                }),
                .{ .is_inline = true, .capture = .{ .name = "amount", .by_pointer = true } },
            ),
            try builder.switchProng(
                &.{try builder.switchItemExpr(try builder.enumLit("clear"))},
                try builder.bodyStmt(try builder.stmtAssign(total_deref, zero)),
                .{},
            ),
        }, .{}),
    });

    // 4. Labeled `for`, labeled block statement, labeled `while`, `orelse break`, `continue :lbl`.
    const rows_type = try builder.sliceType(
        try builder.sliceType(opt_word, .{ .is_const = true }),
        .{ .is_const = true },
    );
    const row = try builder.ident("row");
    const row_len = try builder.field(row, "len");
    const found = try builder.ident("found");
    const column = try builder.ident("column");
    const entry = try builder.ident("entry");

    const column_loop = try builder.stmtWhile(
        try builder.binary(.less_than, column, row_len),
        try builder.bodyBlock(&.{
            try builder.stmtDecl(
                .constant,
                "entry",
                null,
                try builder.orelseExpr(
                    try builder.index(row, column),
                    try builder.breakExpr("col_loop", null),
                ),
            ),
            try builder.stmtIf(
                try builder.binary(.equal_equal, entry, zero),
                try builder.bodyStmt(try builder.stmtLabeledContinue("row_loop", null)),
                .{},
            ),
            try builder.stmtIf(
                try builder.binary(.greater_or_equal, entry, try builder.ident("threshold")),
                try builder.bodyBlock(&.{
                    try builder.stmtAssign(found, entry),
                    try builder.stmtLabeledBreak("row_loop", null),
                }),
                .{},
            ),
        }),
        .{
            .label = "col_loop",
            .continue_expression = .{ .assignment = .{
                .operator = .add,
                .target = column.*,
                .value = one.*,
            } },
        },
    );
    const guard_block = try builder.labeledBlock("guard_blk", &.{
        try builder.stmtIf(
            try builder.binary(.equal_equal, row_len, zero),
            try builder.bodyStmt(try builder.stmtLabeledBreak("guard_blk", null)),
            .{},
        ),
        try builder.stmtDecl(.variable, "column", try builder.identRaw("usize"), zero),
        column_loop,
    });
    const scan_rows = try builder.func(&.{
        try builder.param("rows", rows_type, .{}),
        try builder.param("threshold", word_type, .{}),
    }, opt_word, &.{
        try builder.stmtDecl(.variable, "found", opt_word, zast.Builder.nullExpr()),
        try builder.stmtFor(
            &.{try builder.forInputExpr(try builder.ident("rows"))},
            &.{.{ .name = "row" }},
            try builder.bodyBlock(&.{.{ .block = guard_block }}),
            .{ .label = "row_loop" },
        ),
        try builder.stmtReturn(found),
    });

    try printDeclaration(init, command_union, "Command", .public);
    try printDeclaration(init, run_state_machine, "runStateMachine", .public);
    try printDeclaration(init, apply_command, "applyCommand", .public);
    try printDeclaration(init, scan_rows, "scanRows", .public);
}
