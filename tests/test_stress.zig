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
const zast = @import("zast");
const helpers = @import("helpers.zig");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Ast = std.zig.Ast;
const AstContext = zast.AstContext;
const Block = zast.Block;
const Builder = zast.Builder;
const ControlFlow = zast.ControlFlow;
const Declaration = zast.Declaration;
const Expression = zast.Expression;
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

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn recordSize(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            self.live_bytes += new_len - old_len;
            self.peak_bytes = @max(self.peak_bytes, self.live_bytes);
        } else {
            self.live_bytes -= old_len - new_len;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.recordSize(0, len);
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.recordSize(memory.len, new_len);
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.recordSize(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.live_bytes -= memory.len;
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

fn expectAstGenClean(allocator: Allocator, tree: Ast) !void {
    var zir = try std.zig.AstGen.generate(allocator, tree);
    defer zir.deinit(allocator);
    if (zir.hasCompileErrors()) return error.AstGenFailed;
}

fn elapsedNanos(io: std.Io, start: std.Io.Timestamp) u64 {
    const raw = start.untilNow(io, .boot).toNanoseconds();
    return if (raw <= 0) 0 else @intCast(raw);
}

/// Emit `statement_count` straight-line statements (`pair_count = statement_count / 2` pairs
/// of `const step_k = ...; constraints[k] = ...;`) into `context`.
fn emitStraightLineEvaluator(
    allocator: Allocator,
    context: *AstContext,
    func_name: []const u8,
    statement_count: usize,
) !void {
    std.debug.assert(statement_count >= 2 and statement_count % 2 == 0);
    const pair_count = statement_count / 2;

    var builder = Builder.init(allocator);
    defer builder.deinit();

    const field_type = try builder.ident("Field");
    const state_ident = try builder.ident("state");
    const out_ident = try builder.ident("constraints");
    const field_add = try builder.field(field_type, "add");
    const field_sub = try builder.field(field_type, "sub");
    const field_mul = try builder.field(field_type, "mul");
    const field_from = try builder.field(field_type, "fromInt");

    var state_slots: [8]*const Expression = undefined;
    for (&state_slots, 0..) |*slot, lane_idx| {
        slot.* = try builder.index(state_ident, try builder.uint(lane_idx));
    }

    const statements = try allocator.alloc(Block.Statement, statement_count);
    defer allocator.free(statements);

    var prev_expr = state_slots[0];
    for (0..pair_count) |pair_idx| {
        const step_name = try builder.freshName("step");
        const prod = try builder.call(field_mul, &.{ prev_expr, state_slots[pair_idx % 8] });
        const bias = try builder.call(field_from, &.{try builder.uint(pair_idx + 1)});
        const next_val = try builder.call(field_add, &.{ prod, bias });
        statements[pair_idx * 2] = try builder.stmtDeclRaw(.constant, step_name, null, next_val);

        const step_ref = try builder.identRaw(step_name);
        const out_slot = try builder.index(out_ident, try builder.uint(pair_idx));
        const residual = try builder.call(field_sub, &.{
            step_ref,
            state_slots[(pair_idx + 1) % 8],
        });
        statements[pair_idx * 2 + 1] = try builder.stmtAssign(out_slot, residual);
        prev_expr = step_ref;
    }

    const state_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = try builder.expr(.array_type, .{
            .length = try builder.uint(8),
            .child_type = field_type,
        }),
        .is_const = true,
    });
    const out_type = try builder.expr(.pointer_type, .{
        .kind = .single,
        .child_type = try builder.expr(.array_type, .{
            .length = try builder.uint(pair_count),
            .child_type = field_type,
        }),
    });
    const func_desc = try builder.func(&.{
        try builder.param("Field", try builder.identRaw("type"), .{ .qualifier = .@"comptime" }),
        try builder.param("state", state_type, .{ .qualifier = .@"noalias" }),
        try builder.param("constraints", out_type, .{ .qualifier = .@"noalias" }),
    }, null, statements, .{ .modifier = .@"inline" });
    try context.emitChecked(allocator, func_desc, func_name, .public);
}

/// Emit a wide struct initializer (`width` fields) and wide call (`width` arguments).
fn emitWideConstructs(allocator: Allocator, context: *AstContext, width: usize) !void {
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const fields = try allocator.alloc(Expression.InitializerField, width);
    defer allocator.free(fields);
    const args = try allocator.alloc(*const Expression, width);
    defer allocator.free(args);

    for (0..width) |item_idx| {
        const value_expr = try builder.uint(item_idx);
        fields[item_idx] = .{ .name = try builder.freshName("slot"), .value = value_expr.* };
        args[item_idx] = value_expr;
    }

    const init_decl = try builder.create(zast.Declaration, .{
        .kind = .constant,
        .value = try builder.expr(.struct_init, .{ .fields = fields }),
    });
    try context.emitChecked(allocator, init_decl, "wide_struct", .public);

    const wide_func = try builder.func(&.{
        try builder.param("sink", null, .{}),
    }, null, &.{
        try builder.stmtAssign(
            try builder.identRaw("_"),
            try builder.call(try builder.ident("sink"), args),
        ),
    }, .{});
    try context.emitChecked(allocator, wide_func, "wideCall", .public);
}

/// Emit a deep binary expression chain (`depth` operators) inside `deepExpr`.
fn emitDeepExpression(
    allocator: Allocator,
    context: *AstContext,
    depth: usize,
    associate_right: bool,
    options: Validation.Options,
    diagnostic_out: ?*?zast.Diagnostics.Diagnostic,
) !void {
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const word_type = try builder.identRaw("u64");
    const one_lit = try builder.uint(1);
    var current = try builder.ident("seed");
    for (0..depth) |_| {
        current = if (associate_right)
            try builder.binary(.add_wrap, one_lit, current)
        else
            try builder.binary(.add_wrap, current, one_lit);
    }

    const func_desc = try builder.func(
        &.{try builder.param("seed", word_type, .{})},
        word_type,
        &.{try builder.stmtReturn(current)},
        .{},
    );
    try context.emitCheckedWithOptions(
        allocator,
        func_desc,
        "deepExpr",
        .public,
        options,
        diagnostic_out,
    );
}

/// Build a borrowed binary diamond DAG of `levels` tiers (`levels + 1` unique expressions,
/// `2^(levels + 1) - 1` expanded expression nodes). Caller frees returned slice.
fn allocDiamondDag(allocator: Allocator, levels: usize) ![]Expression {
    const nodes = try allocator.alloc(Expression, levels + 1);
    nodes[0] = .{ .integer_literal = "1" };
    for (1..levels + 1) |level_idx| {
        nodes[level_idx] = .{ .binary = .{
            .operator = .add_wrap,
            .left = &nodes[level_idx - 1],
            .right = &nodes[level_idx - 1],
        } };
    }
    return nodes;
}

/// Emit the Gate B mixed-feature module: `PacketTag` (`packed struct(u64)`), wide 64/256-bit
/// hex constants, and `evaluateGateBKernel` (`inline fn`, `noalias`, `!T`, `comptime`,
/// `defer`/`errdefer`, `orelse`, `catch`, `for`, `inline for`, `switch` range, labeled block,
/// compound assignment, and `NameScope` collision skipping).
fn emitGateBMixedModule(allocator: Allocator, context: *AstContext) !void {
    var builder = Builder.init(allocator);
    defer builder.deinit();

    const wide64_type = try builder.identRaw("u64");
    const packet_tag = try builder.create(zast.Container, .{
        .kind = .{ .@"struct" = .{ .layout = .@"packed", .backing_type = wide64_type } },
        .members = &.{
            .{ .field = .{ .name = "version", .type_expression = try builder.identRaw("u8") } },
            .{ .field = .{ .name = "flags", .type_expression = try builder.identRaw("u16") } },
            .{ .field = .{ .name = "nonce", .type_expression = try builder.identRaw("u40") } },
        },
    });
    try context.emitChecked(allocator, packet_tag, "PacketTag", .public);

    const goldilocks = try builder.create(zast.Declaration, .{
        .kind = .constant,
        .type_expression = wide64_type,
        .value = try builder.uintHex(0xffffffff00000001),
    });
    try context.emitChecked(allocator, goldilocks, "PRIME_GOLDILOCKS", .public);

    const modulus_256 = try builder.create(zast.Declaration, .{
        .kind = .constant,
        .type_expression = try builder.identRaw("u256"),
        .value = try builder.bigUintHex(
            "0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001",
        ),
    });
    try context.emitChecked(allocator, modulus_256, "MODULUS_256", .public);

    // Reserve both plain and quoted forms so freshName("acc") deterministically yields "acc_2".
    _ = try builder.reserveName("acc_0");
    _ = try builder.scope.reserveRaw(builder.allocator(), "@\"acc_1\"");
    const acc_name = try builder.freshName("acc");
    std.debug.assert(std.mem.eql(u8, acc_name, "acc_2"));

    const field_type = try builder.ident("Field");
    const row_array = try builder.expr(.array_type, .{
        .length = try builder.uint(4),
        .child_type = field_type,
    });
    const const_rows = try builder.expr(.pointer_type, .{
        .kind = .{ .slice = null },
        .child_type = row_array,
        .is_const = true,
    });
    const step_deref = try builder.deref(try builder.ident("step_count"));
    const zero_lit = try builder.uint(0);
    const one_lit = try builder.uint(1);
    const three_lit = try builder.uint(3);

    const field_add = try builder.field(field_type, "add");
    const field_mul = try builder.field(field_type, "mul");
    const cur_row = try builder.ident("cur");
    const next_row = try builder.ident("nxt");
    const row_out = try builder.ident("row_out");
    const col_idx = try builder.ident("col_idx");
    const scale_ident = try builder.ident("scale");
    const acc_ident = try builder.identRaw(acc_name);
    const mode_term_ident = try builder.ident("mode_term");
    const cur_last = try builder.index(cur_row, three_lit);

    const lane_loop = try builder.stmt(.@"for", .{
        .is_inline = true,
        .inputs = &.{.{ .range = .{ .start = zero_lit, .end = three_lit } }},
        .captures = &.{.{ .name = "col_idx" }},
        .body = try builder.bodyBlock(&.{
            try builder.stmtDecl(
                .constant,
                "diff",
                null,
                try builder.call(try builder.field(field_type, "sub"), &.{
                    try builder.index(next_row, col_idx),
                    try builder.index(cur_row, col_idx),
                }),
            ),
            try builder.stmtAssign(
                try builder.index(try builder.deref(row_out), col_idx),
                try builder.call(field_mul, &.{ try builder.ident("diff"), scale_ident }),
            ),
        }),
    });

    const term_block_expr = try builder.expr(.block, .{
        .label = "term_blk",
        .statements = &.{
            try builder.stmtDecl(
                .constant,
                "base",
                null,
                try builder.call(field_add, &.{ cur_last, scale_ident }),
            ),
            try builder.stmt(.@"break", .{
                .label = "term_blk",
                .value = try builder.call(field_mul, &.{ try builder.ident("base"), scale_ident }),
            }),
        },
    });
    const mode_switch = try builder.expr(.@"switch", .{
        .condition = try builder.binary(.mod, try builder.ident("row_idx"), try builder.uint(4)),
        .prongs = &.{
            .{
                .items = &.{.{ .expression = zero_lit }},
                .body = try builder.bodyExpr(try builder.call(
                    try builder.field(field_type, "fromInt"),
                    &.{
                        try builder.builtinCall("@as", &.{
                            try builder.identRaw("u32"),
                            try builder.field(try builder.ident("tag"), "version"),
                        }),
                    },
                )),
            },
            .{
                .items = &.{.{ .range = .{ .start = one_lit, .end = try builder.uint(2) } }},
                .body = try builder.bodyExpr(term_block_expr),
            },
            .{
                .items = null,
                .body = try builder.bodyExpr(try builder.expr(.@"catch", .{
                    .left = try builder.call(try builder.field(field_type, "checkedStep"), &.{
                        cur_last,
                        try builder.index(next_row, three_lit),
                    }),
                    .capture = "err",
                    .right = try builder.expr(.@"return", try builder.ident("err")),
                })),
            },
        },
    });

    const row_loop = try builder.stmt(.@"for", .{
        .inputs = &.{
            .{ .expression = try builder.ident("trace_cur") },
            .{ .expression = try builder.ident("trace_next") },
            .{ .expression = try builder.ident("out") },
            .{ .range = .{ .start = zero_lit, .end = null } },
        },
        .captures = &.{
            .{ .name = "cur" },
            .{ .name = "nxt" },
            .{ .name = "row_out", .by_pointer = true },
            .{ .name = "row_idx" },
        },
        .body = try builder.bodyBlock(&.{
            lane_loop,
            try builder.stmtDecl(.constant, "mode_term", null, mode_switch),
            try builder.stmtAssign(
                try builder.index(try builder.deref(row_out), three_lit),
                mode_term_ident,
            ),
            try builder.stmtAssign(
                acc_ident,
                try builder.call(field_add, &.{ acc_ident, mode_term_ident }),
            ),
        }),
    });

    const kernel_func = try builder.func(&.{
        try builder.param("Field", try builder.identRaw("type"), .{ .qualifier = .@"comptime" }),
        try builder.param("trace_cur", const_rows, .{ .qualifier = .@"noalias" }),
        try builder.param("trace_next", const_rows, .{ .qualifier = .@"noalias" }),
        try builder.param(
            "out",
            try builder.expr(.pointer_type, .{
                .kind = .{ .slice = null },
                .child_type = row_array,
            }),
            .{ .qualifier = .@"noalias" },
        ),
        try builder.param("tag", try builder.ident("PacketTag"), .{}),
        try builder.param("maybe_scale", try builder.expr(.optional_type, field_type), .{}),
        try builder.param(
            "step_count",
            try builder.expr(.pointer_type, .{
                .kind = .single,
                .child_type = try builder.identRaw("usize"),
            }),
            .{},
        ),
    }, field_type, &.{
        try builder.stmt(.@"comptime", try builder.bodyBlock(&.{
            try builder.stmt(.@"if", .{
                .condition = try builder.binary(
                    .equal_equal,
                    try builder.builtinCall("@sizeOf", &.{field_type}),
                    zero_lit,
                ),
                .then_body = try builder.bodyExpr(try builder.builtinCall("@compileError", &.{
                    try builder.string("invalid field"),
                })),
            }),
        })),
        try builder.stmt(.@"defer", try builder.bodyStmt(
            try builder.stmt(.assignment, .{
                .operator = .add_wrap,
                .target = step_deref,
                .value = one_lit,
            }),
        )),
        try builder.stmt(.@"errdefer", try builder.bodyStmt(
            try builder.stmt(.assignment, .{
                .operator = .add_wrap,
                .target = step_deref,
                .value = try builder.uint(100),
            }),
        )),
        try builder.stmtDecl(
            .constant,
            "scale",
            null,
            try builder.binary(
                .@"orelse",
                try builder.ident("maybe_scale"),
                try builder.field(field_type, "one"),
            ),
        ),
        try builder.stmtDeclRaw(
            .variable,
            acc_name,
            field_type,
            try builder.field(field_type, "zero"),
        ),
        row_loop,
        try builder.stmtReturn(acc_ident),
    }, .{
        .modifier = .@"inline",
        .inferred_error_set = true,
    });
    try context.emitChecked(allocator, kernel_func, "evaluateGateBKernel", .public);
}

fn emitCompiledStressKernel(allocator: Allocator, counts_out: ?*[3]usize) ![]u8 {
    var context = try AstContext.init(allocator);
    defer context.deinit(allocator);
    try emitGateBMixedModule(allocator, &context);
    try emitStraightLineEvaluator(allocator, &context, "evaluateStraightLine1000", 1_000);
    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    if (counts_out) |slot| {
        slot.* = .{ owned.tree.nodes.len, owned.tree.tokens.len, owned.tree.extra_data.len };
    }
    return owned.renderAlloc(allocator);
}

fn emitWorkload(allocator: Allocator, context: *AstContext, kind: WorkloadKind) !void {
    switch (kind) {
        .straight_line => |count| {
            try emitStraightLineEvaluator(allocator, context, "evaluateStraightLine", count);
        },
        .wide => |width| try emitWideConstructs(allocator, context, width),
        .deep_left => |depth| try emitDeepExpression(allocator, context, depth, false, .{}, null),
        .deep_right => |depth| try emitDeepExpression(allocator, context, depth, true, .{}, null),
        .diamond_dag => |levels| {
            const nodes = try allocDiamondDag(allocator, levels);
            defer allocator.free(nodes);
            const decl: Declaration = .{ .value = nodes[levels] };
            try context.emitChecked(allocator, &decl, "diamond", .public);
        },
        .gate_b_mixed => try emitGateBMixedModule(allocator, context),
    }
}

fn measureWorkload(
    backing: Allocator,
    io: std.Io,
    kind: WorkloadKind,
    run_astgen: bool,
) !RunMetrics {
    var counting: CountingAllocator = .{ .backing = backing };
    const alloc = counting.allocator();
    var metrics: RunMetrics = .{};

    {
        const emit_start = std.Io.Clock.boot.now(io);
        var context = try AstContext.init(alloc);
        defer context.deinit(alloc);
        try emitWorkload(alloc, &context, kind);
        var owned = try context.finishOwned(alloc);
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

        if (run_astgen) {
            // Measure front-end parse + AstGen outside CountingAllocator so peak_bytes
            // reflects zast generation and rendering only.
            const astgen_start = std.Io.Clock.boot.now(io);
            var parsed = try helpers.parseActual(backing, rendered);
            defer parsed.deinit(backing);
            try expectAstGenClean(backing, parsed.tree);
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
        try writer.print(
            "{d}.{d:0>2} ms",
            .{ nanos / std.time.ns_per_ms, (nanos % std.time.ns_per_ms) / 10_000 },
        );
    } else {
        try writer.print(
            "{d}.{d:0>1} us",
            .{ nanos / std.time.ns_per_us, (nanos % std.time.ns_per_us) / 100 },
        );
    }
}

fn benchWorkload(allocator: Allocator, io: std.Io, kind: WorkloadKind) !RunMetrics {
    // One warm-up run followed by the median timing across 3 measured runs.
    const sample_count = 3;
    _ = try measureWorkload(allocator, io, kind, false);
    var samples: [3][sample_count]u64 = undefined;
    var last: RunMetrics = .{};
    for (0..sample_count) |sample_idx| {
        last = try measureWorkload(allocator, io, kind, true);
        samples[0][sample_idx] = last.build_emit_ns;
        samples[1][sample_idx] = last.render_ns;
        samples[2][sample_idx] = last.astgen_ns;
    }
    for (&samples) |*series| std.mem.sort(u64, series, {}, std.sort.asc(u64));
    last.build_emit_ns = samples[0][sample_count / 2];
    last.render_ns = samples[1][sample_count / 2];
    last.astgen_ns = samples[2][sample_count / 2];
    return last;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var args_iter = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_iter.deinit();
    _ = args_iter.next();

    if (args_iter.next()) |first_arg| {
        if (!std.mem.eql(u8, first_arg, "--emit-kernel")) return error.UnknownArgument;
        const rendered = try emitCompiledStressKernel(allocator, null);
        defer allocator.free(rendered);
        try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
        return;
    }

    var output: std.Io.Writer.Allocating = .init(allocator);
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

    const rows = [_]struct { label: []const u8, kind: WorkloadKind }{
        .{ .label = "straight-line 100", .kind = .{ .straight_line = 100 } },
        .{ .label = "straight-line 1,000", .kind = .{ .straight_line = 1_000 } },
        .{ .label = "straight-line 10,000", .kind = .{ .straight_line = 10_000 } },
        .{ .label = "wide call+init 100", .kind = .{ .wide = 100 } },
        .{ .label = "wide call+init 1,000", .kind = .{ .wide = 1_000 } },
        .{ .label = "deep left-expr 64", .kind = .{ .deep_left = 64 } },
        .{ .label = "deep left-expr 256", .kind = .{ .deep_left = 256 } },
        .{ .label = "deep right-expr 256", .kind = .{ .deep_right = 256 } },
        .{ .label = "shared diamond DAG (8)", .kind = .{ .diamond_dag = 8 } },
        .{ .label = "Gate B mixed kernel", .kind = .gate_b_mixed },
    };

    for (rows) |row| {
        const metrics = try benchWorkload(allocator, init.io, row.kind);
        try writer.print(
            "| {s} | {d} | {d} | {d} | {d} | {d}.{d} | {d} | ",
            .{
                row.label,
                metrics.node_count,
                metrics.token_count,
                metrics.extra_count,
                metrics.rendered_bytes,
                metrics.peak_bytes / 1024,
                ((metrics.peak_bytes % 1024) * 10) / 1024,
                metrics.alloc_count,
            },
        );
        try writeDuration(writer, metrics.build_emit_ns);
        try writer.writeAll(" | ");
        try writeDuration(writer, metrics.render_ns);
        try writer.writeAll(" | ");
        try writeDuration(writer, metrics.astgen_ns);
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

    fn oneStmtBody(self: *PropertyGenerator, depth: usize) PropError!ControlFlow.Body {
        return self.builder.bodyBlock(&.{try self.genStmt(depth)});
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
        allow_control: bool,
    ) PropError!*const Expression {
        if (depth == 0) return self.genLeaf();
        const bound: u8 = if (allow_control) 14 else 11;
        return switch (self.random.uintLessThan(u8, bound)) {
            0, 1 => self.genLeaf(),
            2, 3 => self.builder.binary(
                self.pick(bin_ops),
                try self.genExpr(depth - 1, allow_control),
                try self.genExpr(depth - 1, allow_control),
            ),
            4 => self.builder.unary(self.pick(unary_ops), try self.subExpr(depth)),
            5 => self.builder.binary(
                .@"orelse",
                try self.subExpr(depth),
                try self.genExpr(depth - 1, allow_control),
            ),
            6 => self.builder.expr(.@"catch", .{
                .left = try self.subExpr(depth),
                .capture = if (self.random.boolean()) "err" else null,
                .right = try self.genExpr(depth - 1, allow_control),
            }),
            7 => suffix_blk: {
                const base = try self.subExpr(depth);
                break :suffix_blk switch (self.random.uintLessThan(u8, 5)) {
                    0 => self.builder.field(base, "member"),
                    1 => self.builder.index(base, try self.subExpr(depth)),
                    2 => self.builder.expr(.slice, .{
                        .base = base,
                        .start = try self.subExpr(depth),
                        .end = if (self.random.boolean()) try self.subExpr(depth) else null,
                    }),
                    3 => self.builder.deref(base),
                    else => self.builder.expr(.unwrap_optional, base),
                };
            },
            8 => call_blk: {
                const callee = try self.subExpr(depth);
                const arg_count = self.random.uintLessThan(usize, 4);
                var arg_buf: [3]*const Expression = undefined;
                for (arg_buf[0..arg_count]) |*slot| {
                    slot.* = try self.genExpr(depth - 1, allow_control);
                }
                break :call_blk self.builder.call(callee, arg_buf[0..arg_count]);
            },
            9 => self.builder.expr(.struct_init, .{
                .fields = &.{
                    .{ .name = "first", .value = try self.subExpr(depth) },
                    .{ .name = "second", .value = try self.subExpr(depth) },
                },
                .trailing_comma = self.random.boolean(),
            }),
            10 => self.builder.expr(.array_init, .{
                .elements = &.{ try self.subExpr(depth), try self.subExpr(depth) },
                .trailing_comma = self.random.boolean(),
            }),
            11 => self.builder.expr(.@"if", .{
                .condition = try self.subExpr(depth),
                .then_expression = try self.subExpr(depth),
                .else_expression = try self.subExpr(depth),
            }),
            12 => self.builder.expr(.@"switch", .{
                .condition = try self.subExpr(depth),
                .prongs = &.{
                    .{
                        .items = &.{.{ .expression = try self.builder.uint(0) }},
                        .body = try self.builder.bodyExpr(try self.subExpr(depth)),
                    },
                    .{
                        .items = &.{.{
                            .range = .{
                                .start = try self.builder.uint(1),
                                .end = try self.builder.uint(4),
                            },
                        }},
                        .body = try self.builder.bodyExpr(try self.subExpr(depth)),
                    },
                    .{
                        .items = null,
                        .body = try self.builder.bodyExpr(try self.subExpr(depth)),
                    },
                },
                .trailing_comma = self.random.boolean(),
            }),
            else => labeled_expr_blk: {
                var label_buf: [32]u8 = undefined;
                const label = std.fmt.bufPrint(
                    &label_buf,
                    "prop_{d}_blk",
                    .{self.label_counter},
                ) catch unreachable;
                self.label_counter += 1;
                break :labeled_expr_blk self.builder.expr(.block, .{
                    .label = label,
                    .statements = &.{
                        try self.builder.stmt(.@"break", .{
                            .label = label,
                            .value = try self.subExpr(depth),
                        }),
                    },
                });
            },
        };
    }

    fn genStmt(self: *PropertyGenerator, depth: usize) PropError!Block.Statement {
        const next_depth = if (depth > 0) depth - 1 else 0;
        const limit: u8 = if (depth == 0) 4 else 10;
        return switch (self.random.uintLessThan(u8, limit)) {
            0 => self.builder.stmtDeclRaw(
                if (self.random.boolean()) .constant else .variable,
                try self.builder.freshName("local"),
                null,
                try self.genExpr(next_depth, true),
            ),
            1 => self.builder.stmtAssign(
                self.pick(self.vars),
                try self.genExpr(next_depth, true),
            ),
            2 => self.builder.stmt(.assignment, .{
                .operator = self.pick(compound_ops),
                .target = self.pick(self.vars),
                .value = try self.genExpr(next_depth, true),
            }),
            3 => self.builder.stmt(.expression, try self.genExpr(next_depth, true)),
            4 => self.builder.stmt(.@"if", .{
                .condition = try self.genExpr(next_depth, false),
                .then_body = try self.oneStmtBody(next_depth),
                .else_branch = if (self.random.boolean())
                    .{ .body = try self.oneStmtBody(next_depth) }
                else
                    null,
            }),
            5 => self.builder.stmt(.@"for", .{
                .inputs = &.{
                    .{ .expression = self.pick(self.vars) },
                    .{ .range = .{ .start = try self.builder.uint(0), .end = null } },
                },
                .captures = &.{
                    .{ .name = try self.builder.freshName("item") },
                    .{ .name = try self.builder.freshName("idx") },
                },
                .body = try self.oneStmtBody(next_depth),
            }),
            6 => self.builder.stmt(.@"while", .{
                .condition = try self.genExpr(next_depth, false),
                .continue_expression = if (self.random.boolean()) .{
                    .assignment = .{
                        .operator = .add_wrap,
                        .target = self.pick(self.vars).*,
                        .value = (try self.builder.uint(1)).*,
                    },
                } else null,
                .body = try self.oneStmtBody(next_depth),
            }),
            7 => self.builder.stmt(.@"switch", .{
                .condition = try self.genExpr(next_depth, false),
                .prongs = &.{
                    .{
                        .items = &.{.{ .expression = try self.builder.uint(0) }},
                        .body = try self.oneStmtBody(next_depth),
                    },
                    .{
                        .items = null,
                        .body = try self.oneStmtBody(next_depth),
                    },
                },
            }),
            8 => self.builder.stmt(.@"defer", try self.oneStmtBody(next_depth)),
            else => self.builder.stmt(.@"comptime", try self.oneStmtBody(next_depth)),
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
    if (check_astgen) try expectAstGenClean(check_alloc, parsed.tree);
    return rendered.len;
}

fn runCheckedWorkload(
    allocator: Allocator,
    kind: WorkloadKind,
    check_constructed: bool,
    check_roundtrip: bool,
) !RunMetrics {
    var counting: CountingAllocator = .{ .backing = allocator };
    const tracked = counting.allocator();
    var metrics: RunMetrics = .{};
    {
        var context = try AstContext.init(tracked);
        defer context.deinit(tracked);
        try emitWorkload(tracked, &context, kind);
        var owned = try context.finishOwned(tracked);
        defer owned.deinit(tracked);
        metrics = .{
            .node_count = owned.tree.nodes.len,
            .token_count = owned.tree.tokens.len,
            .extra_count = owned.tree.extra_data.len,
            .rendered_bytes = try verifyRenderedTree(
                tracked,
                allocator,
                &owned,
                check_constructed,
                check_roundtrip,
                true,
            ),
            .peak_bytes = counting.peak_bytes,
        };
    }
    try std.testing.expectEqual(@as(usize, 0), counting.live_bytes);
    return metrics;
}

fn expectRejected(
    expected_code: zast.Diagnostics.Code,
    diagnostic: ?zast.Diagnostics.Diagnostic,
    context: *const AstContext,
    require_path: bool,
) !void {
    try std.testing.expect(diagnostic != null);
    try std.testing.expectEqual(expected_code, diagnostic.?.code);
    if (require_path) try std.testing.expect(diagnostic.?.path.len > 0);
    try helpers.expectUntouchedContext(context);
}

test "straight-line evaluators scale linearly from 100 to 1,000 to 10,000 statements" {
    const allocator = std.testing.allocator;
    const sizes = [_]usize{ 100, 1_000, 10_000 };
    var stats: [3]RunMetrics = undefined;
    for (sizes, 0..) |stmt_count, size_idx| {
        stats[size_idx] = try runCheckedWorkload(
            allocator,
            .{ .straight_line = stmt_count },
            true,
            true,
        );
    }

    // Exact linear AST growth: 100 -> 1,000 (+900 stmts) vs 1,000 -> 10,000 (+9,000 stmts).
    try std.testing.expectEqual(
        (stats[1].node_count - stats[0].node_count) * 10,
        stats[2].node_count - stats[1].node_count,
    );
    try std.testing.expectEqual(
        (stats[1].token_count - stats[0].token_count) * 10,
        stats[2].token_count - stats[1].token_count,
    );
    // Peak memory must grow sub-quadratically (10x input stays well within 16x peak bytes).
    try std.testing.expect(stats[2].peak_bytes <= stats[1].peak_bytes * 16);
}

test "wide call arguments and struct initializers succeed at 100 and 1,000 items" {
    for ([_]usize{ 100, 1_000 }) |width| {
        _ = try runCheckedWorkload(std.testing.allocator, .{ .wide = width }, true, false);
    }
}

test "deep expression trees succeed at 64 and 256 and fail closed past max_depth" {
    const allocator = std.testing.allocator;

    // Right-associated chains add a `.grouped_expression` node per level (`2 * depth` AST depth):
    // full ast_compare stays inside its 512 AST-node limit at 64 & 120; 256 verifies parse+AstGen.
    const valid_cases = [_]struct { kind: WorkloadKind, verify_ast: bool }{
        .{ .kind = .{ .deep_left = 64 }, .verify_ast = true },
        .{ .kind = .{ .deep_left = 256 }, .verify_ast = true },
        .{ .kind = .{ .deep_right = 64 }, .verify_ast = true },
        .{ .kind = .{ .deep_right = 120 }, .verify_ast = true },
        .{ .kind = .{ .deep_right = 256 }, .verify_ast = false },
    };
    for (valid_cases) |case| {
        _ = try runCheckedWorkload(allocator, case.kind, case.verify_ast, false);
    }

    // Over custom max_depth = 32 and over default max_depth = 512 (no stack overflow, fail closed).
    const over_limit_cases = [_]struct { depth: usize, options: Validation.Options }{
        .{ .depth = 40, .options = .{ .max_depth = 32 } },
        .{ .depth = 520, .options = .{} },
    };
    for (over_limit_cases) |case| {
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        var diagnostic: ?zast.Diagnostics.Diagnostic = null;
        defer if (diagnostic) |*item| item.deinit(allocator);
        try std.testing.expectError(
            error.DepthLimitExceeded,
            emitDeepExpression(allocator, &context, case.depth, false, case.options, &diagnostic),
        );
        try expectRejected(.depth_limit_exceeded, diagnostic, &context, true);
    }
}

test "shared DAG emits bounded diamond and rejects exponential diamond via NodeBudgetExceeded" {
    const allocator = std.testing.allocator;

    // Bounded shared diamond (`levels = 8`: 9 unique expressions expanding to 511 expr nodes).
    {
        const nodes = try allocDiamondDag(allocator, 8);
        defer allocator.free(nodes);
        const decl: Declaration = .{ .value = nodes[8] };
        const report = try Validation.validate(
            allocator,
            &decl,
            .{ .declaration_name = "diamond" },
            null,
        );
        try std.testing.expect(report.unique_nodes < 16);
        try std.testing.expect(report.estimated_emitted_nodes >= 511);
        _ = try runCheckedWorkload(allocator, .{ .diamond_dag = 8 }, true, false);
    }

    // Tight custom budget (`levels = 8`, max 100) and default budget (`levels = 25`, > 67M nodes).
    const over_budget_cases = [_]struct { levels: usize, options: Validation.Options }{
        .{ .levels = 8, .options = .{ .max_emitted_nodes = 100 } },
        .{ .levels = 25, .options = .{} },
    };
    for (over_budget_cases) |case| {
        const nodes = try allocDiamondDag(allocator, case.levels);
        defer allocator.free(nodes);
        const decl: Declaration = .{ .value = nodes[case.levels] };
        var context = try AstContext.init(allocator);
        defer context.deinit(allocator);
        var diagnostic: ?zast.Diagnostics.Diagnostic = null;
        defer if (diagnostic) |*item| item.deinit(allocator);
        try std.testing.expectError(
            error.NodeBudgetExceeded,
            context.emitCheckedWithOptions(
                allocator,
                &decl,
                "diamond",
                .public,
                case.options,
                &diagnostic,
            ),
        );
        try expectRejected(.node_budget_exceeded, diagnostic, &context, false);
    }
}

test "byte-for-byte determinism holds across fresh arenas and heap-address perturbation" {
    const allocator = std.testing.allocator;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const pad_sizes = [_]usize{ 64, 512, 4_096, 16_384 };

    var rendered_runs: [3][]u8 = undefined;
    var digests: [3][Sha256.digest_length]u8 = undefined;
    var counts: [3][3]usize = undefined;
    var initialized: usize = 0;
    defer for (rendered_runs[0..initialized]) |slice| allocator.free(slice);

    for (0..3) |run_idx| {
        // Hold differently-sized dummy blocks during Run 2 so every arena/pointer address differs.
        var pads: [pad_sizes.len]?[]u8 = @splat(null);
        defer for (pads) |maybe_buf| if (maybe_buf) |buf| allocator.free(buf);
        if (run_idx == 1) {
            for (pad_sizes, &pads) |pad_len, *slot| slot.* = try allocator.alloc(u8, pad_len);
        }

        rendered_runs[run_idx] = try emitCompiledStressKernel(allocator, &counts[run_idx]);
        initialized += 1;
        Sha256.hash(rendered_runs[run_idx], &digests[run_idx], .{});
    }

    for (1..3) |run_idx| {
        try std.testing.expectEqualSlices(usize, &counts[0], &counts[run_idx]);
        try std.testing.expectEqualSlices(u8, &digests[0], &digests[run_idx]);
        try std.testing.expectEqualStrings(rendered_runs[0], rendered_runs[run_idx]);
    }
}

test "seeded bounded property generator preserves parser and format AST parity" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(property_seed);
    const random = prng.random();

    for (0..128) |case_idx| {
        errdefer std.debug.print(
            "property failure: seed=0x{x}, case={d}\n",
            .{ property_seed, case_idx },
        );

        var builder = Builder.init(allocator);
        defer builder.deinit();

        const vars = [_]*const Expression{
            try builder.ident("alpha"),
            try builder.ident("beta"),
            try builder.ident("gamma"),
        };
        var gen: PropertyGenerator = .{ .builder = &builder, .random = random, .vars = &vars };

        const stmt_count = 1 + random.uintLessThan(usize, 6);
        const stmts = try allocator.alloc(Block.Statement, stmt_count + 1);
        defer allocator.free(stmts);
        for (0..stmt_count) |stmt_idx| stmts[stmt_idx] = try gen.genStmt(3);
        stmts[stmt_count] = try builder.stmtReturn(try gen.genExpr(3, true));

        const func_desc = try builder.func(&.{
            try builder.param("alpha", null, .{}),
            try builder.param("beta", null, .{}),
            try builder.param("gamma", null, .{}),
        }, null, stmts, .{});

        var diagnostic: ?zast.Diagnostics.Diagnostic = null;
        defer if (diagnostic) |*item| item.deinit(allocator);
        _ = try Validation.validate(
            allocator,
            func_desc,
            .{ .declaration_name = "generatedProp" },
            &diagnostic,
        );
        try std.testing.expect(diagnostic == null);

        var owned = try helpers.emitOwnedDeclaration(
            allocator,
            func_desc,
            "generatedProp",
            .public,
        );
        defer owned.deinit(allocator);
        _ = try verifyRenderedTree(allocator, allocator, &owned, true, true, false);
    }
}

fn stressOomScenario(backing: Allocator) !void {
    var failing = std.testing.FailingAllocator.init(backing, .{ .resize_fail_index = 0 });
    const alloc = failing.allocator();
    var context = try AstContext.init(alloc);
    defer context.deinit(alloc);
    try emitStraightLineEvaluator(alloc, &context, "evaluateSmall", 6);
    var owned = try context.finishOwned(alloc);
    defer owned.deinit(alloc);
    const rendered = try owned.renderAlloc(alloc);
    defer alloc.free(rendered);
}

test "stress Builder and AstContext workflow cleans up all allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, stressOomScenario, .{});
}

test "compiled 1,000-statement and Gate B mixed kernel matches independent reference" {
    const generated = @import("generated_stress");

    // 1. Packed struct layout and wide hex constants.
    try std.testing.expectEqual(@as(usize, 64), @bitSizeOf(generated.PacketTag));
    const tag: generated.PacketTag = .{
        .version = 0x15,
        .flags = 0x2b4c,
        .nonce = 0x00_00ab_cdef_12,
    };
    const decoded: generated.PacketTag = @bitCast(@as(u64, @bitCast(tag)));
    try std.testing.expectEqual(tag, decoded);
    try std.testing.expectEqual(@as(u64, 0xffffffff00000001), generated.PRIME_GOLDILOCKS);
    try std.testing.expectEqual(
        @as(u256, 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001),
        generated.MODULUS_256,
    );

    // 2. Local reference field mod 257 with an out-of-range sentinel (0xffff > 256).
    const modulus: u32 = 257;
    const FieldMod257 = struct {
        value: u16,
        pub const zero: @This() = .{ .value = 0 };
        pub const one: @This() = .{ .value = 1 };
        pub fn fromInt(raw: u32) @This() {
            return .{ .value = @intCast(raw % modulus) };
        }
        pub fn add(left: @This(), right: @This()) @This() {
            return fromInt(@as(u32, left.value) + @as(u32, right.value));
        }
        pub fn sub(left: @This(), right: @This()) @This() {
            return fromInt(@as(u32, left.value) + modulus - @as(u32, right.value));
        }
        pub fn mul(left: @This(), right: @This()) @This() {
            return fromInt(@as(u32, left.value) * @as(u32, right.value));
        }
        pub fn checkedStep(left: @This(), right: @This()) error{StepRejected}!@This() {
            if (right.value == 250) return error.StepRejected;
            return fromInt(@as(u32, left.value) * 3 + @as(u32, right.value));
        }
    };
    const sentinel: FieldMod257 = .{ .value = 0xffff };

    // 3. Independent pure-u32 verification of evaluateGateBKernel (normal + error paths).
    var cur_rows: [4][4]FieldMod257 = undefined;
    var next_rows: [4][4]FieldMod257 = undefined;
    for (0..4) |row_idx| {
        for (0..4) |col_idx| {
            cur_rows[row_idx][col_idx] = .{ .value = @intCast(row_idx * 40 + col_idx * 10 + 10) };
            next_rows[row_idx][col_idx] = .{
                .value = @intCast((row_idx * 67 + col_idx * 53 + 17) % 249),
            };
        }
    }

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
        try std.testing.expectEqual(@as(usize, 6), step_count);

        const scale_u32: u32 = if (maybe_scale) |item| item.value else 1;
        var expected_acc: u32 = 0;
        for (0..4) |row_idx| {
            for (0..3) |col_idx| {
                const diff = (@as(u32, next_rows[row_idx][col_idx].value) + modulus -
                    @as(u32, cur_rows[row_idx][col_idx].value)) % modulus;
                const want_lane: u16 = @intCast((diff * scale_u32) % modulus);
                try std.testing.expectEqual(want_lane, out_rows[row_idx][col_idx].value);
            }
            const want_mode: u32 = switch (row_idx % 4) {
                0 => @as(u32, tag.version) % modulus,
                1, 2 => ((@as(u32, cur_rows[row_idx][3].value) + scale_u32) % modulus *
                    scale_u32) % modulus,
                else => (@as(u32, cur_rows[row_idx][3].value) * 3 +
                    @as(u32, next_rows[row_idx][3].value)) % modulus,
            };
            try std.testing.expectEqual(@as(u16, @intCast(want_mode)), out_rows[row_idx][3].value);
            expected_acc = (expected_acc + want_mode) % modulus;
        }
        try std.testing.expectEqual(@as(u16, @intCast(expected_acc)), actual_acc.value);
    }

    // Trigger `catch |err| return err` + `errdefer` (+100) + `defer` (+1).
    var failing_next = next_rows;
    failing_next[3][3] = .{ .value = 250 };
    var err_out: [4][4]FieldMod257 = @splat(@splat(sentinel));
    var err_steps: usize = 10;
    try std.testing.expectError(
        error.StepRejected,
        generated.evaluateGateBKernel(
            FieldMod257,
            &cur_rows,
            &failing_next,
            &err_out,
            tag,
            null,
            &err_steps,
        ),
    );
    try std.testing.expectEqual(@as(usize, 111), err_steps);

    // 4. Independent pure-u32 verification of the compiled 1,000-statement evaluator (500 slots).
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
        const expected_out: u16 = @intCast(
            (step_val + modulus - state[(pair_idx + 1) % 8].value) % modulus,
        );
        try std.testing.expectEqual(expected_out, constraints[pair_idx].value);
        prev_val = step_val;
    }
}
