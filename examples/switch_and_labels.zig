//! Run with `zig build run-switch-and-labels`.
//! Demonstrates `switch` expressions and statements (multi-item prongs, inclusive
//! ranges, `inline` prongs, value and pointer captures, labeled `switch` with
//! `continue :label value`), labeled `for` and `while` loops, labeled block
//! statements, labeled `continue`, labeled `break`, and `Expression.@"break"` /
//! `Expression.@"continue"` via `Builder`.
//!
//! Expected output:
//! ```zig
//! pub const Command = union(enum) {
//!     add: u32,
//!     sub: u32,
//!     clear,
//!     reset,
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
//!         inline else => total.* = 0,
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
    const opt_word = try builder.expr(.optional_type, word_type);
    const word_ptr = try builder.expr(.pointer_type, .{ .kind = .single, .child_type = word_type });
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const two = try builder.uint(2);

    // 1. Tagged union used by the `switch` statement with `inline` pointer captures.
    const command_union = try builder.create(zast.Container, .{
        .kind = .{ .@"union" = .inferred },
        .members = &.{
            .{ .field = .{ .name = "add", .type_expression = word_type } },
            .{ .field = .{ .name = "sub", .type_expression = word_type } },
            .{ .field = .{ .name = "clear" } },
            .{ .field = .{ .name = "reset" } },
        },
    });

    // 2. Labeled `switch` expression with multi-item, range, captures, and `continue :label val`.
    const counter_deref = try builder.deref(try builder.ident("counter"));
    const code = try builder.ident("code");
    const state_block = try builder.expr(.block, .{
        .label = "state_blk",
        .statements = &.{
            try builder.stmt(.assignment, .{
                .operator = .add_wrap,
                .target = counter_deref,
                .value = code,
            }),
            try builder.stmt(.@"break", .{ .label = "state_blk", .value = code }),
        },
    });
    const labeled_switch = try builder.expr(.@"switch", .{
        .label = "state_switch",
        .condition = try builder.ident("start_state"),
        .prongs = &.{
            .{
                .items = &.{ .{ .expression = zero }, .{ .expression = one } },
                .capture = .{ .name = "code" },
                .body = try builder.bodyExpr(try builder.expr(.@"continue", .{
                    .label = "state_switch",
                    .value = try builder.binary(.add_wrap, code, two),
                })),
            },
            .{
                .items = &.{.{ .range = .{ .start = two, .end = try builder.uint(4) } }},
                .capture = .{ .name = "code" },
                .body = try builder.bodyExpr(state_block),
            },
            .{
                .items = null,
                .body = try builder.bodyExpr(counter_deref),
            },
        },
    });
    const run_state_machine = try builder.func(&.{
        try builder.param("start_state", try builder.identRaw("u8"), .{}),
        try builder.param("counter", word_ptr, .{}),
    }, word_type, &.{
        try builder.stmtReturn(labeled_switch),
    }, .{});

    // 3. `switch` statement with `inline` multi-item prong and pointer capture `|*amount|`.
    const total_deref = try builder.deref(try builder.ident("total"));
    const amount_deref = try builder.deref(try builder.ident("amount"));
    const apply_command = try builder.func(&.{
        try builder.param(
            "command",
            try builder.expr(.pointer_type, .{
                .kind = .single,
                .child_type = try builder.ident("Command"),
            }),
            .{},
        ),
        try builder.param("total", word_ptr, .{}),
    }, null, &.{
        try builder.stmt(.@"switch", .{
            .condition = try builder.deref(try builder.ident("command")),
            .prongs = &.{
                .{
                    .is_inline = true,
                    .items = &.{
                        .{ .expression = try builder.enumLit("add") },
                        .{ .expression = try builder.enumLit("sub") },
                    },
                    .capture = .{ .name = "amount", .by_pointer = true },
                    .body = try builder.bodyBlock(&.{
                        try builder.stmt(.assignment, .{
                            .operator = .add_wrap,
                            .target = total_deref,
                            .value = amount_deref,
                        }),
                        try builder.stmtAssign(amount_deref, zero),
                    }),
                },
                .{
                    .is_inline = true,
                    .items = null,
                    .body = try builder.bodyStmt(try builder.stmtAssign(total_deref, zero)),
                },
            },
        }),
    }, .{});

    // 4. Labeled `for`, labeled block statement, labeled `while`, `orelse break`, `continue :lbl`.
    const rows_type = try builder.expr(.pointer_type, .{
        .kind = .{ .slice = null },
        .child_type = try builder.expr(.pointer_type, .{
            .kind = .{ .slice = null },
            .child_type = opt_word,
            .is_const = true,
        }),
        .is_const = true,
    });
    const row = try builder.ident("row");
    const row_len = try builder.field(row, "len");
    const found = try builder.ident("found");
    const column = try builder.ident("column");
    const entry = try builder.ident("entry");

    const column_loop = try builder.stmt(.@"while", .{
        .label = "col_loop",
        .condition = try builder.binary(.less_than, column, row_len),
        .continue_expression = .{ .assignment = .{
            .operator = .add,
            .target = column,
            .value = one,
        } },
        .body = try builder.bodyBlock(&.{
            try builder.stmtDecl(
                .constant,
                "entry",
                null,
                try builder.binary(
                    .@"orelse",
                    try builder.index(row, column),
                    try builder.expr(.@"break", .{ .label = "col_loop" }),
                ),
            ),
            try builder.stmt(.@"if", .{
                .condition = try builder.binary(.equal_equal, entry, zero),
                .then_body = try builder.bodyStmt(try builder.stmt(.@"continue", .{
                    .label = "row_loop",
                })),
            }),
            try builder.stmt(.@"if", .{
                .condition = try builder.binary(
                    .greater_or_equal,
                    entry,
                    try builder.ident("threshold"),
                ),
                .then_body = try builder.bodyBlock(&.{
                    try builder.stmtAssign(found, entry),
                    try builder.stmt(.@"break", .{ .label = "row_loop" }),
                }),
            }),
        }),
    });
    const guard_block = try builder.stmt(.block, .{
        .label = "guard_blk",
        .statements = &.{
            try builder.stmt(.@"if", .{
                .condition = try builder.binary(.equal_equal, row_len, zero),
                .then_body = try builder.bodyStmt(try builder.stmt(.@"break", .{
                    .label = "guard_blk",
                })),
            }),
            try builder.stmtDecl(.variable, "column", try builder.identRaw("usize"), zero),
            column_loop,
        },
    });
    const scan_rows = try builder.func(&.{
        try builder.param("rows", rows_type, .{}),
        try builder.param("threshold", word_type, .{}),
    }, opt_word, &.{
        try builder.stmtDecl(.variable, "found", opt_word, zast.Builder.nullExpr()),
        try builder.stmt(.@"for", .{
            .label = "row_loop",
            .inputs = &.{.{ .expression = try builder.ident("rows") }},
            .captures = &.{.{ .name = "row" }},
            .body = try builder.bodyBlock(&.{guard_block}),
        }),
        try builder.stmtReturn(found),
    }, .{});

    try printDeclaration(init, command_union, "Command", .public);
    try printDeclaration(init, run_state_machine, "runStateMachine", .public);
    try printDeclaration(init, apply_command, "applyCommand", .public);
    try printDeclaration(init, scan_rows, "scanRows", .public);
}
