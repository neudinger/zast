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
const support = @import("support.zig");
const Expr = zast.Expression;

pub fn main(init: std.process.Init) !void {
    var bld = zast.Builder.init(init.gpa);
    defer bld.deinit();

    const word_ptr = Expr.typeOf(*u32);
    const opt_word = Expr.typeOf(?u32);

    // 1. Tagged union used by the `switch` statement with `inline` pointer captures.
    var command_union = bld.containerBuilder(.{ .@"union" = .inferred }, null);
    try command_union.field("add", Expr.ident("u32"), null, .{});
    try command_union.field("sub", Expr.ident("u32"), null, .{});
    try command_union.field("clear", null, null, .{});
    try command_union.field("reset", null, null, .{});

    // 2. Labeled `switch` expression with multi-item, range, captures, and `continue :label val`.
    const counter_deref = try bld.deref(Expr.ident("counter"));
    const code = Expr.identPtr("code");
    var state_blk = bld.blockBuilder("state_blk");
    try state_blk.opAssign(.add_wrap, counter_deref, code);
    try state_blk.append(.{ .expression = .{ .@"break" = &.{
        .label = "state_blk",
        .value = code.*,
    } } });
    const next_state = try bld.expr(.@"continue", &.{
        .label = "state_switch",
        .value = (try bld.binary(.add_wrap, code, 2)).*,
    });
    const labeled_switch = try bld.expr(.@"switch", &.{
        .label = "state_switch",
        .condition = Expr.identPtr("start_state"),
        .prongs = &.{
            .{
                .items = &.{ .{ .expression = Expr.int(0) }, .{ .expression = Expr.int(1) } },
                .capture = .{ .name = "code" },
                .body = try bld.body(next_state),
            },
            .{
                .items = &.{.{ .range = .{ .start = Expr.int(2), .end = Expr.int(4) } }},
                .capture = .{ .name = "code" },
                .body = try state_blk.body(),
            },
            .{ .items = null, .body = try bld.body(counter_deref) },
        },
    });
    const run_state_machine = try bld.func(&.{
        try bld.param("start_state", Expr.ident("u8"), .{}),
        try bld.param("counter", word_ptr, .{}),
    }, Expr.ident("u32"), .{try bld.stmtReturn(labeled_switch)}, .{});

    // 3. `switch` statement with `inline` multi-item prong and pointer capture `|*amount|`.
    const total_deref = try bld.deref(Expr.ident("total"));
    const amount_deref = try bld.deref(Expr.ident("amount"));
    const cmd_switch = try bld.expr(.@"switch", &.{
        .condition = try bld.deref(Expr.ident("command")),
        .prongs = &.{
            .{
                .is_inline = true,
                .items = &.{
                    .{ .expression = Expr.tag("add") },
                    .{ .expression = Expr.tag("sub") },
                },
                .capture = .{ .name = "amount", .by_pointer = true },
                .body = try bld.body(.{
                    try bld.stmtOpAssign(.add_wrap, total_deref, amount_deref),
                    try bld.stmtAssign(amount_deref, 0),
                }),
            },
            .{
                .is_inline = true,
                .items = null,
                .body = try bld.body(try bld.stmtAssign(total_deref, 0)),
            },
        },
    });
    const apply_command = try bld.func(&.{
        try bld.param("command", try bld.ptr(Expr.ident("Command"), .{}), .{}),
        try bld.param("total", word_ptr, .{}),
    }, null, .{try bld.stmt(.expression, cmd_switch.*)}, .{});

    // 4. Labeled `for`, labeled block statement, labeled `while`, `orelse break`, `continue :lbl`.
    const row_len = try bld.field(Expr.ident("row"), "len");
    const column = Expr.identPtr("column");
    const break_col = try bld.expr(.@"break", &.{ .label = "col_loop" });
    var col_body = bld.blockBuilder(null);
    const entry = try col_body.let("entry", try bld.binary(
        .@"orelse",
        try bld.index(Expr.ident("row"), column),
        break_col,
    ));
    try col_body.append(try bld.stmt(.@"if", &.{
        .condition = try bld.binary(.equal_equal, entry, 0),
        .then_body = try bld.body(Expr{ .@"continue" = &.{ .label = "row_loop" } }),
    }));
    try col_body.append(try bld.stmt(.@"if", &.{
        .condition = try bld.binary(.greater_or_equal, entry, Expr.ident("threshold")),
        .then_body = try bld.body(.{
            try bld.stmtAssign(Expr.ident("found"), entry),
            try bld.stmt(.expression, .{ .@"break" = &.{ .label = "row_loop" } }),
        }),
    }));

    var guard_blk = bld.blockBuilder("guard_blk");
    try guard_blk.append(try bld.stmt(.@"if", &.{
        .condition = try bld.binary(.equal_equal, row_len, 0),
        .then_body = try bld.body(Expr{ .@"break" = &.{ .label = "guard_blk" } }),
    }));
    _ = try guard_blk.varDecl("column", Expr.ident("usize"), 0);
    try guard_blk.append(try bld.stmt(.@"while", &.{
        .label = "col_loop",
        .condition = try bld.binary(.less_than, column, row_len),
        .continue_expression = &.{ .assignment = .{
            .operator = .add,
            .target = column.*,
            .value = Expr.int(1),
        } },
        .body = try col_body.body(),
    }));
    const guard_expr = try bld.expr(.block, &(try guard_blk.finish()));

    var scan_body = bld.blockBuilder(null);
    const found = try scan_body.varDecl("found", opt_word, zast.Builder.nullExpr());
    try scan_body.append(try bld.stmt(.@"for", &.{
        .label = "row_loop",
        .inputs = &.{.{ .expression = Expr.ident("rows") }},
        .captures = &.{.{ .name = "row" }},
        .body = try bld.body(.{try bld.stmt(.expression, guard_expr.*)}),
    }));
    try scan_body.ret(found);
    const scan_rows = try bld.func(&.{
        try bld.param("rows", Expr.typeOf([]const []const ?u32), .{}),
        try bld.param("threshold", Expr.ident("u32"), .{}),
    }, opt_word, &scan_body, .{});

    try support.printDeclarations(init, .{
        .{ try command_union.finish(), "Command", .public },
        .{ run_state_machine, "runStateMachine", .public },
        .{ apply_command, "applyCommand", .public },
        .{ scan_rows, "scanRows", .public },
    });
}
