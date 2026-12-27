//! Run with `zig build run-checked-lifecycle`.
//! Demonstrates `AstContext` checked lifecycle states (`LifecycleState`),
//! bounds guards (`checkedEnd`, `checkedSourceEnd`, `max_*` constants),
//! `Emitter.addDeclaration` root protection, preflight preservation versus
//! mid-emission `.failed` poisoning, `emitRoot` / `emitChild` entry points,
//! `OwnedAst` cleanup, and centralized `zast` error sets (`IndexError`,
//! `ContextError`, `Error`).
//!
//! Expected output:
//! ```zig
//! // bounds: end=15 overflow=IndexOverflow ident_end=15 eof_end=11 limits=ok
//! // guards: root_decl=InvalidRootNode preflight=EmptyIdentifier state=building
//! // mid_emit: err=MissingTokenSpelling state=failed retry=InvalidLifecycle
//! // finished: state=finalized second_finish=InvalidLifecycle
//! pub const answer: u32 = 42;
//! pub const direct_value: u32 = 7;
//! const member_value: u32 = 9;
//! test {
//!     _ = direct_value;
//! }
//! ```

const std = @import("std");
const zast = @import("zast");
const support = @import("support.zig");
const AstContext = zast.AstContext;

const FailingEmitter = struct {
    pub fn emit(
        _: FailingEmitter,
        _: std.mem.Allocator,
        _: *AstContext,
        _: []const u8,
        _: zast.Declaration.Visibility,
    ) zast.ContextError!void {
        return error.MissingTokenSpelling;
    }
};

fn expectErrorName(result: anytype) ![]const u8 {
    _ = result catch |err| {
        if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
        return @errorName(err);
    };
    return error.UnexpectedSuccess;
}

fn u32Decl(digits: []const u8) zast.Declaration {
    const val: zast.Expression = .{ .integer_literal = digits };
    return .{ .type_expression = .{ .identifier = "u32" }, .value = val };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1. Pure index and source bounds helpers guard `u32` limits and `.none` sentinels.
    const overflow_err = try expectErrorName(@as(
        zast.IndexError!u32,
        AstContext.checkedEnd(AstContext.max_node_count, 1, AstContext.max_node_count),
    ));
    std.debug.assert(AstContext.max_token_count > 0 and
        AstContext.max_source_bytes > 0 and
        AstContext.max_extra_words > 0);

    // 2. Checked initialization reserves node zero; guard and preflight errors keep `.building`.
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    const out = context.emitter(allocator);

    const root_decl_err = try expectErrorName(out.addDeclaration(.root));
    const answer = u32Decl("42");
    const preflight_res: (std.mem.Allocator.Error || zast.Error)!void =
        context.emitChecked(allocator, answer, "", .public);
    const preflight_err = try expectErrorName(preflight_res);
    const state_after_preflight = context.state;

    // 3. A mid-emission failure transitions `state` to `.failed` and blocks later operations.
    var poisoned = try AstContext.init(allocator);
    defer poisoned.deinit(allocator);
    const mid_emit_err = try expectErrorName(
        poisoned.emitChecked(allocator, FailingEmitter{}, "broken", .public),
    );
    const retry_err = try expectErrorName(poisoned.finishOwned(allocator));

    // 4. Emit on the untouched context via checked and direct facade calls, then finalize.
    try context.emitChecked(allocator, answer, "answer", .public);
    try context.emitRoot(allocator, .decl, .{
        .descriptor = u32Decl("7"),
        .name = "direct_value",
        .visibility = .public,
    }, .{ .validation = null });
    try out.addDeclaration(try context.emitChild(allocator, .member, .{
        .descriptor = u32Decl("9"),
        .name = "member_value",
        .visibility = .private,
    }));
    try out.addDeclaration(try context.emitChild(allocator, .node, zast.Declaration.Test{
        .body = .{ .statements = &.{.{ .assignment = .{
            .target = .{ .identifier = "_" },
            .value = .{ .identifier = "direct_value" },
        } }} },
    }));

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const second_finish_err = try expectErrorName(context.finishOwned(allocator));

    try support.printFmt(
        init,
        "// bounds: end={d} overflow={s} ident_end={d} eof_end={d} limits=ok\n" ++
            "// guards: root_decl={s} preflight={s} state={s}\n" ++
            "// mid_emit: err={s} state={s} retry={s}\n" ++
            "// finished: state={s} second_finish={s}\n",
        .{
            try AstContext.checkedEnd(10, 5, 100),
            overflow_err,
            try AstContext.checkedSourceEnd(10, 3, .identifier),
            try AstContext.checkedSourceEnd(10, 0, .eof),
            root_decl_err,
            preflight_err,
            @tagName(state_after_preflight),
            mid_emit_err,
            @tagName(poisoned.state),
            retry_err,
            @tagName(context.state),
            second_finish_err,
        },
    );
    try support.printOwned(init, &owned);
}
