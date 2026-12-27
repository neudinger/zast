//! Opt-in stress, determinism, seeded property, and benchmark suite for `zast` (Gate B).
//!
//! Run verification tests with `zig build test-stress` (in `Debug` or `ReleaseSafe`) and
//! run measured performance baselines with `zig build bench` (`Debug`, `ReleaseSafe`, or
//! `ReleaseFast`). Passing `--emit-kernel` prints the generated 1,000-statement and Gate B
//! mixed-feature Zig module used by `build.zig` for compiled behavioral verification.
//!
//! Computational and constraint fixtures here are synthetic code-generation workloads used to
//! verify scaling, AST parity, determinism, and execution semantics — not a cryptographic
//! proof system.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const zast = @import("zast");
const dsl = @import("dsl.zig");
const helpers = @import("helpers.zig");
const Bld = dsl.Bld;

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Builder = zast.Builder;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Expression = zast.Expression;
const FunctionDeclaration = zast.FunctionDeclaration;
const Validation = zast.Validation;

const property_seed: u64 = 0x5a41_5354_5f30_3031;

/// Allocation-tracking wrapper delegating to any backing allocator (`std.testing.allocator`
/// in tests for leak detection, or `init.gpa` in benchmarks).
const CountingAllocator = struct {
    backing: Allocator,
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    alloc_count: usize = 0,

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn selfFrom(ctx: *anyopaque) *CountingAllocator {
        return @ptrCast(@alignCast(ctx));
    }
    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn recordSize(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            self.live_bytes += new_len - old_len;
            self.peak_bytes = @max(self.peak_bytes, self.live_bytes);
        } else self.live_bytes -= old_len - new_len;
    }
    fn alloc(ctx: *anyopaque, len: usize, align_val: Alignment, ret_addr: usize) ?[*]u8 {
        const self = selfFrom(ctx);
        const ptr = self.backing.rawAlloc(len, align_val, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.recordSize(0, len);
        return ptr;
    }
    fn resize(ctx: *anyopaque, mem: []u8, align_val: Alignment, len: usize, ret_addr: usize) bool {
        const self = selfFrom(ctx);
        if (!self.backing.rawResize(mem, align_val, len, ret_addr)) return false;
        self.recordSize(mem.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, align_val: Alignment, len: usize, ret_addr: usize) ?[*]u8 {
        const self = selfFrom(ctx);
        const ptr = self.backing.rawRemap(mem, align_val, len, ret_addr) orelse return null;
        self.recordSize(mem.len, len);
        return ptr;
    }
    fn free(ctx: *anyopaque, mem: []u8, align_val: Alignment, ret_addr: usize) void {
        const self = selfFrom(ctx);
        self.backing.rawFree(mem, align_val, ret_addr);
        self.live_bytes -= mem.len;
    }
};

const RunMetrics = struct {
    build_emit_ns: u64 = 0,
    render_ns: u64 = 0,
    astgen_ns: u64 = 0,
    node_count: usize = 0,
    token_count: usize = 0,
    extra_count: usize = 0,
    rendered_bytes: usize = 0,
    peak_bytes: usize = 0,
    alloc_count: usize = 0,
};

const WorkloadKind = union(enum) {
    straight_line: usize,
    wide: usize,
    deep_left: usize,
    deep_right: usize,
    diamond_dag: usize,
    gate_b_mixed,
};

fn elapsedNanos(io: std.Io, start: std.Io.Timestamp) u64 {
    const raw = start.untilNow(io, .boot).toNanoseconds();
    return if (raw <= 0) 0 else @intCast(raw);
}

/// Emit `statement_count` straight-line statements (`pair_count = statement_count / 2` pairs
/// of `const step_k = ...; constraints[k] = ...;`) into `context`.
fn emitStraightLineEvaluator(
    alloc: Allocator,
    ctx: *AstContext,
    func_name: []const u8,
    statement_count: usize,
) !void {
    std.debug.assert(statement_count >= 2 and statement_count % 2 == 0);
    const pair_count = statement_count / 2;
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const ops: Bld = .{ .builder = &bld };

    const field_ty = try bld.ident("Field");
    const state_id = try bld.ident("state");
    const out_id = try bld.ident("constraints");
    const field_add = try ops.field(field_ty, "add");
    const field_sub = try ops.field(field_ty, "sub");
    const field_mul = try ops.field(field_ty, "mul");
    const field_from = try ops.field(field_ty, "fromInt");

    var slots: [8]*const Expression = undefined;
    for (&slots, 0..) |*slot, lane| slot.* = try ops.index(state_id, try bld.uint(lane));

    const stmts = try alloc.alloc(Block.Statement, statement_count);
    defer alloc.free(stmts);
    var prev = slots[0];
    for (0..pair_count) |pair_idx| {
        const step_name = try bld.freshName("step");
        const prod = try ops.call(field_mul, &.{ prev.*, slots[pair_idx % 8].* });
        const bias = try ops.call(field_from, &.{(try bld.uint(pair_idx + 1)).*});
        const next_val = try ops.call(field_add, &.{ prod.*, bias.* });
        stmts[pair_idx * 2] = try ops.declStmt(.constant, step_name, null, next_val.*);

        const step_ref = try bld.identRaw(step_name);
        const out_slot = try ops.index(out_id, try bld.uint(pair_idx));
        const next_slot = slots[(pair_idx + 1) % 8];
        const residual = try ops.call(field_sub, &.{ step_ref.*, next_slot.* });
        stmts[pair_idx * 2 + 1] = try ops.setStmt(out_slot.*, residual.*);
        prev = step_ref;
    }

    const state_ty = try ops.ptrType(.{
        .kind = .single,
        .child_type = try ops.arrType(8, field_ty),
        .is_const = true,
    });
    const out_ty = try ops.ptrType(.{
        .kind = .single,
        .child_type = try ops.arrType(pair_count, field_ty),
    });
    const func_desc = try bld.create(FunctionDeclaration, .{
        .modifier = .@"inline",
        .parameters = &.{
            Bld.param("Field", (try bld.identRaw("type")).*, .@"comptime"),
            Bld.param("state", state_ty.*, .@"noalias"),
            Bld.param("constraints", out_ty.*, .@"noalias"),
        },
        .body = .{ .statements = stmts },
    });
    try ctx.emitChecked(alloc, func_desc, func_name, .public);
}

/// Emit a wide struct initializer (`width` fields) and wide call (`width` arguments).
fn emitWideConstructs(alloc: Allocator, ctx: *AstContext, width: usize) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const ops: Bld = .{ .builder = &bld };

    const fields = try alloc.alloc(Expression.InitializerField, width);
    defer alloc.free(fields);
    const args = try alloc.alloc(Expression, width);
    defer alloc.free(args);
    for (0..width) |idx| {
        const val = (try bld.uint(idx)).*;
        fields[idx] = .{ .name = try bld.freshName("slot"), .value = val };
        args[idx] = val;
    }

    const wide_init: Expression.Initializer = .{ .entries = .{ .fields = fields } };
    const init_decl = try bld.create(Declaration, .{
        .value = (try bld.expr(.initializer, &wide_init)).*,
    });
    try ctx.emitChecked(alloc, init_decl, "wide_struct", .public);

    const call_expr = try ops.call(try bld.ident("sink"), args);
    const wide_func = try bld.create(FunctionDeclaration, .{
        .parameters = &.{Bld.param("sink", null, .none)},
        .body = .{ .statements = &.{try ops.setStmt((try bld.identRaw("_")).*, call_expr.*)} },
    });
    try ctx.emitChecked(alloc, wide_func, "wideCall", .public);
}

/// Emit a deep binary expression chain (`depth` operators) inside `deepExpr`.
fn emitDeepExpression(
    alloc: Allocator,
    ctx: *AstContext,
    depth: usize,
    associate_right: bool,
    opts: Validation.Options,
    diag_out: ?*?Validation.Diagnostic,
) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const ops: Bld = .{ .builder = &bld };

    const word_ty = try bld.identRaw("u64");
    const one_lit = try bld.uint(1);
    var cur = try bld.ident("seed");
    for (0..depth) |_| {
        cur = if (associate_right)
            try ops.bin(.add_wrap, one_lit, cur)
        else
            try ops.bin(.add_wrap, cur, one_lit);
    }
    const func_desc = try bld.create(FunctionDeclaration, .{
        .parameters = &.{Bld.param("seed", word_ty.*, .none)},
        .return_type = word_ty.*,
        .body = .{ .statements = &.{try ops.retStmt(cur)} },
    });
    const item = .{ .descriptor = func_desc, .name = "deepExpr", .visibility = .public };
    try ctx.emitRoot(alloc, .decl, item, .{ .validation = opts, .diagnostic = diag_out });
}

/// Build a borrowed binary diamond DAG of `levels` tiers (`levels + 1` unique expressions,
/// `2^(levels + 1) - 1` expanded expression nodes). Caller frees returned slice.
fn allocDiamondDag(alloc: Allocator, levels: usize) ![]Expression {
    const nodes = try alloc.alloc(Expression, levels + 1);
    nodes[0] = dsl.one;
    for (1..levels + 1) |lvl| nodes[lvl] = .{ .binary = .{
        .operator = .add_wrap,
        .left = &nodes[lvl - 1],
        .right = &nodes[lvl - 1],
    } };
    return nodes;
}

/// Emit the Gate B mixed-feature module: `PacketTag` (`packed struct(u64)`), wide 64/256-bit
/// hex constants, and `evaluateGateBKernel` (`inline fn`, `noalias`, `!T`, `comptime`,
/// `defer`/`errdefer`, `orelse`, `catch`, `for`, `inline for`, `switch` range, labeled block,
/// compound assignment, and `NameScope` collision skipping).
fn emitGateBMixedModule(alloc: Allocator, ctx: *AstContext) !void {
    var bld = Builder.init(alloc);
    defer bld.deinit();
    const ops: Bld = .{ .builder = &bld };

    const wide64_ty = try bld.identRaw("u64");
    const packet_tag = try bld.create(zast.Container, dsl.packedStruct(wide64_ty.*, &.{
        dsl.fieldMem("version", (try bld.identRaw("u8")).*, null),
        dsl.fieldMem("flags", (try bld.identRaw("u16")).*, null),
        dsl.fieldMem("nonce", (try bld.identRaw("u40")).*, null),
    }));
    const goldilocks = try bld.create(Declaration, .{
        .type_expression = wide64_ty.*,
        .value = (try bld.uintHex(0xffffffff00000001)).*,
    });
    const mod_256 = try bld.create(Declaration, .{
        .type_expression = (try bld.identRaw("u256")).*,
        .value = (try bld.bigUintHex(
            "0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001",
        )).*,
    });
    try ctx.emitChecked(alloc, packet_tag, "PacketTag", .public);
    try ctx.emitChecked(alloc, goldilocks, "PRIME_GOLDILOCKS", .public);
    try ctx.emitChecked(alloc, mod_256, "MODULUS_256", .public);

    _ = try bld.reserveName("acc_0");
    _ = try bld.scope.reserveRaw(bld.allocator(), "@\"acc_1\"");
    const acc_name = try bld.freshName("acc");
    std.debug.assert(std.mem.eql(u8, acc_name, "acc_2"));

    const field_ty = try bld.ident("Field");
    const row_arr = try ops.arrType(4, field_ty);
    const const_rows = try ops.ptrType(.{
        .kind = .{ .slice = null },
        .child_type = row_arr,
        .is_const = true,
    });
    const out_rows_ty = try ops.ptrType(.{ .kind = .{ .slice = null }, .child_type = row_arr });
    const step_ptr_ty = try ops.ptrType(.{
        .kind = .single,
        .child_type = try bld.identRaw("usize"),
    });
    const step_deref = try ops.deref(try bld.ident("step_count"));
    const zero_lit = try bld.uint(0);
    const one_lit = try bld.uint(1);
    const three_lit = try bld.uint(3);

    const field_add = try ops.field(field_ty, "add");
    const field_mul = try ops.field(field_ty, "mul");
    const cur_row = try bld.ident("cur");
    const next_row = try bld.ident("nxt");
    const col_idx = try bld.ident("col_idx");
    const scale_id = try bld.ident("scale");
    const acc_id = try bld.identRaw(acc_name);
    const mode_id = try bld.ident("mode_term");
    const cur_last = try ops.index(cur_row, three_lit);
    const out_deref = try ops.deref(try bld.ident("row_out"));

    const diff_call = try ops.call(try ops.field(field_ty, "sub"), &.{
        (try ops.index(next_row, col_idx)).*,
        (try ops.index(cur_row, col_idx)).*,
    });
    const scaled_diff = try ops.call(field_mul, &.{ (try bld.ident("diff")).*, scale_id.* });
    const lane_loop = try bld.stmt(.@"for", .{
        .is_inline = true,
        .inputs = &.{dsl.rangeInput(zero_lit.*, three_lit.*)},
        .captures = &.{dsl.cap("col_idx", false)},
        .body = try ops.blockBody(&.{
            try ops.declStmt(.constant, "diff", null, diff_call.*),
            try ops.setStmt((try ops.index(out_deref, col_idx)).*, scaled_diff.*),
        }),
    });

    const term_break: Block.Jump = .{
        .label = "term_blk",
        .value = (try ops.call(field_mul, &.{ (try bld.ident("base")).*, scale_id.* })).*,
    };
    const base_sum = try ops.call(field_add, &.{ cur_last.*, scale_id.* });
    const term_blk: Block = .{
        .label = "term_blk",
        .statements = &.{
            try ops.declStmt(.constant, "base", null, base_sum.*),
            try bld.stmt(.expression, .{ .@"break" = &term_break }),
        },
    };
    const tag_ver = try ops.builtinCall("@as", &.{
        (try bld.identRaw("u32")).*,
        (try ops.field(try bld.ident("tag"), "version")).*,
    });
    const mode_zero = try ops.call(try ops.field(field_ty, "fromInt"), &.{tag_ver.*});
    const checked_call = try ops.call(try ops.field(field_ty, "checkedStep"), &.{
        cur_last.*,
        (try ops.index(next_row, three_lit)).*,
    });
    const mode_else = try bld.expr(.@"catch", .{
        .left = checked_call,
        .capture = "err",
        .right = try bld.expr(.@"return", try bld.ident("err")),
    });
    const mode_sw = try bld.expr(.@"switch", &.{
        .condition = try ops.bin(.mod, try bld.ident("row_idx"), try bld.uint(4)),
        .prongs = &.{
            .{ .items = &.{.{ .expression = zero_lit.* }}, .body = try ops.exprBody(mode_zero.*) },
            .{
                .items = &.{.{ .range = .{ .start = one_lit.*, .end = (try bld.uint(2)).* } }},
                .body = try ops.exprBody((try bld.expr(.block, &term_blk)).*),
            },
            .{ .items = null, .body = try ops.exprBody(mode_else.*) },
        },
    });

    const out_last = try ops.index(out_deref, three_lit);
    const acc_next = try ops.call(field_add, &.{ acc_id.*, mode_id.* });
    const row_loop = try bld.stmt(.@"for", .{
        .inputs = &.{
            .{ .expression = (try bld.ident("trace_cur")).* },
            .{ .expression = (try bld.ident("trace_next")).* },
            .{ .expression = (try bld.ident("out")).* },
            dsl.rangeInput(zero_lit.*, null),
        },
        .captures = &.{
            dsl.cap("cur", false),    dsl.cap("nxt", false),
            dsl.cap("row_out", true), dsl.cap("row_idx", false),
        },
        .body = try ops.blockBody(&.{
            lane_loop,
            try ops.declStmt(.constant, "mode_term", null, mode_sw.*),
            try ops.setStmt(out_last.*, mode_id.*),
            try ops.setStmt(acc_id.*, acc_next.*),
        }),
    });

    const field_sz = try ops.builtinCall("@sizeOf", &.{field_ty.*});
    const size_check = try bld.stmt(.@"if", .{
        .condition = try ops.bin(.equal_equal, field_sz, zero_lit),
        .then_body = try ops.exprBody((try ops.builtinCall(
            "@compileError",
            &.{(try bld.string("invalid field")).*},
        )).*),
    });
    const default_scale = try ops.bin(
        .@"orelse",
        try bld.ident("maybe_scale"),
        try ops.field(field_ty, "one"),
    );
    const step_inc = try ops.assignStmt(.add_wrap, step_deref.*, one_lit.*);
    const step_err = try ops.assignStmt(.add_wrap, step_deref.*, (try bld.uint(100)).*);
    const kernel_fn = try bld.create(FunctionDeclaration, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
        .parameters = &.{
            Bld.param("Field", (try bld.identRaw("type")).*, .@"comptime"),
            Bld.param("trace_cur", const_rows.*, .@"noalias"),
            Bld.param("trace_next", const_rows.*, .@"noalias"),
            Bld.param("out", out_rows_ty.*, .@"noalias"),
            Bld.param("tag", (try bld.ident("PacketTag")).*, .none),
            Bld.param("maybe_scale", (try ops.optType(field_ty)).*, .none),
            Bld.param("step_count", step_ptr_ty.*, .none),
        },
        .return_type = field_ty.*,
        .body = .{ .statements = &.{
            try bld.stmt(.@"comptime", try ops.blockBody(&.{size_check})),
            try bld.stmt(.@"defer", try ops.stmtBody(step_inc)),
            try bld.stmt(.@"errdefer", try ops.stmtBody(step_err)),
            try ops.declStmt(.constant, "scale", null, default_scale.*),
            try ops.declStmt(.variable, acc_name, field_ty.*, (try ops.field(field_ty, "zero")).*),
            row_loop,
            try ops.retStmt(acc_id),
        } },
    });
    try ctx.emitChecked(alloc, kernel_fn, "evaluateGateBKernel", .public);
}

fn emitCompiledStressKernel(alloc: Allocator, counts_out: ?*[3]usize) ![]u8 {
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try emitGateBMixedModule(alloc, &ctx);
    try emitStraightLineEvaluator(alloc, &ctx, "evaluateStraightLine1000", 1_000);
    var owned = try ctx.finishOwned(alloc);
    defer owned.deinit(alloc);
    if (counts_out) |slot|
        slot.* = .{ owned.tree.nodes.len, owned.tree.tokens.len, owned.tree.extra_data.len };
    return owned.renderAlloc(alloc);
}

fn emitWorkload(alloc: Allocator, ctx: *AstContext, kind: WorkloadKind) !void {
    switch (kind) {
        .straight_line => |cnt| try emitStraightLineEvaluator(
            alloc,
            ctx,
            "evaluateStraightLine",
            cnt,
        ),
        .wide => |width| try emitWideConstructs(alloc, ctx, width),
        .deep_left => |depth| try emitDeepExpression(alloc, ctx, depth, false, .{}, null),
        .deep_right => |depth| try emitDeepExpression(alloc, ctx, depth, true, .{}, null),
        .diamond_dag => |levels| {
            const nodes = try allocDiamondDag(alloc, levels);
            defer alloc.free(nodes);
            const decl: Declaration = .{ .value = nodes[levels] };
            try ctx.emitChecked(alloc, &decl, "diamond", .public);
        },
        .gate_b_mixed => try emitGateBMixedModule(alloc, ctx),
    }
}

fn measureWorkload(backing: Allocator, io: std.Io, kind: WorkloadKind, astgen: bool) !RunMetrics {
    var counting: CountingAllocator = .{ .backing = backing };
    const alloc = counting.allocator();
    var metrics: RunMetrics = .{};
    {
        const emit_start = std.Io.Clock.boot.now(io);
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        try emitWorkload(alloc, &ctx, kind);
        var owned = try ctx.finishOwned(alloc);
        defer owned.deinit(alloc);
        metrics.build_emit_ns = elapsedNanos(io, emit_start);
        metrics.node_count = owned.tree.nodes.len;
        metrics.token_count = owned.tree.tokens.len;
        metrics.extra_count = owned.tree.extra_data.len;

        const render_start = std.Io.Clock.boot.now(io);
        const rendered = try owned.renderAlloc(alloc);
        defer alloc.free(rendered);
        metrics.render_ns = elapsedNanos(io, render_start);
        metrics.rendered_bytes = rendered.len;

        if (astgen) {
            const astgen_start = std.Io.Clock.boot.now(io);
            var parsed = try helpers.parseActual(backing, rendered);
            defer parsed.deinit(backing);
            try helpers.expectAstGenCleanTree(backing, parsed.tree);
            metrics.astgen_ns = elapsedNanos(io, astgen_start);
        }
    }
    if (counting.live_bytes != 0) return error.MemoryLeakDetected;
    metrics.peak_bytes = counting.peak_bytes;
    metrics.alloc_count = counting.alloc_count;
    return metrics;
}

fn writeDuration(writer: *std.Io.Writer, nanos: u64) !void {
    if (nanos >= std.time.ns_per_ms) {
        const millis = nanos / std.time.ns_per_ms;
        try writer.print("{d}.{d:0>2} ms", .{ millis, (nanos % std.time.ns_per_ms) / 10_000 });
    } else {
        const micros = nanos / std.time.ns_per_us;
        try writer.print("{d}.{d:0>1} us", .{ micros, (nanos % std.time.ns_per_us) / 100 });
    }
}

fn benchWorkload(alloc: Allocator, io: std.Io, kind: WorkloadKind) !RunMetrics {
    const sample_count = 3;
    _ = try measureWorkload(alloc, io, kind, false);
    var samples: [3][sample_count]u64 = undefined;
    var last: RunMetrics = .{};
    for (0..sample_count) |idx| {
        last = try measureWorkload(alloc, io, kind, true);
        samples[0][idx] = last.build_emit_ns;
        samples[1][idx] = last.render_ns;
        samples[2][idx] = last.astgen_ns;
    }
    for (&samples) |*series| std.mem.sort(u64, series, {}, std.sort.asc(u64));
    last.build_emit_ns = samples[0][sample_count / 2];
    last.render_ns = samples[1][sample_count / 2];
    last.astgen_ns = samples[2][sample_count / 2];
    return last;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_iter.deinit();
    _ = args_iter.next();

    if (args_iter.next()) |first_arg| {
        if (!std.mem.eql(u8, first_arg, "--emit-kernel")) return error.UnknownArgument;
        const rendered = try emitCompiledStressKernel(alloc, null);
        defer alloc.free(rendered);
        return std.Io.File.stdout().writeStreamingAll(init.io, rendered);
    }

    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    const writer = &output.writer;
    try writer.print(
        "# zast benchmark ({s}, {s}-{s}, {s})\n\n" ++
            "| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs " ++
            "| Build+Emit | Render | Parse+AstGen |\n" ++
            "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n",
        .{
            builtin.zig_version_string,
            @tagName(builtin.cpu.arch),
            @tagName(builtin.os.tag),
            @tagName(builtin.mode),
        },
    );

    const rows = [_]struct { []const u8, WorkloadKind }{
        .{ "straight-line 100", .{ .straight_line = 100 } },
        .{ "straight-line 1,000", .{ .straight_line = 1_000 } },
        .{ "straight-line 10,000", .{ .straight_line = 10_000 } },
        .{ "wide call+init 100", .{ .wide = 100 } },
        .{ "wide call+init 1,000", .{ .wide = 1_000 } },
        .{ "deep left-expr 64", .{ .deep_left = 64 } },
        .{ "deep left-expr 256", .{ .deep_left = 256 } },
        .{ "deep right-expr 256", .{ .deep_right = 256 } },
        .{ "shared diamond DAG (8)", .{ .diamond_dag = 8 } },
        .{ "Gate B mixed kernel", .gate_b_mixed },
    };
    for (rows) |row| {
        const metrics = try benchWorkload(alloc, init.io, row[1]);
        try writer.print("| {s} | {d} | {d} | {d} | {d} | {d}.{d} | {d} | ", .{
            row[0],
            metrics.node_count,
            metrics.token_count,
            metrics.extra_count,
            metrics.rendered_bytes,
            metrics.peak_bytes / 1024,
            ((metrics.peak_bytes % 1024) * 10) / 1024,
            metrics.alloc_count,
        });
        const times = [_]u64{ metrics.build_emit_ns, metrics.render_ns, metrics.astgen_ns };
        for (times, 0..) |dur, pos| {
            if (pos != 0) try writer.writeAll(" | ");
            try writeDuration(writer, dur);
        }
        try writer.writeAll(" |\n");
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, output.written());
}

// ---------------------------------------------------------------------------
// Seeded bounded property generator (used by test-stress)
// ---------------------------------------------------------------------------

const PropertyGenerator = struct {
    builder: *Builder,
    random: std.Random,
    vars: []const *const Expression,
    label_counter: usize = 0,

    const PropError = Allocator.Error || zast.Error;
    const bin_ops = std.meta.tags(Expression.BinaryOperator);
    const unary_ops = std.meta.tags(Expression.UnaryOperator);
    const compound_ops = std.meta.tags(Block.CompoundAssignOperator);

    fn pick(self: *PropertyGenerator, items: anytype) std.meta.Elem(@TypeOf(items)) {
        return items[self.random.uintLessThan(usize, items.len)];
    }
    fn subExpr(self: *PropertyGenerator, depth: usize) PropError!*const Expression {
        return self.genExpr(depth - 1, false);
    }
    fn subVal(self: *PropertyGenerator, depth: usize) PropError!Expression {
        return (try self.subExpr(depth)).*;
    }
    fn exprVal(self: *PropertyGenerator, depth: usize, ctrl: bool) PropError!Expression {
        return (try self.genExpr(depth, ctrl)).*;
    }
    fn uintVal(self: *PropertyGenerator, val: usize) PropError!Expression {
        return (try self.builder.uint(val)).*;
    }
    fn bldOps(self: *const PropertyGenerator) Bld {
        return .{ .builder = self.builder };
    }
    fn subBody(self: *PropertyGenerator, depth: usize) PropError!ControlFlow.Body {
        return self.bldOps().exprBody(try self.subVal(depth));
    }
    fn oneStmtBody(self: *PropertyGenerator, depth: usize) PropError!ControlFlow.Body {
        return self.bldOps().blockBody(&.{try self.genStmt(depth)});
    }
    fn prong(
        items: ?[]const ControlFlow.SwitchCaseItem,
        body: ControlFlow.Body,
    ) ControlFlow.SwitchProng {
        return .{ .items = items, .body = body };
    }
    fn genLeaf(self: *PropertyGenerator) PropError!*const Expression {
        return switch (self.random.uintLessThan(u8, 8)) {
            0, 1, 2 => self.pick(self.vars),
            3 => self.builder.uint(self.random.uintLessThan(u32, 1_000)),
            4 => self.builder.uintHex(self.random.uintLessThan(u32, 0xffff)),
            5 => Builder.boolean(self.random.boolean()),
            6 => self.builder.enumLit("tag_val"),
            else => self.builder.string("sample"),
        };
    }

    fn genExpr(
        self: *PropertyGenerator,
        depth: usize,
        allow_ctrl: bool,
    ) PropError!*const Expression {
        if (depth == 0) return self.genLeaf();
        const bld = self.builder;
        const ops = self.bldOps();
        const bound: u8 = if (allow_ctrl) 14 else 11;
        return switch (self.random.uintLessThan(u8, bound)) {
            0, 1 => self.genLeaf(),
            2, 3 => ops.bin(
                self.pick(bin_ops),
                try self.genExpr(depth - 1, allow_ctrl),
                try self.genExpr(depth - 1, allow_ctrl),
            ),
            4 => bld.expr(.unary, .{
                .operator = self.pick(unary_ops),
                .operand = try self.subExpr(depth),
            }),
            5 => ops.bin(
                .@"orelse",
                try self.subExpr(depth),
                try self.genExpr(depth - 1, allow_ctrl),
            ),
            6 => bld.expr(.@"catch", .{
                .left = try self.subExpr(depth),
                .capture = if (self.random.boolean()) "err" else null,
                .right = try self.genExpr(depth - 1, allow_ctrl),
            }),
            7 => suffix_blk: {
                const base = try self.subExpr(depth);
                break :suffix_blk switch (self.random.uintLessThan(u8, 5)) {
                    0 => ops.field(base, "member"),
                    1 => ops.index(base, try self.subExpr(depth)),
                    2 => ops.slice(
                        base,
                        try self.subExpr(depth),
                        if (self.random.boolean()) try self.subExpr(depth) else null,
                        null,
                    ),
                    3 => ops.deref(base),
                    else => ops.unwrap(base),
                };
            },
            8 => call_blk: {
                const callee = try self.subExpr(depth);
                const arg_count = self.random.uintLessThan(usize, 4);
                var arg_buf: [3]Expression = undefined;
                for (arg_buf[0..arg_count]) |*slot|
                    slot.* = try self.exprVal(depth - 1, allow_ctrl);
                break :call_blk ops.call(callee, arg_buf[0..arg_count]);
            },
            9 => bld.expr(.initializer, &.{
                .entries = .{ .fields = &.{
                    .{ .name = "first", .value = try self.subVal(depth) },
                    .{ .name = "second", .value = try self.subVal(depth) },
                } },
                .trailing_comma = self.random.boolean(),
            }),
            10 => bld.expr(.initializer, &.{
                .entries = .{ .elements = &.{ try self.subVal(depth), try self.subVal(depth) } },
                .trailing_comma = self.random.boolean(),
            }),
            11 => bld.expr(.@"if", &.{
                .condition = try self.subExpr(depth),
                .then_expression = try self.subExpr(depth),
                .else_expression = try self.subExpr(depth),
            }),
            12 => bld.expr(.@"switch", &.{
                .condition = try self.subExpr(depth),
                .prongs = &.{
                    prong(&.{.{ .expression = try self.uintVal(0) }}, try self.subBody(depth)),
                    prong(
                        &.{.{ .range = .{
                            .start = try self.uintVal(1),
                            .end = try self.uintVal(4),
                        } }},
                        try self.subBody(depth),
                    ),
                    prong(null, try self.subBody(depth)),
                },
                .trailing_comma = self.random.boolean(),
            }),
            else => labeled_expr_blk: {
                var buf: [32]u8 = undefined;
                const label = std.fmt.bufPrint(&buf, "prop_{d}_blk", .{self.label_counter}) catch
                    unreachable;
                self.label_counter += 1;
                const jump: Block.Jump = .{ .label = label, .value = try self.subVal(depth) };
                break :labeled_expr_blk bld.expr(.block, &.{
                    .label = label,
                    .statements = &.{try bld.stmt(.expression, .{ .@"break" = &jump })},
                });
            },
        };
    }

    fn genStmt(self: *PropertyGenerator, depth: usize) PropError!Block.Statement {
        const bld = self.builder;
        const ops = self.bldOps();
        const next_depth = if (depth > 0) depth - 1 else 0;
        const limit: u8 = if (depth == 0) 4 else 10;
        return switch (self.random.uintLessThan(u8, limit)) {
            0 => ops.declStmt(
                if (self.random.boolean()) .constant else .variable,
                try bld.freshName("local"),
                null,
                try self.exprVal(next_depth, true),
            ),
            1 => ops.setStmt(self.pick(self.vars).*, try self.exprVal(next_depth, true)),
            2 => ops.assignStmt(
                self.pick(compound_ops),
                self.pick(self.vars).*,
                try self.exprVal(next_depth, true),
            ),
            3 => bld.stmt(.expression, try self.exprVal(next_depth, true)),
            4 => bld.stmt(.@"if", .{
                .condition = try self.genExpr(next_depth, false),
                .then_body = try self.oneStmtBody(next_depth),
                .else_branch = if (self.random.boolean())
                    .{ .body = try self.oneStmtBody(next_depth) }
                else
                    null,
            }),
            5 => bld.stmt(.@"for", .{
                .inputs = &.{
                    .{ .expression = self.pick(self.vars).* },
                    dsl.rangeInput(try self.uintVal(0), null),
                },
                .captures = &.{
                    dsl.cap(try bld.freshName("item"), false),
                    dsl.cap(try bld.freshName("idx"), false),
                },
                .body = try self.oneStmtBody(next_depth),
            }),
            6 => while_blk: {
                const cont_expr: ControlFlow.ContinueExpression = .{ .assignment = .{
                    .operator = .add_wrap,
                    .target = self.pick(self.vars).*,
                    .value = try self.uintVal(1),
                } };
                break :while_blk bld.stmt(.@"while", .{
                    .condition = try self.genExpr(next_depth, false),
                    .continue_expression = if (self.random.boolean()) &cont_expr else null,
                    .body = try self.oneStmtBody(next_depth),
                });
            },
            7 => bld.stmt(.expression, .{ .@"switch" = &.{
                .condition = try self.genExpr(next_depth, false),
                .prongs = &.{
                    prong(
                        &.{.{ .expression = try self.uintVal(0) }},
                        try self.oneStmtBody(next_depth),
                    ),
                    prong(null, try self.oneStmtBody(next_depth)),
                },
            } }),
            8 => bld.stmt(.@"defer", try self.oneStmtBody(next_depth)),
            else => bld.stmt(.@"comptime", try self.oneStmtBody(next_depth)),
        };
    }
};

// ---------------------------------------------------------------------------
// Stress, determinism, limit, property, OOM, and compiled behavioral tests
// ---------------------------------------------------------------------------

fn verifyRenderedTree(
    render_alloc: Allocator,
    check_alloc: Allocator,
    owned: *const AstContext.OwnedAst,
    check_constructed: bool,
    check_roundtrip: bool,
    check_astgen: bool,
) !usize {
    if (check_constructed) try helpers.verifyConstructedAst(check_alloc, &owned.tree);
    const rendered = try owned.renderAlloc(render_alloc);
    defer render_alloc.free(rendered);
    var parsed = try helpers.parseActual(check_alloc, rendered);
    defer parsed.deinit(check_alloc);
    if (check_roundtrip) try helpers.compareNormalizedAst(check_alloc, &owned.tree, &parsed.tree);
    if (check_astgen) try helpers.expectAstGenCleanTree(check_alloc, parsed.tree);
    return rendered.len;
}

fn runCheckedWorkload(
    alloc: Allocator,
    kind: WorkloadKind,
    check_constructed: bool,
    check_roundtrip: bool,
) !RunMetrics {
    var counting: CountingAllocator = .{ .backing = alloc };
    const tracked = counting.allocator();
    var metrics: RunMetrics = .{};
    {
        var ctx = try AstContext.init(tracked);
        defer ctx.deinit(tracked);
        try emitWorkload(tracked, &ctx, kind);
        var owned = try ctx.finishOwned(tracked);
        defer owned.deinit(tracked);
        metrics = .{
            .node_count = owned.tree.nodes.len,
            .token_count = owned.tree.tokens.len,
            .extra_count = owned.tree.extra_data.len,
            .rendered_bytes = try verifyRenderedTree(
                tracked,
                alloc,
                &owned,
                check_constructed,
                check_roundtrip,
                true,
            ),
            .peak_bytes = counting.peak_bytes,
        };
    }
    try testing.expectEqual(@as(usize, 0), counting.live_bytes);
    return metrics;
}

fn expectRejected(
    expected_code: Validation.Code,
    diag: ?Validation.Diagnostic,
    ctx: *const AstContext,
    require_path: bool,
) !void {
    try testing.expect(diag != null);
    try testing.expectEqual(expected_code, diag.?.code);
    if (require_path) try testing.expect(diag.?.path.len > 0);
    try helpers.expectUntouchedContext(ctx);
}

test "straight-line evaluators scale linearly from 100 to 1,000 to 10,000 statements" {
    const alloc = testing.allocator;
    var stats: [3]RunMetrics = undefined;
    for ([_]usize{ 100, 1_000, 10_000 }, 0..) |count, idx|
        stats[idx] = try runCheckedWorkload(alloc, .{ .straight_line = count }, true, true);
    try testing.expectEqual(
        (stats[1].node_count - stats[0].node_count) * 10,
        stats[2].node_count - stats[1].node_count,
    );
    try testing.expectEqual(
        (stats[1].token_count - stats[0].token_count) * 10,
        stats[2].token_count - stats[1].token_count,
    );
    try testing.expect(stats[2].peak_bytes <= stats[1].peak_bytes * 16);
}

test "wide call arguments and struct initializers succeed at 100 and 1,000 items" {
    for ([_]usize{ 100, 1_000 }) |width|
        _ = try runCheckedWorkload(testing.allocator, .{ .wide = width }, true, false);
}

test "deep expression trees succeed at 64 and 256 and fail closed past max_depth" {
    const alloc = testing.allocator;
    for ([_]struct { WorkloadKind, bool }{
        .{ .{ .deep_left = 64 }, true },    .{ .{ .deep_left = 256 }, true },
        .{ .{ .deep_right = 64 }, true },   .{ .{ .deep_right = 120 }, true },
        .{ .{ .deep_right = 256 }, false },
    }) |case| _ = try runCheckedWorkload(alloc, case[0], case[1], false);

    for ([_]struct { usize, Validation.Options }{
        .{ 40, .{ .max_depth = 32 } },
        .{ 520, .{} },
    }) |case| {
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        var diag: ?Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        const res = emitDeepExpression(alloc, &ctx, case[0], false, case[1], &diag);
        try testing.expectError(error.DepthLimitExceeded, res);
        try expectRejected(.depth_limit_exceeded, diag, &ctx, true);
    }
}

test "shared DAG emits bounded diamond and rejects exponential diamond via NodeBudgetExceeded" {
    const alloc = testing.allocator;
    {
        const nodes = try allocDiamondDag(alloc, 8);
        defer alloc.free(nodes);
        const decl: Declaration = .{ .value = nodes[8] };
        const report = try Validation.validate(
            alloc,
            .{ .declaration = &decl },
            .{ .declaration_name = "diamond" },
            null,
        );
        try testing.expect(report.unique_nodes < 16);
        try testing.expect(report.estimated_emitted_nodes >= 511);
        _ = try runCheckedWorkload(alloc, .{ .diamond_dag = 8 }, true, false);
    }

    for ([_]struct { usize, Validation.Options }{
        .{ 8, .{ .max_emitted_nodes = 100 } },
        .{ 25, .{} },
    }) |case| {
        const nodes = try allocDiamondDag(alloc, case[0]);
        defer alloc.free(nodes);
        const decl: Declaration = .{ .value = nodes[case[0]] };
        var ctx = try AstContext.init(alloc);
        defer ctx.deinit(alloc);
        var diag: ?Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        const item = .{ .descriptor = &decl, .name = "diamond", .visibility = .public };
        const opts: AstContext.EmitOptions = .{ .validation = case[1], .diagnostic = &diag };
        try testing.expectError(error.NodeBudgetExceeded, ctx.emitRoot(alloc, .decl, item, opts));
        try expectRejected(.node_budget_exceeded, diag, &ctx, false);
    }
}

test "byte-for-byte determinism holds across fresh arenas and heap-address perturbation" {
    const alloc = testing.allocator;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const pad_sizes = [_]usize{ 64, 512, 4_096, 16_384 };

    var rendered_runs: [3][]u8 = undefined;
    var digests: [3][Sha256.digest_length]u8 = undefined;
    var counts: [3][3]usize = undefined;
    var initialized: usize = 0;
    defer for (rendered_runs[0..initialized]) |slice| alloc.free(slice);

    for (0..3) |run_idx| {
        var pads: [pad_sizes.len]?[]u8 = @splat(null);
        defer for (pads) |maybe_buf| if (maybe_buf) |buf| alloc.free(buf);
        if (run_idx == 1) {
            for (pad_sizes, &pads) |pad_len, *slot| slot.* = try alloc.alloc(u8, pad_len);
        }
        rendered_runs[run_idx] = try emitCompiledStressKernel(alloc, &counts[run_idx]);
        initialized += 1;
        Sha256.hash(rendered_runs[run_idx], &digests[run_idx], .{});
    }
    for (1..3) |run_idx| {
        try testing.expectEqualSlices(usize, &counts[0], &counts[run_idx]);
        try testing.expectEqualSlices(u8, &digests[0], &digests[run_idx]);
        try testing.expectEqualStrings(rendered_runs[0], rendered_runs[run_idx]);
    }
}

test "seeded bounded property generator preserves parser and format AST parity" {
    const alloc = testing.allocator;
    var prng = std.Random.DefaultPrng.init(property_seed);
    const random = prng.random();

    for (0..128) |case_idx| {
        errdefer std.debug.print(
            "property failure: seed=0x{x}, case={d}\n",
            .{ property_seed, case_idx },
        );

        var bld = Builder.init(alloc);
        defer bld.deinit();
        const vars = [_]*const Expression{
            try bld.ident("alpha"), try bld.ident("beta"), try bld.ident("gamma"),
        };
        var gen: PropertyGenerator = .{ .builder = &bld, .random = random, .vars = &vars };

        const stmt_count = 1 + random.uintLessThan(usize, 6);
        const stmts = try alloc.alloc(Block.Statement, stmt_count + 1);
        defer alloc.free(stmts);
        for (0..stmt_count) |idx| stmts[idx] = try gen.genStmt(3);
        stmts[stmt_count] = try gen.bldOps().retStmt(try gen.genExpr(3, true));

        const func_desc = try bld.create(FunctionDeclaration, .{
            .parameters = &.{
                Bld.param("alpha", null, .none),
                Bld.param("beta", null, .none),
                Bld.param("gamma", null, .none),
            },
            .body = .{ .statements = stmts },
        });
        var diag: ?Validation.Diagnostic = null;
        defer if (diag) |*item| item.deinit(alloc);
        _ = try Validation.validate(
            alloc,
            .{ .function = func_desc },
            .{ .declaration_name = "generatedProp" },
            &diag,
        );
        try testing.expect(diag == null);

        var owned = try helpers.emitOwnedDeclaration(alloc, func_desc, "generatedProp", .public);
        defer owned.deinit(alloc);
        _ = try verifyRenderedTree(alloc, alloc, &owned, true, true, false);
    }
}

fn stressOomScenario(alloc: Allocator) !void {
    var ctx = try AstContext.init(alloc);
    defer ctx.deinit(alloc);
    try emitStraightLineEvaluator(alloc, &ctx, "evaluateSmall", 6);
    try helpers.finishAndRender(alloc, &ctx);
}

test "stress Builder and AstContext workflow cleans up all allocation failures" {
    try helpers.checkAllocationFailures(stressOomScenario, .{});
}

test "compiled 1,000-statement and Gate B mixed kernel matches independent reference" {
    const generated = @import("generated_stress");
    try testing.expectEqual(@as(usize, 64), @bitSizeOf(generated.PacketTag));
    const tag: generated.PacketTag = .{
        .version = 0x15,
        .flags = 0x2b4c,
        .nonce = 0x00_00ab_cdef_12,
    };
    try testing.expectEqual(tag, @as(generated.PacketTag, @bitCast(@as(u64, @bitCast(tag)))));
    try testing.expectEqual(@as(u64, 0xffffffff00000001), generated.PRIME_GOLDILOCKS);
    try testing.expectEqual(
        @as(u256, 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001),
        generated.MODULUS_256,
    );

    const modulus: u32 = 257;
    const FieldMod257 = struct {
        value: u16,
        pub const zero: @This() = .{ .value = 0 };
        pub const one: @This() = .{ .value = 1 };
        pub fn fromInt(raw: u32) @This() {
            return .{ .value = @intCast(raw % modulus) };
        }
        pub fn add(lhs: @This(), rhs: @This()) @This() {
            return fromInt(@as(u32, lhs.value) + @as(u32, rhs.value));
        }
        pub fn sub(lhs: @This(), rhs: @This()) @This() {
            return fromInt(@as(u32, lhs.value) + modulus - @as(u32, rhs.value));
        }
        pub fn mul(lhs: @This(), rhs: @This()) @This() {
            return fromInt(@as(u32, lhs.value) * @as(u32, rhs.value));
        }
        pub fn checkedStep(lhs: @This(), rhs: @This()) error{StepRejected}!@This() {
            if (rhs.value == 250) return error.StepRejected;
            return fromInt(@as(u32, lhs.value) * 3 + @as(u32, rhs.value));
        }
    };
    const sentinel: FieldMod257 = .{ .value = 0xffff };

    var cur_rows: [4][4]FieldMod257 = undefined;
    var next_rows: [4][4]FieldMod257 = undefined;
    for (0..4) |row| for (0..4) |col| {
        cur_rows[row][col] = .{ .value = @intCast(row * 40 + col * 10 + 10) };
        next_rows[row][col] = .{ .value = @intCast((row * 67 + col * 53 + 17) % 249) };
    };

    for ([_]?FieldMod257{ null, .{ .value = 19 } }) |maybe_scale| {
        var out_rows: [4][4]FieldMod257 = @splat(@splat(sentinel));
        var step_count: usize = 5;
        const actual_acc = try generated.evaluateGateBKernel(
            FieldMod257,
            &cur_rows,
            &next_rows,
            &out_rows,
            tag,
            maybe_scale,
            &step_count,
        );
        try testing.expectEqual(@as(usize, 6), step_count);

        const scale_u32: u32 = if (maybe_scale) |item| item.value else 1;
        var expected_acc: u32 = 0;
        for (0..4) |row| {
            for (0..3) |col| {
                const diff = (@as(u32, next_rows[row][col].value) + modulus -
                    @as(u32, cur_rows[row][col].value)) % modulus;
                try testing.expectEqual(
                    @as(u16, @intCast((diff * scale_u32) % modulus)),
                    out_rows[row][col].value,
                );
            }
            const cur3: u32 = cur_rows[row][3].value;
            const want_mode: u32 = switch (row % 4) {
                0 => @as(u32, tag.version) % modulus,
                1, 2 => ((cur3 + scale_u32) % modulus * scale_u32) % modulus,
                else => (cur3 * 3 + next_rows[row][3].value) % modulus,
            };
            try testing.expectEqual(@as(u16, @intCast(want_mode)), out_rows[row][3].value);
            expected_acc = (expected_acc + want_mode) % modulus;
        }
        try testing.expectEqual(@as(u16, @intCast(expected_acc)), actual_acc.value);
    }

    var failing_next = next_rows;
    failing_next[3][3] = .{ .value = 250 };
    var err_out: [4][4]FieldMod257 = @splat(@splat(sentinel));
    var err_steps: usize = 10;
    const err_res = generated.evaluateGateBKernel(
        FieldMod257,
        &cur_rows,
        &failing_next,
        &err_out,
        tag,
        null,
        &err_steps,
    );
    try testing.expectError(error.StepRejected, err_res);
    try testing.expectEqual(@as(usize, 111), err_steps);

    const state = [_]FieldMod257{
        .{ .value = 3 },   .{ .value = 11 },  .{ .value = 29 },  .{ .value = 71 },
        .{ .value = 103 }, .{ .value = 157 }, .{ .value = 211 }, .{ .value = 251 },
    };
    var constraints: [500]FieldMod257 = @splat(sentinel);
    generated.evaluateStraightLine1000(FieldMod257, &state, &constraints);

    var prev_val: u32 = state[0].value;
    for (0..500) |pair_idx| {
        const bias: u32 = @intCast((pair_idx + 1) % modulus);
        const step_val = ((prev_val * state[pair_idx % 8].value) % modulus + bias) % modulus;
        const want_out: u16 = @intCast(
            (step_val + modulus - state[(pair_idx + 1) % 8].value) % modulus,
        );
        try testing.expectEqual(want_out, constraints[pair_idx].value);
        prev_val = step_val;
    }
}
