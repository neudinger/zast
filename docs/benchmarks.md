# Stress, Determinism, and Performance Baselines

Measured baselines for `zast`'s opt-in stress and benchmark suite ([tests/test_stress.zig](../tests/test_stress.zig)). All computational and constraint workloads below are synthetic code-generation fixtures for measuring scaling, resource limits, determinism, and execution semantics — they are not a cryptographic proof system.

## Environment and reproduction

- **Date:** 2026-12-27
- **Compiler:** Zig `0.17.0` (exact pin in `build.zig.zon`)
- **Host:** Apple M3 Max (16 cores, 128 GiB RAM), macOS `27.3.1` (`Darwin 27.3.0 arm64`)
- **Target:** `aarch64-macos` (native)

Run from the `zast` directory:

```sh
zig build test-stress
zig build test-stress -Doptimize=ReleaseSafe
zig build bench
zig build bench -Doptimize=ReleaseSafe
zig build bench -Doptimize=ReleaseFast
```

`zig build bench` runs one warm-up pass followed by the median of 3 measured runs per workload using `std.Io.Clock.boot`. `Peak KiB` and `Allocs` are tracked through `CountingAllocator` covering `Builder`, `Validation`, `AstContext`, `finishOwned`, and `renderAlloc` (asserting `live_bytes == 0` after every run). `Parse+AstGen` measures Zig `0.17.0`'s in-process `std.zig.Ast.parse` and `std.zig.AstGen.generate` on the rendered output separately.

> **Note on `Peak KiB` and `Allocs` across build modes:** `Peak KiB` and `Allocs` depend on `init.gpa`'s mode-selected backing allocator (`std.heap.SafeAllocator` in `Debug`/`ReleaseSafe` vs `std.heap.smp_allocator` in `ReleaseFast`) and whether in-place `resize`/`remap` succeeds under the current heap layout — do not compare those two columns across build modes as behavioral differences in `zast`.

## Measured generation baselines

### `Debug` (`zig build bench`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 285.1 | 49 | 6.49 ms | 1.68 ms | 6.80 ms |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 3,081.6 | 76 | 23.50 ms | 11.38 ms | 46.08 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 26,616.1 | 102 | 176.43 ms | 105.55 ms | 1,154.87 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 228.2 | 46 | 5.75 ms | 745.2 us | 3.21 ms |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,138.3 | 72 | 13.89 ms | 3.30 ms | 9.13 ms |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 23.8 | 26 | 3.23 ms | 383.9 us | 1.48 ms |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 85.8 | 36 | 6.02 ms | 598.4 us | 1.94 ms |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 115.2 | 44 | 5.78 ms | 1.32 ms | 2.05 ms |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 28.5 | 28 | 2.61 ms | 658.2 us | 1.76 ms |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 68.3 | 37 | 3.71 ms | 598.2 us | 4.91 ms |

### `ReleaseSafe` (`zig build bench -Doptimize=ReleaseSafe`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 345.5 | 49 | 554.5 us | 238.8 us | 579.7 us |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 3,077.0 | 76 | 2.56 ms | 1.25 ms | 9.13 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 26,622.2 | 102 | 20.28 ms | 11.55 ms | 710.41 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 128.5 | 45 | 115.4 us | 31.0 us | 63.6 us |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,138.3 | 72 | 904.9 us | 305.7 us | 532.6 us |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 33.0 | 27 | 32.1 us | 7.0 us | 20.0 us |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 115.2 | 35 | 103.6 us | 25.6 us | 65.5 us |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 115.2 | 45 | 123.5 us | 45.3 us | 101.5 us |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 28.5 | 30 | 41.0 us | 29.1 us | 55.2 us |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 69.4 | 38 | 63.1 us | 21.1 us | 62.7 us |

### `ReleaseFast` (`zig build bench -Doptimize=ReleaseFast`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 288.2 | 40 | 237.6 us | 135.1 us | 286.8 us |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 3,064.5 | 55 | 1.73 ms | 923.8 us | 3.82 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 26,575.0 | 69 | 12.94 ms | 7.59 ms | 256.95 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 132.4 | 40 | 59.1 us | 23.2 us | 46.2 us |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,138.3 | 60 | 485.4 us | 219.4 us | 322.4 us |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 20.5 | 23 | 14.8 us | 4.8 us | 12.1 us |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 98.3 | 34 | 60.2 us | 17.2 us | 42.2 us |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 98.3 | 36 | 72.1 us | 26.7 us | 73.8 us |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 23.2 | 24 | 20.8 us | 18.2 us | 34.8 us |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 64.7 | 31 | 29.7 us | 15.5 us | 46.7 us |

## Standalone Zig compilation of the 1,000-statement kernel

Cold-cache `zig build-obj` compilation of a small driver instantiating both `evaluateStraightLine1000` (1,000 statements, 500 output slots) and `evaluateGateBKernel` from the captured `--emit-kernel` output (`69,491` B, `1,035` lines, SHA-256 `295902c69e1308e4e59dca2f72978b1f9813ab742e284593aaf321b1dca2e2ca`):

| Build mode | Cold `zig build-obj` time | Object size |
| --- | ---: | ---: |
| `Debug` | 1,082 ms | 3,234,248 B |
| `ReleaseSafe` | 3,262 ms | 363,320 B |
| `ReleaseFast` | 380 ms | 190,216 B |

To reproduce these standalone compilation measurements from the `zast` directory:

```sh
tmp_dir=$(mktemp -d)
zig build bench -- --emit-kernel > "$tmp_dir/stress_kernel_generated.zig"
cat <<'EOF' > "$tmp_dir/driver.zig"
const kernel = @import("stress_kernel_generated.zig");

const FieldMod257 = struct {
    value: u16,
    pub const zero: @This() = .{ .value = 0 };
    pub const one: @This() = .{ .value = 1 };
    pub fn fromInt(raw: u32) @This() {
        return .{ .value = @intCast(raw % 257) };
    }
    pub fn add(left: @This(), right: @This()) @This() {
        return fromInt(@as(u32, left.value) + @as(u32, right.value));
    }
    pub fn sub(left: @This(), right: @This()) @This() {
        return fromInt(@as(u32, left.value) + 257 - @as(u32, right.value));
    }
    pub fn mul(left: @This(), right: @This()) @This() {
        return fromInt(@as(u32, left.value) * @as(u32, right.value));
    }
    pub fn checkedStep(left: @This(), right: @This()) error{StepRejected}!@This() {
        if (right.value == 250) return error.StepRejected;
        return fromInt(@as(u32, left.value) * 3 + @as(u32, right.value));
    }
};

export fn runBenchKernel(seed: u16) u16 {
    const state: [8]FieldMod257 = @splat(.{ .value = seed % 257 });
    var constraints: [500]FieldMod257 = undefined;
    kernel.evaluateStraightLine1000(FieldMod257, &state, &constraints);
    const cur: [1][4]FieldMod257 = .{@splat(.{ .value = seed % 257 })};
    var out: [1][4]FieldMod257 = undefined;
    var steps: usize = 0;
    const acc = kernel.evaluateGateBKernel(
        FieldMod257,
        &cur,
        &cur,
        &out,
        .{ .version = 1, .flags = 2, .nonce = 3 },
        null,
        &steps,
    ) catch return 0;
    return constraints[499].value +% acc.value;
}
EOF
for mode in Debug ReleaseSafe ReleaseFast; do
    cache_dir="$tmp_dir/cache_$mode"
    time zig build-obj "$tmp_dir/driver.zig" "-O$mode" \
        "-femit-bin=$tmp_dir/driver_$mode.o" \
        --cache-dir "$cache_dir" --global-cache-dir "$cache_dir/global"
    wc -c "$tmp_dir/driver_$mode.o"
done
rm -rf "$tmp_dir"
```

## Scaling, determinism, and resource limits

- **Near-linear scaling:** Across `100 -> 1,000 -> 10,000` straight-line statements, emitted AST size grows linearly (`13` nodes, `22` tokens, and `7` `extra_data` words per statement), `Build+Emit` scales `7.3x` (`237.6 us -> 1.73 ms`) and `7.5x` (`1.73 ms -> 12.94 ms`) in `ReleaseFast`, and `renderAlloc` scales `6.8x` (`135.1 us -> 923.8 us`) and `8.2x` (`923.8 us -> 7.59 ms`). `Builder`'s arena, `BlockBuilder` slice reuse, and reusable clone memo keep allocations sub-linear (`40 -> 55 -> 69` in `ReleaseFast`, `49 -> 76 -> 102` in `ReleaseSafe`) and peak memory at ~`2.6 KiB` per statement (`26.0 MiB` in `ReleaseFast` and `ReleaseSafe` for 10,000 statements) with zero leaks (`live_bytes == 0`).
- **Byte-for-byte determinism:** Re-running the combined Gate B mixed kernel + 1,000-statement evaluator across 3 fresh `Builder` / `AstContext` instances — including deliberate heap-address perturbation between runs — produces byte-identical output and identical SHA-256 digests (`295902c69e1308e4e59dca2f72978b1f9813ab742e284593aaf321b1dca2e2ca`).
- **Configured limits and safe defaults:**
  - `Validation.Options.max_depth` defaults to `512` (verified up to depth `256` valid and fail-closed `error.DepthLimitExceeded` at `40 > 32` and `520 > 512` without stack overflow or context mutation).
  - `Validation.Options.max_emitted_nodes` defaults to `1_000_000` (verified on an 8-level valid shared diamond DAG and fast `O(25)` `error.NodeBudgetExceeded` rejection on a 25-level diamond DAG expanding to > 67M nodes).
  - `AstContext` checks all `u32` token, node, byte-offset, and `extra_data` capacities before narrowing, failing closed with `error.IndexOverflow`.
- **Seeded property coverage:** `tests/test_stress.zig` exercises `128` bounded random functions generated from fixed seed `0x5a41_5354_5f30_3031` (`std.Random.DefaultPrng`), checking `Validation.validate`, `verifyConstructedAst`, and formatted re-parse `compareNormalizedAst` parity on every case.
