# Stress, Determinism, and Performance Baselines

Measured baselines for `zast`'s opt-in stress and benchmark suite ([tests/test_stress.zig](../tests/test_stress.zig)). All computational and constraint workloads below are synthetic code-generation fixtures for measuring scaling, resource limits, determinism, and execution semantics — they are not a cryptographic proof system.

## Environment and reproduction

- **Date:** 2026-12-26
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
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 291.3 | 51 | 6.96 ms | 1.65 ms | 6.79 ms |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 3,648.8 | 81 | 41.69 ms | 11.36 ms | 46.38 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 29,484.9 | 110 | 214.59 ms | 105.34 ms | 1,168.55 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 116.7 | 45 | 5.66 ms | 742.3 us | 3.19 ms |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,137.9 | 72 | 13.34 ms | 3.30 ms | 9.15 ms |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 23.7 | 26 | 3.35 ms | 386.3 us | 1.48 ms |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 85.7 | 36 | 6.03 ms | 602.2 us | 1.97 ms |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 115.1 | 44 | 5.79 ms | 1.31 ms | 2.04 ms |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 28.5 | 28 | 2.61 ms | 661.4 us | 1.74 ms |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 55.4 | 37 | 3.66 ms | 596.9 us | 5.00 ms |

### `ReleaseSafe` (`zig build bench -Doptimize=ReleaseSafe`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 388.4 | 53 | 291.0 us | 119.0 us | 312.2 us |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 4,102.6 | 80 | 2.55 ms | 1.17 ms | 8.96 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 29,491.2 | 111 | 23.64 ms | 11.58 ms | 707.94 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 128.5 | 45 | 101.3 us | 31.3 us | 62.1 us |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,137.9 | 72 | 806.1 us | 300.2 us | 533.5 us |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 33.0 | 27 | 33.5 us | 7.0 us | 18.9 us |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 115.1 | 35 | 105.7 us | 25.5 us | 65.2 us |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 115.1 | 45 | 120.4 us | 43.6 us | 99.9 us |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 28.5 | 30 | 44.0 us | 28.7 us | 58.2 us |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 64.3 | 37 | 67.7 us | 21.2 us | 62.5 us |

### `ReleaseFast` (`zig build bench -Doptimize=ReleaseFast`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 271.4 | 43 | 176.3 us | 81.6 us | 178.2 us |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 4,106.1 | 62 | 1.54 ms | 768.0 us | 3.32 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 34,560.9 | 79 | 15.65 ms | 7.42 ms | 258.93 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 132.4 | 40 | 51.8 us | 21.9 us | 47.3 us |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,128.7 | 60 | 448.7 us | 208.3 us | 323.1 us |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 20.5 | 23 | 13.3 us | 4.9 us | 12.1 us |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 98.3 | 34 | 60.9 us | 17.2 us | 44.1 us |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 98.3 | 36 | 68.7 us | 26.7 us | 73.0 us |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 23.2 | 24 | 21.3 us | 17.2 us | 34.6 us |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 65.7 | 32 | 30.1 us | 14.5 us | 49.3 us |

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

- **Near-linear scaling:** Across `100 -> 1,000 -> 10,000` straight-line statements, emitted AST size grows linearly (`13` nodes, `22` tokens, and `7` `extra_data` words per statement), `Build+Emit` scales `8.7x` (`176.3 us -> 1.54 ms`) and `10.2x` (`1.54 ms -> 15.65 ms`) in `ReleaseFast`, and `renderAlloc` scales `9.4x` (`81.6 us -> 768.0 us`) and `9.7x` (`768.0 us -> 7.42 ms`). `Builder`'s arena and reusable clone memo keep allocations sub-linear (`43 -> 62 -> 79` in `ReleaseFast`, `53 -> 80 -> 111` in `ReleaseSafe`) and peak memory at ~`3.4 KiB` per statement (`33.8 MiB` in `ReleaseFast`, `28.8 MiB` in `ReleaseSafe` for 10,000 statements) with zero leaks (`live_bytes == 0`).
- **Byte-for-byte determinism:** Re-running the combined Gate B mixed kernel + 1,000-statement evaluator across 3 fresh `Builder` / `AstContext` instances — including deliberate heap-address perturbation between runs — produces byte-identical output and identical SHA-256 digests (`295902c69e1308e4e59dca2f72978b1f9813ab742e284593aaf321b1dca2e2ca`).
- **Configured limits and safe defaults:**
  - `Validation.Options.max_depth` defaults to `512` (verified up to depth `256` valid and fail-closed `error.DepthLimitExceeded` at `40 > 32` and `520 > 512` without stack overflow or context mutation).
  - `Validation.Options.max_emitted_nodes` defaults to `1_000_000` (verified on an 8-level valid shared diamond DAG and fast `O(25)` `error.NodeBudgetExceeded` rejection on a 25-level diamond DAG expanding to > 67M nodes).
  - `AstContext` checks all `u32` token, node, byte-offset, and `extra_data` capacities before narrowing, failing closed with `error.IndexOverflow`.
- **Seeded property coverage:** `tests/test_stress.zig` exercises `128` bounded random functions generated from fixed seed `0x5a41_5354_5f30_3031` (`std.Random.DefaultPrng`), checking `Validation.validate`, `verifyConstructedAst`, and formatted re-parse `compareNormalizedAst` parity on every case.
