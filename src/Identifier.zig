//! Safe Zig identifier escaping, single-token validation, and deterministic `NameScope`.
//!
//! `zast` emitters copy identifier spellings directly into `AstContext` without escaping.
//! Use this module when names come from external schemas, symbolic IR nodes, or loop-driven
//! lowering passes where keywords (`const`, `error`, `anytype`), primitives (`type`, `u32`),
//! punctuation, or untrusted text could otherwise break syntax or inject extra tokens.
//!
//! ## Escaping vs. validating
//!
//! - `escape` turns an arbitrary non-empty, NUL-free user name into a legal Zig identifier
//!   using `std.zig.fmtIdFlags`. Pass `.{}` for declarations and variable bindings (escaping
//!   keywords, primitives, `_`, hyphens, and leading digits as `@"..."`), or
//!   `.{ .allow_underscore = true }` to preserve bare `_` for discard captures (`|_|`) and
//!   unused parameters (`_: T`).
//! - `validateRaw` checks raw unescaped name bytes (non-empty and free of NUL).
//! - `validate(.identifier, spelling)` checks that an already-formatted spelling is a single
//!   valid Zig `.identifier` token (including unescaped primitives such as `u32`, `type`,
//!   `true`, `null`, `undefined`, and `_`, plus valid `@"..."` spellings), rejecting keywords
//!   (`const`, `anytype`, `comptime`) and multi-token injections (`"a; b"`).
//! - `validate(.builtin, spelling)` checks a single `.builtin` token (`@import`, `@Vector`,
//!   `@intCast`).
//!
//! ## Ownership and errors
//!
//! `validate` and `validateRaw` allocate nothing. `escape` and `decode` return a slice owned
//! by the caller (free with the supplied allocator or parent arena). `NameScope` uses
//! unmanaged storage initialized to `.empty`, owns copies of its reserved and generated
//! spellings, and releases all memory in `deinit(allocator)`. All non-allocation errors come
//! from `errors.IdentifierError` (aliased here as `Error`) and `errors.IndexError`.
//!
//! ## Example
//!
//! Inside a function with `std`, `allocator`, and `const Identifier = @import("zast").Identifier;`:
//!
//! ```zig
//! const escaped = try Identifier.escape(allocator, "const", .{});
//! defer allocator.free(escaped);
//! try Identifier.validate(.identifier, escaped);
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
const FormatFlags = std.zig.FormatId.Flags;
const IdError = Allocator.Error || Error;
const FreshError = IdError || errors.IndexError;

/// Identifier escaping and validation error set (`errors.IdentifierError`).
pub const Error = errors.IdentifierError;

/// Token kind validated by `validate`: `.identifier` for plain or `@"..."`-quoted Zig
/// identifiers, and `.builtin` for compiler `@builtin` tokens.
pub const Kind = enum { identifier, builtin };

/// Format `raw_name` as a safe Zig identifier using `std.zig.fmtIdFlags`.
///
/// Ordinary identifiers pass through unchanged. With `flags = .{}`, keywords (`const`,
/// `error`, `anytype`), primitives (`type`, `u32`, `true`, `null`), bare `_`, leading digits,
/// and punctuation are escaped with `@"..."`. Pass `.{ .allow_underscore = true }` to keep
/// bare `"_"` unescaped for discard captures (`|_|`) and unused parameters (`_: T`).
/// The caller owns the returned slice and frees it with `allocator`.
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `raw_name` is empty, `error.InvalidIdentifier` when
/// `raw_name` contains a NUL byte (`0x00`), or `error.OutOfMemory` on allocation failure.
pub fn escape(allocator: Allocator, raw_name: []const u8, flags: FormatFlags) IdError![]u8 {
    try validateRaw(raw_name);
    return std.fmt.allocPrint(allocator, "{f}", .{std.zig.fmtIdFlags(raw_name, flags)});
}

/// Reject an empty raw name or one containing an embedded NUL byte (`0x00`).
///
/// Allocates nothing. Useful before escaping raw user names or unquoted `extern` library
/// names (shared internally with `descriptor_check.externLibrary`).
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `raw_name` is empty, or `error.InvalidIdentifier`
/// when `raw_name` contains a NUL byte.
pub fn validateRaw(raw_name: []const u8) Error!void {
    if (raw_name.len == 0) return error.EmptyIdentifier;
    if (std.mem.findScalar(u8, raw_name, 0) != null) return error.InvalidIdentifier;
}

fn isQuotedId(spelling: []const u8) bool {
    return spelling.len >= 4 and spelling[0] == '@' and spelling[1] == '"';
}

/// Verify that `spelling` is a single valid Zig token of `kind` consuming all bytes.
///
/// - `.identifier`: accepts plain identifiers (including primitives such as `u32`, `type`,
///   `true`, `false`, `null`, `undefined`, and `_`) and valid quoted `@"..."` identifiers
///   whose decoded contents are non-empty and contain no NUL bytes. Rejects leading/trailing
///   whitespace, keywords (`const`, `anytype`, `comptime`), multi-token input, `@""`, and
///   `@"\x00"` / `@"\u{0}"`.
/// - `.builtin`: matches Zig `0.17.0`'s tokenizer grammar (`@` followed by
///   `[a-zA-Z_][a-zA-Z0-9_]*`, permitting keywords after `@` such as `@export`).
///
/// Allocates nothing.
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier` when `spelling` is empty, or `error.InvalidIdentifier`
/// when `spelling` is not a single legal token of `kind`.
pub fn validate(kind: Kind, spelling: []const u8) Error!void {
    if (spelling.len == 0) return error.EmptyIdentifier;
    const valid = switch (kind) {
        .identifier => std.zig.isValidId(spelling) or
            (isQuotedId(spelling) and token_check.checkQuoted(spelling[1..], true, .validate)),
        .builtin => spelling.len >= 2 and spelling[0] == '@' and
            (std.zig.isValidId(spelling[1..]) or
                std.zig.Token.getKeyword(spelling[1..]) != null),
    };
    if (!valid) return error.InvalidIdentifier;
}

/// Validate `spelling` as `.identifier` and return its decoded raw bytes owned by `allocator`.
///
/// Plain identifiers copy verbatim (`"tmp_0"` → `"tmp_0"`); quoted identifiers unescape
/// their `@"..."` contents (`"@\"tmp_0\""` and `"@\"\\x74mp_0\""` both → `"tmp_0"`).
///
/// ### Errors
///
/// Returns `error.EmptyIdentifier`, `error.InvalidIdentifier`, or `error.OutOfMemory`.
pub fn decode(allocator: Allocator, spelling: []const u8) IdError![]u8 {
    try validate(.identifier, spelling);
    if (spelling[0] != '@') return allocator.dupe(u8, spelling);
    return std.zig.string_literal.parseAlloc(allocator, spelling[1..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return error.InvalidIdentifier,
    };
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
    const Self = @This();

    /// Map from decoded raw identifier bytes to stored spelling (both owned by the scope;
    /// when raw bytes equal the stored spelling, both share one allocation).
    reserved: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Per-prefix next candidate index; keys are owned copies of raw prefixes.
    counters: std.StringHashMapUnmanaged(usize) = .empty,

    /// Empty scope owning no allocations.
    pub const empty: NameScope = .{};

    /// Release all reserved identifiers, spellings, prefix keys, and hash-map buffers.
    pub fn deinit(self: *Self, allocator: Allocator) void {
        var iter = self.reserved.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.*.ptr != entry.key_ptr.*.ptr) allocator.free(entry.value_ptr.*);
            allocator.free(entry.key_ptr.*);
        }
        self.reserved.deinit(allocator);
        var keys = self.counters.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.counters.deinit(allocator);
        self.* = .empty;
    }

    /// Report whether `spelling` (raw or `@"..."`-quoted) collides with a reserved identifier.
    ///
    /// Valid `@"..."` spellings are decoded without allocating (so `contains("tmp_0")`,
    /// `contains("@\"tmp_0\"")`, and `contains("@\"\\x74mp_0\"")` agree); all other inputs
    /// (including raw names starting with `@`, such as `"@path"`) match directly against
    /// reserved raw names.
    pub fn contains(self: *const Self, spelling: []const u8) bool {
        if (isQuotedId(spelling)) {
            var hasher = std.hash.Wyhash.init(0);
            if (token_check.checkQuoted(spelling[1..], true, .{ .hash = &hasher })) {
                const adapter: QuotedIdAdapter = .{ .digest = hasher.final() };
                return self.reserved.containsAdapted(spelling[1..], adapter);
            }
        }
        return self.reserved.contains(spelling);
    }

    const QuotedIdAdapter = struct {
        digest: u64,
        pub fn hash(self: QuotedIdAdapter, _: []const u8) u64 {
            return self.digest;
        }
        pub fn eql(_: QuotedIdAdapter, quoted: []const u8, stored: []const u8) bool {
            return token_check.checkQuoted(quoted, true, .{ .equals = stored });
        }
    };

    /// Escape `raw_name` via `Identifier.escape` and reserve its decoded identity in this scope.
    ///
    /// Idempotent when the identifier is already reserved (including under a quoted spelling).
    /// Returns the stored canonical escaped slice, valid until `deinit`.
    ///
    /// ### Errors
    ///
    /// Returns `error.EmptyIdentifier`, `error.InvalidIdentifier`, or `error.OutOfMemory`.
    pub fn reserve(self: *Self, allocator: Allocator, raw_name: []const u8) IdError![]const u8 {
        try validateRaw(raw_name);
        return self.reserved.get(raw_name) orelse
            self.insertDecodedOwned(allocator, try allocator.dupe(u8, raw_name));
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
    pub fn reserveRaw(self: *Self, allocator: Allocator, spelling: []const u8) IdError![]const u8 {
        const decoded = try decode(allocator, spelling);
        if (self.reserved.get(decoded)) |existing| {
            allocator.free(decoded);
            return existing;
        }
        return self.insertDecodedOwned(allocator, decoded);
    }

    /// Uncommitted deterministic fresh-name candidate returned by `NameScope.peekFresh`.
    ///
    /// Pass to `commitFresh` to reserve the candidate and advance the prefix counter, or
    /// release `raw` with `allocator.free(candidate.raw)` if emission is aborted.
    pub const FreshCandidate = struct {
        /// Unescaped raw candidate name (`"{raw_prefix}_{counter}"`), owned until commit/free.
        raw: []u8,
        /// Next counter value to store for `raw_prefix` when committed.
        next_counter: usize,
    };

    /// Compute the next deterministic unused `{raw_prefix}_{counter}` candidate without
    /// mutating this scope.
    ///
    /// Release `candidate.raw` with `allocator.free` if you do not pass it to `commitFresh`.
    ///
    /// ### Errors
    ///
    /// Returns `error.EmptyIdentifier`, `error.InvalidIdentifier`, `error.IndexOverflow`,
    /// or `error.OutOfMemory`.
    pub fn peekFresh(
        self: *const Self,
        allocator: Allocator,
        raw_prefix: []const u8,
    ) FreshError!FreshCandidate {
        try validateRaw(raw_prefix);
        var counter: usize = self.counters.get(raw_prefix) orelse 0;
        while (true) {
            const next = std.math.add(usize, counter, 1) catch return error.IndexOverflow;
            const raw = try std.fmt.allocPrint(allocator, "{s}_{d}", .{ raw_prefix, counter });
            if (!self.reserved.contains(raw)) return .{ .raw = raw, .next_counter = next };
            allocator.free(raw);
            counter = next;
        }
    }

    /// Commit a `FreshCandidate` previously returned by `peekFresh` into this scope,
    /// transferring ownership of `candidate.raw` and advancing `raw_prefix`'s counter.
    ///
    /// Frees `candidate.raw` automatically on error. Returns the stored canonical escaped slice.
    pub fn commitFresh(
        self: *Self,
        allocator: Allocator,
        raw_prefix: []const u8,
        candidate: FreshCandidate,
    ) IdError![]const u8 {
        var owns_raw = true;
        errdefer if (owns_raw) allocator.free(candidate.raw);
        try self.reserved.ensureUnusedCapacity(allocator, 1);
        const existing = self.counters.getPtr(raw_prefix);
        if (existing == null) try self.counters.ensureUnusedCapacity(allocator, 1);
        const prefix_key = if (existing == null) try allocator.dupe(u8, raw_prefix) else undefined;
        errdefer if (existing == null) allocator.free(prefix_key);

        owns_raw = false;
        const stored = if (self.reserved.get(candidate.raw)) |prev| prev_blk: {
            allocator.free(candidate.raw);
            break :prev_blk prev;
        } else try self.insertDecodedOwned(allocator, candidate.raw);
        if (existing) |ptr|
            ptr.* = @max(ptr.*, candidate.next_counter)
        else
            self.counters.putAssumeCapacityNoClobber(prefix_key, candidate.next_counter);
        return stored;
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
    pub fn fresh(self: *Self, allocator: Allocator, raw_prefix: []const u8) FreshError![]const u8 {
        const cand = try self.peekFresh(allocator, raw_prefix);
        return self.commitFresh(allocator, raw_prefix, cand);
    }

    fn insertDecodedOwned(self: *Self, allocator: Allocator, owned_raw: []u8) IdError![]const u8 {
        errdefer allocator.free(owned_raw);
        const plain = std.zig.isValidId(owned_raw) and !std.zig.isPrimitive(owned_raw) and
            !std.zig.isUnderscore(owned_raw);
        const stored = if (plain) owned_raw else try escape(allocator, owned_raw, .{});
        errdefer if (stored.ptr != owned_raw.ptr) allocator.free(stored);
        try self.reserved.putNoClobber(allocator, owned_raw, stored);
        return stored;
    }
};
