//! Run with `zig build run-checked-lifecycle`.
//! Demonstrates `AstContext` checked lifecycle states (`LifecycleState`),
//! bounds guards (`checkedEnd`, `checkedSourceEnd`, `max_*` constants),
//! `addDeclaration` root protection, preflight preservation versus mid-emission
//! `.failed` poisoning, `OwnedAst` cleanup, and centralized `zast` error sets.
//!
//! Expected output:
//! ```zig
//! // bounds: end=15 overflow=IndexOverflow ident_end=15 eof_end=11
//! // guards: root_decl=InvalidRootNode preflight=EmptyIdentifier state=building
//! // mid_emit: err=MissingTokenSpelling state=failed retry=InvalidLifecycle
//! // finished: state=finalized second_finish=InvalidLifecycle
//! pub const answer: u32 = 42;
//! ```

const std = @import("std");
const zast = @import("zast");

const FailingEmitter = struct {
    pub fn emit(
        _: FailingEmitter,
        _: std.mem.Allocator,
        _: *zast.AstContext,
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

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // 1. Pure index and source bounds helpers guard `u32` limits and `.none` sentinels.
    const valid_end = try zast.AstContext.checkedEnd(10, 5, 100);
    const overflow_res: zast.IndexError!u32 = zast.AstContext.checkedEnd(
        zast.AstContext.max_node_count,
        1,
        zast.AstContext.max_node_count,
    );
    const overflow_err = try expectErrorName(overflow_res);
    const ident_end = try zast.AstContext.checkedSourceEnd(10, 3, .identifier);
    const eof_end = try zast.AstContext.checkedSourceEnd(10, 0, .eof);

    // 2. Checked initialization reserves node zero; guard and preflight errors keep `.building`.
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);

    const root_decl_err = try expectErrorName(context.addDeclaration(allocator, .root));
    const answer: zast.Declaration = .{
        .type_expression = .{ .identifier = "u32" },
        .value = .{ .integer_literal = "42" },
    };
    const preflight_err = try expectErrorName(context.emitChecked(allocator, answer, "", .public));
    const state_after_preflight = context.state;

    // 3. A mid-emission failure transitions `state` to `.failed` and blocks later operations.
    var poisoned = try zast.AstContext.init(allocator);
    defer poisoned.deinit(allocator);
    const mid_emit_err = try expectErrorName(
        poisoned.emitChecked(allocator, FailingEmitter{}, "broken", .public),
    );
    const state_after_mid_emit = poisoned.state;
    const retry_err = try expectErrorName(poisoned.finishOwned(allocator));

    // 4. Emit on the untouched context, transfer into `OwnedAst`, and verify `.finalized`.
    try context.emitChecked(allocator, answer, "answer", .public);
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);

    const state_after_finish = context.state;
    const second_finish_err = try expectErrorName(context.finishOwned(allocator));

    const summary = try std.fmt.allocPrint(
        allocator,
        "// bounds: end={d} overflow={s} ident_end={d} eof_end={d}\n" ++
            "// guards: root_decl={s} preflight={s} state={s}\n" ++
            "// mid_emit: err={s} state={s} retry={s}\n" ++
            "// finished: state={s} second_finish={s}\n",
        .{
            valid_end,
            overflow_err,
            ident_end,
            eof_end,
            root_decl_err,
            preflight_err,
            @tagName(state_after_preflight),
            mid_emit_err,
            @tagName(state_after_mid_emit),
            retry_err,
            @tagName(state_after_finish),
            second_finish_err,
        },
    );
    defer allocator.free(summary);
    try std.Io.File.stdout().writeStreamingAll(init.io, summary);

    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
