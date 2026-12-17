//! Safe Zig identifier escaping, single-token validation, and deterministic `NameScope`.
//!
//! `zast` emitters copy identifier spellings directly into `AstContext` without escaping.
//! Use this module when names come from external schemas, symbolic IR nodes, or loop-driven
//! lowering passes where keywords (`const`, `error`, `anytype`), primitives (`type`, `u32`),
//! punctuation, or untrusted text could otherwise break syntax or inject extra tokens.
//!
//! ## Escaping vs. validating
//!
//! - `escape` turns an arbitrary non-empty, NUL-free user name into a legal declaration or
//!   variable identifier using `std.zig.fmtId` (escaping keywords, primitives, `_`, hyphens,
//!   and leading digits as `@"..."`).
//! - `escapeCapture` behaves like `escape` while preserving bare `_` for discard captures
//!   (`|_|`) and unused parameters (`_: T`).
//! - `validate` checks that an already-formatted spelling is a single valid Zig `.identifier`
//!   token (including unescaped primitives such as `u32`, `type`, `true`, `null`, `undefined`,
//!   and `_`, plus valid `@"..."` spellings), rejecting keywords (`const`, `anytype`, `comptime`)
//!   and multi-token injections (`"a; b"`).
//! - `validateBuiltin` checks a single `.builtin` token (`@import`, `@Vector`, `@intCast`).
//!
//! ## Ownership and errors
//!
//! `validate` and `validateBuiltin` allocate nothing. `escape` and `escapeCapture` return a
//! slice owned by the caller (free with the supplied allocator or parent arena). `NameScope`
//! uses unmanaged storage initialized to `.empty`, owns copies of its reserved and generated
//! spellings, and releases all memory in `deinit(allocator)`. All non-allocation errors come
//! from `errors.IdentifierError` (aliased here as `Error`) and `errors.IndexError`.
//!
//! ## Example
//!
//! Inside a function with `std`, `allocator`, and `const Identifier = @import("zast").Identifier;`:
//!
//! ```zig
//! const escaped = try Identifier.escape(allocator, "const");
//! defer allocator.free(escaped);
//! try Identifier.validate(escaped);
//!
//! var scope: Identifier.NameScope = .empty;
//! defer scope.deinit(allocator);
//! _ = try scope.reserve(allocator, "tmp_0");
//! const name = try scope.fresh(allocator, "tmp");
//! // escaped is "@\"const\""; name is "tmp_1" (owned by scope until scope.deinit).
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const token_check = @import("token_check.zig");
const Allocator = std.mem.Allocator;

/// Identifier escaping and validation error set (`errors.IdentifierError`).
pub const Error = errors.IdentifierError;

/// Format `raw_name` as a safe Zig declaration or binding identifier using `std.zig.fmtId`.
///
/// Ordinary identifiers pass through unchanged. Keywords (`const`, `error`, `anytype`),
/// primitives (`type`, `u32`, `true`, `null`), bare `_`, leading digits, and punctuation are
/// escaped with `@"..."`. The caller owns the returned slice and frees it with `allocator`.
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `raw_name` is empty, `error.InvalidIdentifier` when
/// `raw_name` contains a NUL byte (`0x00`), or `error.OutOfMemory` on allocation failure.
pub fn escape(allocator: Allocator, raw_name: []const u8) (Allocator.Error || Error)![]u8 {
    return escapeWithFlags(allocator, raw_name, .{});
}

/// Format `raw_name` as a safe capture or parameter identifier, preserving bare `_`.
///
/// Identical to `escape` except `"_"` remains `"_"` instead of `@"_"` so discard captures
/// (`|_|`) and unused parameters (`_: T`) stay idiomatic. The caller owns the returned slice.
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `raw_name` is empty, `error.InvalidIdentifier` when
/// `raw_name` contains a NUL byte (`0x00`), or `error.OutOfMemory` on allocation failure.
pub fn escapeCapture(allocator: Allocator, raw_name: []const u8) (Allocator.Error || Error)![]u8 {
    return escapeWithFlags(allocator, raw_name, .{ .allow_underscore = true });
}

fn escapeWithFlags(
    allocator: Allocator,
    raw_name: []const u8,
    flags: std.zig.FormatId.Flags,
) (Allocator.Error || Error)![]u8 {
    if (raw_name.len == 0) return error.EmptyIdentifier;
    if (std.mem.indexOfScalar(u8, raw_name, 0) != null) return error.InvalidIdentifier;
    return std.fmt.allocPrint(allocator, "{f}", .{std.zig.fmtIdFlags(raw_name, flags)});
}

/// Verify that `spelling` is a single valid Zig `.identifier` token consuming all bytes.
///
/// Accepts plain identifiers (including primitives such as `u32`, `type`, `true`, `false`,
/// `null`, `undefined`, and `_`) and valid quoted `@"..."` identifiers whose decoded contents
/// are non-empty and contain no NUL bytes. Rejects leading/trailing whitespace, keywords
/// (`const`, `anytype`, `comptime`), multi-token input, `@""`, and `@"\x00"` / `@"\u{0}"`.
/// Allocates nothing.
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `spelling` is empty, or `error.InvalidIdentifier`
/// when `spelling` is not a single legal Zig identifier token.
pub fn validate(spelling: []const u8) Error!void {
    if (spelling.len == 0) return error.EmptyIdentifier;
    if (std.zig.isValidId(spelling)) return;
    if (spelling.len >= 4 and spelling[0] == '@' and spelling[1] == '"') {
        if (token_check.validateQuotedString(spelling[1..], true)) return;
    }
    return error.InvalidIdentifier;
}

/// Verify that `spelling` is a single valid Zig `.builtin` token (for example `@Vector`).
///
/// Matches Zig `0.17.0`'s tokenizer grammar: `@` followed by `[a-zA-Z_][a-zA-Z0-9_]*` with
/// no surrounding whitespace or arguments (permits keywords after `@`, such as `@export`).
/// Allocates nothing.
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `spelling` is empty, or `error.InvalidIdentifier`
/// when `spelling` is not a single `.builtin` token.
pub fn validateBuiltin(spelling: []const u8) Error!void {
    if (spelling.len == 0) return error.EmptyIdentifier;
    if (spelling.len < 2 or spelling[0] != '@') return error.InvalidIdentifier;
    for (spelling[1..], 0..) |byte, offset| switch (byte) {
        'a'...'z', 'A'...'Z', '_' => {},
        '0'...'9' => if (offset == 0) return error.InvalidIdentifier,
        else => return error.InvalidIdentifier,
    };
}

/// Validate `spelling` and return its decoded raw identifier bytes owned by `allocator`.
///
/// Plain identifiers copy verbatim (`"tmp_0"` → `"tmp_0"`); quoted identifiers unescape
/// their `@"..."` contents (`"@\"tmp_0\""` and `"@\"\\x74mp_0\""` both → `"tmp_0"`).
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier`, `error.InvalidIdentifier`, or `error.OutOfMemory`.
pub fn decode(allocator: Allocator, spelling: []const u8) (Allocator.Error || Error)![]u8 {
    try validate(spelling);
    if (spelling[0] == '@') {
        const quoted = spelling[1..];
        return std.zig.string_literal.parseAlloc(allocator, quoted) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return error.InvalidIdentifier,
        };
    }
    return allocator.dupe(u8, spelling);
}

/// Deterministic, collision-free fresh-name allocator for one lexical scope.
///
/// Tracks reserved identifiers normalized by their decoded raw bytes — so `tmp_0`,
/// `@"tmp_0"`, and `@"\x74mp_0"` all refer to the same identifier — alongside monotonically
/// increasing per-prefix counters. Repeated runs with the same calls always produce identical
/// escaped names (`prefix_0`, `prefix_1`, …), skipping any reserved identifier. Hash maps are
/// queried by exact key only and are never iterated to determine output ordering.
///
/// This is a syntactic scope helper, not full Zig name resolution or hygiene across nested
/// scopes. Initialize with `.empty`, pass the same allocator to every mutating call, and
/// release all owned spellings and map storage with `deinit(allocator)`.
pub const NameScope = struct {
    /// Map from decoded raw identifier bytes to stored spelling (both owned by the scope;
    /// when raw bytes equal the stored spelling, both share one allocation).
    reserved: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Per-prefix next candidate index; keys are owned copies of raw prefixes.
    counters: std.StringHashMapUnmanaged(usize) = .empty,

    /// Empty scope owning no allocations.
    pub const empty: NameScope = .{};

    /// Release all reserved identifiers, spellings, prefix keys, and hash-map buffers.
    pub fn deinit(self: *NameScope, allocator: Allocator) void {
        var reserved_iter = self.reserved.iterator();
        while (reserved_iter.next()) |entry| {
            const raw_key = entry.key_ptr.*;
            const stored = entry.value_ptr.*;
            if (stored.ptr != raw_key.ptr) allocator.free(stored);
            allocator.free(raw_key);
        }
        self.reserved.deinit(allocator);
        var counter_iter = self.counters.keyIterator();
        while (counter_iter.next()) |key| allocator.free(key.*);
        self.counters.deinit(allocator);
        self.* = .empty;
    }

    /// Report whether `spelling` (raw or `@"..."`-quoted) collides with a reserved identifier.
    ///
    /// Valid `@"..."` spellings are decoded without allocating (so `contains("tmp_0")`,
    /// `contains("@\"tmp_0\"")`, and `contains("@\"\\x74mp_0\"")` agree); all other inputs
    /// (including raw names starting with `@`, such as `"@path"`) match directly against
    /// reserved raw names.
    pub fn contains(self: *const NameScope, spelling: []const u8) bool {
        if (spelling.len == 0) return false;
        if (spelling.len >= 4 and spelling[0] == '@' and spelling[1] == '"') {
            const quoted = spelling[1..];
            if (token_check.validateQuotedString(quoted, true)) {
                var stack_buf: [256]u8 = undefined;
                if (quoted.len - 2 <= stack_buf.len) {
                    var fixed_writer: std.Io.Writer = .fixed(&stack_buf);
                    const parsed = std.zig.string_literal.parseWrite(&fixed_writer, quoted) catch {
                        return false;
                    };
                    return parsed == .success and self.reserved.contains(fixed_writer.buffered());
                }
                var iter = self.reserved.keyIterator();
                while (iter.next()) |key| {
                    if (token_check.quotedStringEquals(quoted, key.*)) return true;
                }
                return false;
            }
        }
        return self.reserved.contains(spelling);
    }

    /// Escape `raw_name` via `Identifier.escape` and reserve its decoded identity in this scope.
    ///
    /// Idempotent when the identifier is already reserved (including under a quoted spelling).
    /// Returns the stored canonical escaped slice, valid until `deinit`.
    ///
    /// ### Errors
    ///
    /// Returns `error.EmptyIdentifier`, `error.InvalidIdentifier`, or `error.OutOfMemory`.
    pub fn reserve(
        self: *NameScope,
        allocator: Allocator,
        raw_name: []const u8,
    ) (Allocator.Error || Error)![]const u8 {
        if (raw_name.len == 0) return error.EmptyIdentifier;
        if (std.mem.indexOfScalar(u8, raw_name, 0) != null) return error.InvalidIdentifier;
        if (self.reserved.get(raw_name)) |existing| return existing;
        const owned_raw = try allocator.dupe(u8, raw_name);
        return self.insertDecodedOwned(allocator, owned_raw);
    }

    /// Validate an already-formatted `spelling` via `Identifier.validate` and reserve its
    /// decoded identity in this scope.
    ///
    /// Normalizes quoted forms (`@"tmp_0"`, `@"\x74mp_0"`) to the same identity as `tmp_0`
    /// so later `fresh` calls cannot collide with them. Idempotent when already reserved.
    /// Returns the stored canonical escaped binding slice (for example `"tmp_0"` or `@"u32"`),
    /// valid until `deinit`.
    ///
    /// ### Errors
    ///
    /// Returns `error.EmptyIdentifier`, `error.InvalidIdentifier`, or `error.OutOfMemory`.
    pub fn reserveRaw(
        self: *NameScope,
        allocator: Allocator,
        spelling: []const u8,
    ) (Allocator.Error || Error)![]const u8 {
        const decoded = try decode(allocator, spelling);
        if (self.reserved.get(decoded)) |existing| {
            allocator.free(decoded);
            return existing;
        }
        return self.insertDecodedOwned(allocator, decoded);
    }

    /// Generate the next deterministic unused identifier `{raw_prefix}_{counter}` (escaped).
    ///
    /// Starts at `0` for each distinct `raw_prefix`, skipping any candidate whose decoded
    /// identity is already reserved (including via quoted `reserveRaw`), records the chosen
    /// identifier in the scope, and returns its stored escaped slice (valid until `deinit`).
    ///
    /// ### Errors
    ///
    /// Returns `error.EmptyIdentifier` for an empty prefix, `error.InvalidIdentifier` when
    /// `raw_prefix` contains a NUL byte, `error.IndexOverflow` if the prefix counter would
    /// overflow `usize`, or `error.OutOfMemory`.
    pub fn fresh(
        self: *NameScope,
        allocator: Allocator,
        raw_prefix: []const u8,
    ) (Allocator.Error || Error || errors.IndexError)![]const u8 {
        if (raw_prefix.len == 0) return error.EmptyIdentifier;
        if (std.mem.indexOfScalar(u8, raw_prefix, 0) != null) return error.InvalidIdentifier;

        // Pre-reserve map capacity so counter and reserved updates commit cleanly on OOM.
        try self.reserved.ensureUnusedCapacity(allocator, 1);
        const existing_counter = self.counters.getPtr(raw_prefix);
        if (existing_counter == null) try self.counters.ensureUnusedCapacity(allocator, 1);

        var counter: usize = if (existing_counter) |ptr| ptr.* else 0;
        while (true) {
            const raw_candidate = try std.fmt.allocPrint(
                allocator,
                "{s}_{d}",
                .{ raw_prefix, counter },
            );
            if (!self.reserved.contains(raw_candidate)) {
                errdefer allocator.free(raw_candidate);
                const next_counter = std.math.add(usize, counter, 1) catch {
                    return error.IndexOverflow;
                };
                const escaped = try escapeOwnedOrReuse(allocator, raw_candidate);
                errdefer if (escaped.ptr != raw_candidate.ptr) allocator.free(escaped);

                if (existing_counter) |ptr| {
                    ptr.* = next_counter;
                } else {
                    const owned_prefix = try allocator.dupe(u8, raw_prefix);
                    self.counters.putAssumeCapacityNoClobber(owned_prefix, next_counter);
                }
                self.reserved.putAssumeCapacityNoClobber(raw_candidate, escaped);
                return escaped;
            }
            allocator.free(raw_candidate);
            counter = std.math.add(usize, counter, 1) catch return error.IndexOverflow;
        }
    }

    fn insertDecodedOwned(
        self: *NameScope,
        allocator: Allocator,
        owned_raw: []u8,
    ) (Allocator.Error || Error)![]const u8 {
        errdefer allocator.free(owned_raw);
        const stored = try escapeOwnedOrReuse(allocator, owned_raw);
        errdefer if (stored.ptr != owned_raw.ptr) allocator.free(stored);

        try self.reserved.putNoClobber(allocator, owned_raw, stored);
        return stored;
    }
};

fn escapeOwnedOrReuse(allocator: Allocator, owned_raw: []u8) (Allocator.Error || Error)![]u8 {
    if (std.zig.isValidId(owned_raw) and
        !std.zig.isPrimitive(owned_raw) and
        !std.zig.isUnderscore(owned_raw))
    {
        return owned_raw;
    }
    return escape(allocator, owned_raw);
}
