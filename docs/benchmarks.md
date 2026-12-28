# Stress, Determinism, and Performance Baselines

Measured baselines for `zast`'s opt-in stress and benchmark suite ([tests/test_stress.zig](../tests/test_stress.zig)). All computational and constraint workloads below are synthetic code-generation fixtures for measuring scaling, resource limits, determinism, and execution semantics — they are not a cryptographic proof system.

## Environment and reproduction

- **Date:** 2026-12-28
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
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 282.3 | 51 | 7.54 ms | 1.55 ms | 6.16 ms |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 4,115.9 | 77 | 19.40 ms | 8.35 ms | 34.01 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 35,648.1 | 104 | 151.97 ms | 77.99 ms | 900.34 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 117.9 | 45 | 5.21 ms | 519.0 us | 2.43 ms |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,164.5 | 72 | 10.16 ms | 2.45 ms | 6.55 ms |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 25.3 | 26 | 2.27 ms | 265.6 us | 1.09 ms |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 91.8 | 36 | 4.35 ms | 417.7 us | 1.38 ms |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 121.2 | 42 | 4.12 ms | 961.7 us | 1.48 ms |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 28.5 | 28 | 2.10 ms | 466.5 us | 1.29 ms |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 75.1 | 38 | 2.59 ms | 424.0 us | 3.69 ms |

### `ReleaseSafe` (`zig build bench -Doptimize=ReleaseSafe`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 316.8 | 51 | 376.4 us | 180.2 us | 465.3 us |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 4,100.4 | 78 | 2.49 ms | 1.26 ms | 8.79 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 35,654.6 | 102 | 16.26 ms | 8.67 ms | 502.42 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 132.9 | 45 | 74.8 us | 21.7 us | 43.6 us |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,164.5 | 71 | 633.4 us | 224.8 us | 403.7 us |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 32.9 | 26 | 24.6 us | 5.2 us | 14.3 us |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 121.2 | 37 | 80.7 us | 19.8 us | 46.4 us |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 121.2 | 45 | 95.8 us | 32.5 us | 75.6 us |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 28.5 | 30 | 32.8 us | 21.2 us | 40.1 us |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 75.1 | 38 | 53.1 us | 15.0 us | 52.7 us |

### `ReleaseFast` (`zig build bench -Doptimize=ReleaseFast`)

| Workload | Nodes | Tokens | Extra | Rendered B | Peak KiB | Allocs | Build+Emit | Render | Parse+AstGen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| straight-line 100 | 1,316 | 2,236 | 706 | 6,683 | 265.1 | 41 | 245.3 us | 140.0 us | 352.5 us |
| straight-line 1,000 | 13,016 | 22,036 | 7,006 | 68,084 | 4,086.2 | 57 | 1.86 ms | 977.3 us | 4.16 ms |
| straight-line 10,000 | 130,016 | 220,036 | 70,006 | 704,585 | 35,647.4 | 71 | 10.83 ms | 5.62 ms | 179.64 ms |
| wide call+init 100 | 211 | 724 | 204 | 1,953 | 135.4 | 40 | 38.6 us | 15.6 us | 28.9 us |
| wide call+init 1,000 | 2,011 | 7,024 | 2,004 | 21,753 | 1,152.7 | 60 | 354.4 us | 165.8 us | 250.7 us |
| deep left-expr 64 | 136 | 143 | 1 | 372 | 21.5 | 23 | 10.5 us | 3.6 us | 11.7 us |
| deep left-expr 256 | 520 | 527 | 1 | 1,332 | 104.3 | 34 | 41.9 us | 13.2 us | 31.2 us |
| deep right-expr 256 | 775 | 1,037 | 1 | 1,842 | 104.3 | 36 | 54.8 us | 20.3 us | 53.5 us |
| shared diamond DAG (8) | 640 | 771 | 1 | 1,552 | 23.2 | 24 | 17.9 us | 13.1 us | 24.6 us |
| Gate B mixed kernel | 159 | 325 | 63 | 1,403 | 66.1 | 32 | 25.6 us | 11.1 us | 35.7 us |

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

- **Near-linear scaling and immutable-slice safety:** Across `100 -> 1,000 -> 10,000` straight-line statements, emitted AST size grows linearly (`13` nodes, `22` tokens, and `7` `extra_data` words per statement), `Build+Emit` scales `7.6x` (`245.3 us -> 1.86 ms`) and `5.8x` (`1.86 ms -> 10.83 ms`) in `ReleaseFast`, and `renderAlloc` scales `7.0x` (`140.0 us -> 977.3 us`) and `5.8x` (`977.3 us -> 5.62 ms`). `Builder`'s value-returning operand normalization, zero-copy slice fast paths, and reusable clone memo keep allocations sub-linear (`41 -> 57 -> 71` in `ReleaseFast`, `51 -> 78 -> 102` in `ReleaseSafe`) with zero leaks (`live_bytes == 0`). `BlockBuilder.finish()` freezes its statement slice into an immutable arena copy (eliminating post-`finish` UAF and mutation hazards) alongside byte-budget tracking in `Validation.Metrics`, resulting in `34.8 MiB` (~`3.56 KiB` per statement) peak transient arena+validator memory on the 10,000-statement workload.
- **Byte-for-byte determinism:** Re-running the combined Gate B mixed kernel + 1,000-statement evaluator across 3 fresh `Builder` / `AstContext` instances — including deliberate heap-address perturbation between runs — produces byte-identical output and identical SHA-256 digests (`295902c69e1308e4e59dca2f72978b1f9813ab742e284593aaf321b1dca2e2ca`).
- **Configured limits and safe defaults:**
  - `Validation.Options.max_depth` defaults to `512` (verified up to depth `256` valid and fail-closed `error.DepthLimitExceeded` at `40 > 32` and `520 > 512` without stack overflow or context mutation).
  - `Validation.Options.max_emitted_nodes` defaults to `1_000_000` (verified on an 8-level valid shared diamond DAG and fast `O(25)` `error.NodeBudgetExceeded` rejection on a 25-level diamond DAG expanding to > 67M nodes).
  - `Validation.Options.max_emitted_bytes` defaults to `64 MiB` (`64 * 1024 * 1024`), preventing shared-DAG string/doc/multiline/error-set byte amplification in `O(|V| + |E|)` time (`error.ByteBudgetExceeded`).
  - `Validation.Options.strict_unicode` (opt-in, default `false`) rejects raw non-UTF-8 byte sequences and Unicode bidirectional control characters (Trojan Source) across validated spellings; set `opaque_policy = .reject` alongside it for untrusted-input pipelines.
  - `AstContext` checks all `u32` token, node, byte-offset, and `extra_data` capacities before narrowing, failing closed with `error.IndexOverflow`.
- **Seeded property coverage:** `tests/test_stress.zig` exercises `128` bounded random functions generated from fixed seed `0x5a41_5354_5f30_3031` (`std.Random.DefaultPrng`), checking `Validation.validate`, `verifyConstructedAst`, and formatted re-parse `compareNormalizedAst` parity on every case.
