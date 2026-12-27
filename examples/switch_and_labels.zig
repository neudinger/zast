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
const ast = support.ast;
const Bld = support.Bld;

pub fn main(init: std.process.Init) !void {
    var builder = zast.Builder.init(init.gpa);
    defer builder.deinit();
    const bld: Bld = .{ .inner = &builder };

    const word_type = try builder.identRaw("u32");
    const opt_word = try builder.expr(.optional_type, word_type);
    const word_ptr = try bld.ptr(.{ .child_type = word_type });
    const zero = try builder.uint(0);
    const one = try builder.uint(1);
    const two = try builder.uint(2);

    // 1. Tagged union used by the `switch` statement with `inline` pointer captures.
    const command_union = try builder.create(zast.Container, .{
        .kind = .{ .@"union" = .inferred },
        .members = &.{
            ast.fieldMem("add", word_type.*, null),
            ast.fieldMem("sub", word_type.*, null),
            ast.fieldMem("clear", null, null),
            ast.fieldMem("reset", null, null),
        },
    });

    // 2. Labeled `switch` expression with multi-item, range, captures, and `continue :label val`.
    const counter_deref = try bld.derefIdent("counter");
    const code = try builder.ident("code");
    const state_block = try builder.expr(.block, &.{
        .label = "state_blk",
        .statements = &.{
            ast.assign(.add_wrap, counter_deref.*, code.*),
            .{ .expression = .{ .@"break" = &.{ .label = "state_blk", .value = code.* } } },
        },
    });
    const next_state = try builder.expr(.@"continue", &.{
        .label = "state_switch",
        .value = (try bld.bin(.add_wrap, code, two)).*,
    });
    const labeled_switch = try builder.expr(.@"switch", &.{
        .label = "state_switch",
        .condition = try builder.ident("start_state"),
        .prongs = &.{
            .{
                .items = &.{ .{ .expression = zero.* }, .{ .expression = one.* } },
                .capture = .{ .name = "code" },
                .body = try bld.exprBody(next_state.*),
            },
            .{
                .items = &.{.{ .range = .{ .start = two.*, .end = (try builder.uint(4)).* } }},
                .capture = .{ .name = "code" },
                .body = try bld.exprBody(state_block.*),
            },
            .{ .items = null, .body = try bld.exprBody(counter_deref.*) },
        },
    });
    const run_state_machine = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{
            Bld.param("start_state", try builder.identRaw("u8")),
            Bld.param("counter", word_ptr),
        },
        .return_type = word_type.*,
        .body = .{ .statements = &.{ast.retPtr(labeled_switch)} },
    });

    // 3. `switch` statement with `inline` multi-item prong and pointer capture `|*amount|`.
    const total_deref = try bld.derefIdent("total");
    const amount_deref = try bld.derefIdent("amount");
    const cmd_switch = try builder.expr(.@"switch", &.{
        .condition = try bld.derefIdent("command"),
        .prongs = &.{
            .{
                .is_inline = true,
                .items = &.{
                    .{ .expression = (try builder.enumLit("add")).* },
                    .{ .expression = (try builder.enumLit("sub")).* },
                },
                .capture = .{ .name = "amount", .by_pointer = true },
                .body = ast.block(&.{
                    ast.assign(.add_wrap, total_deref.*, amount_deref.*),
                    ast.assign(null, amount_deref.*, zero.*),
                }),
            },
            .{
                .is_inline = true,
                .items = null,
                .body = try bld.stmtBody(ast.assign(null, total_deref.*, zero.*)),
            },
        },
    });
    const cmd_ptr = try bld.ptr(.{ .child_type = try builder.ident("Command") });
    const apply_command = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{ Bld.param("command", cmd_ptr), Bld.param("total", word_ptr) },
        .body = .{ .statements = &.{.{ .expression = cmd_switch.* }} },
    });

    // 4. Labeled `for`, labeled block statement, labeled `while`, `orelse break`, `continue :lbl`.
    const rows_type = try bld.slice(try bld.slice(opt_word, true), true);
    const row = try builder.ident("row");
    const row_len = try bld.field(row, "len");
    const found = try builder.ident("found");
    const column = try builder.ident("column");
    const entry = try builder.ident("entry");
    const break_col = try builder.expr(.@"break", &.{ .label = "col_loop" });
    const entry_val = try bld.bin(.@"orelse", try bld.index(row, column), break_col);
    const column_loop = try builder.stmt(.@"while", .{
        .label = "col_loop",
        .condition = try bld.bin(.less_than, column, row_len),
        .continue_expression = &.{ .assignment = .{
            .operator = .add,
            .target = column.*,
            .value = one.*,
        } },
        .body = ast.block(&.{
            ast.localVal("entry", entry_val.*),
            ast.ifStmt(
                try bld.bin(.equal_equal, entry, zero),
                try bld.exprBody(.{ .@"continue" = &.{ .label = "row_loop" } }),
                null,
            ),
            ast.ifStmt(
                try bld.bin(.greater_or_equal, entry, try builder.ident("threshold")),
                ast.block(&.{
                    ast.assign(null, found.*, entry.*),
                    .{ .expression = .{ .@"break" = &.{ .label = "row_loop" } } },
                }),
                null,
            ),
        }),
    });
    const guard_block = try builder.expr(.block, &.{
        .label = "guard_blk",
        .statements = &.{
            ast.ifStmt(
                try bld.bin(.equal_equal, row_len, zero),
                try bld.exprBody(.{ .@"break" = &.{ .label = "guard_blk" } }),
                null,
            ),
            ast.localVar("column", (try builder.identRaw("usize")).*, zero.*),
            column_loop,
        },
    });
    const scan_rows = try builder.create(zast.FunctionDeclaration, .{
        .parameters = &.{ Bld.param("rows", rows_type), Bld.param("threshold", word_type) },
        .return_type = opt_word.*,
        .body = .{ .statements = &.{
            ast.localVar("found", opt_word.*, zast.Builder.nullExpr().*),
            .{ .@"for" = .{
                .label = "row_loop",
                .inputs = &.{.{ .expression = (try builder.ident("rows")).* }},
                .captures = &.{.{ .name = "row" }},
                .body = ast.block(&.{.{ .expression = guard_block.* }}),
            } },
            ast.retPtr(found),
        } },
    });

    try support.printDeclarations(init, .{
        .{ command_union, "Command", .public },
        .{ run_state_machine, "runStateMachine", .public },
        .{ apply_command, "applyCommand", .public },
        .{ scan_rows, "scanRows", .public },
    });
}
