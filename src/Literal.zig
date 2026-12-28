//! Safe typed literal constructors and single-token literal validators for `Expression`.
//!
//! Covers arbitrary-width unsigned and signed integers (`u8`..`u256`, `i8`..`i256`,
//! `comptime_int`), finite floating-point literals (`f16`..`f128`, `comptime_float`),
//! arbitrary-width decimal and hexadecimal bigint strings, escaped Zig
//! string and character literals, and zero-allocation `bool` / `null` / `undefined` values.
//!
//! ## Constructors and validators
//!
//! - `uint(allocator, base, value)` formats unsigned integers and nonnegative `comptime_int`
//!   values in `.decimal` (`42`) or lowercase `.hex` (`0x2a`).
//! - `int(allocator, value)` formats any signed, unsigned, or `comptime_int` integer, wrapping
//!   negative magnitudes structurally in `.unary = .{ .operator = .negation, ... }`.
//! - `float(allocator, value)` formats any finite Zig float or `comptime_float` with full
//!   round-trip precision, rejecting `NaN` and infinities with `error.InvalidLiteral` and
//!   wrapping negative values (including `-0.0`) in `.unary = .{ .operator = .negation, ... }`.
//! - `bigUint(allocator, base, digits)` validates and formats arbitrary-width decimal or hex
//!   digit strings without allocating on invalid input.
//! - `string` and `char` escape arbitrary bytes and Unicode scalar values via Zig `0.17.0`'s
//!   `std.zig.fmtString` and `std.zig.fmtChar`.
//! - `validate(kind, spelling)` verifies single-token `.number`, `.integer`, `.float`,
//!   `.string`, and `.char` spellings with zero heap allocation.
//!
//! ## Ownership and errors
//!
//! Allocating helpers (`uint`, `int`, `float`, `bigUint`, `string`, `char`) allocate token
//! spellings — and, for negative values in `int`/`float`, the inner magnitude `Expression`
//! node — using `allocator`. Supply a parent arena allocator (such as `Builder.allocator()` or a
//! caller-managed `std.heap.ArenaAllocator`) so descriptor allocations are released together
//! after emission. Individual spellings do not need per-expression `deinit` when arena-owned;
//! if allocated from a general-purpose allocator, free `.integer_literal`/`.float_literal`/
//! `.string_literal`/`.char_literal` (and, for negative `int`/`float`, `.unary.operand` too).
//!
//! `boolean`, `null_value`, `undefined_value`, and `validate` allocate nothing.
//! Non-allocation validation errors use `errors.LiteralError` (aliased here as `Error`).
//! All constructors and validators follow Zig `0.17.0`'s exact tokenizer and literal grammar
//! (`std.zig.parseNumberLiteral`, `std.zig.parseCharLiteral`, `std.zig.fmtString`, and
//! `std.zig.fmtChar`).
//!
//! ## Example
//!
//! Inside a function with `std`, an arena `allocator`, and `const Literal = zast.Literal;`:
//!
//! ```zig
//! const prime = try Literal.uint(allocator, .hex, @as(u64, 0xffffffff00000001));
//! const min_i64 = try Literal.int(allocator, std.math.minInt(i64));
//! const label = try Literal.string(allocator, "line1\nline2");
//! // prime -> 0xffffffff00000001
//! // min_i64 -> -9223372036854775808 (structural unary .negation over positive magnitude)
//! // label -> "line1\nline2"
//! ```

const std = @import("std");
const errors = @import("errors.zig");
const Expression = @import("Expression.zig").Expression;
const token_check = @import("token_check.zig");
const Allocator = std.mem.Allocator;
const LitError = Allocator.Error || Error;

/// Literal formatting and validation error set (`errors.LiteralError`).
pub const Error = errors.LiteralError;

/// Radix selector for `uint` and `bigUint`: `.decimal` (`42`) or lowercase `0x`-prefixed
/// `.hex` (`0x2a`).
pub const Base = enum { decimal, hex };

/// Single-token literal grammar selector for `validate`:
/// - `.number`: any valid Zig integer or float literal (`std.zig.parseNumberLiteral`).
/// - `.integer`: any valid nonnegative Zig integer literal (decimal, hex, octal, or binary).
/// - `.float`: any valid nonnegative Zig floating-point literal (decimal or hex float).
/// - `.string`: double-quoted Zig string literal (`"..."`).
/// - `.char`: single-quoted Zig character literal (`'a'`, `'\n'`, `'\u{1f600}'`).
pub const Kind = enum { number, integer, float, string, char };

/// Format a nonnegative integer (`u8`..`u256`, `usize`, or nonnegative `comptime_int`)
/// as a decimal (`.decimal`) or lowercase `0x...` hexadecimal (`.hex`) `.integer_literal`.
///
/// Rejects signed integer types and negative `comptime_int` values at compile time.
/// The caller owns the allocated digit slice in `allocator` (typically an arena).
///
/// ### Errors
///
/// Returns `error.OutOfMemory` on allocation failure.
pub fn uint(allocator: Allocator, comptime base: Base, value: anytype) Allocator.Error!Expression {
    const ValueType = @TypeOf(value);
    const valid = switch (@typeInfo(ValueType)) {
        .comptime_int => value >= 0,
        .int => |info| info.signedness == .unsigned,
        else => false,
    };
    if (!valid) @compileError("expected nonnegative integer, found " ++ @typeName(ValueType));
    const fmt = if (base == .hex) "0x{x}" else "{d}";
    return .{ .integer_literal = try std.fmt.allocPrint(allocator, fmt, .{value}) };
}

fn wrapNegated(
    allocator: Allocator,
    magnitude: Expression,
    owned: []const u8,
) Allocator.Error!Expression {
    errdefer allocator.free(owned);
    const operand = try allocator.create(Expression);
    operand.* = magnitude;
    return .{ .unary = .{ .operator = .negation, .operand = operand } };
}

/// Format any signed, unsigned, or `comptime_int` integer as an `Expression`.
///
/// Nonnegative values emit `.integer_literal`. Negative values format the unsigned magnitude
/// via `@abs` (preventing overflow on `std.math.minInt(i64)`, `minInt(i128)`, `minInt(i256)`,
/// etc.) and wrap it structurally in `.unary = .{ .operator = .negation, .operand = ... }`.
/// Both the digit string and, when negative, the child `Expression` live in `allocator`.
pub fn int(allocator: Allocator, value: anytype) Allocator.Error!Expression {
    const ValueType = @TypeOf(value);
    const is_signed = switch (@typeInfo(ValueType)) {
        .comptime_int => value < 0,
        .int => |info| info.signedness == .signed,
        else => @compileError("expected integer, found " ++ @typeName(ValueType)),
    };
    const mag = if (!is_signed) value else if (ValueType == comptime_int) -value else @abs(value);
    const magnitude = try uint(allocator, .decimal, mag);
    if (!is_signed or value >= 0) return magnitude;
    return wrapNegated(allocator, magnitude, magnitude.integer_literal);
}

/// Format any finite Zig float (`f16`..`f128`) or `comptime_float` as an `Expression`.
///
/// Uses full-precision decimal rendering when it fits compactly (appending `.0` for whole
/// numbers so the token always parses as a float) and falls back to full-precision scientific
/// notation for extreme exponents. Negative values (including `-0.0`) wrap the positive
/// `.float_literal` structurally in `.unary = .{ .operator = .negation, .operand = ... }`.
///
/// Rejects non-float types at compile time and `NaN`/infinities before allocating.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` for `NaN` or infinity, or `error.OutOfMemory`.
pub fn float(allocator: Allocator, value: anytype) LitError!Expression {
    const ValueType = @TypeOf(value);
    const is_comptime = switch (@typeInfo(ValueType)) {
        .comptime_float => true,
        .float => false,
        else => @compileError("expected float, found " ++ @typeName(ValueType)),
    };
    const concrete = if (is_comptime) @as(f128, value) else value;
    if (!std.math.isFinite(concrete)) return error.InvalidLiteral;
    const is_neg = std.math.signbit(concrete);
    const mag = if (is_neg) -concrete else concrete;
    var buf: [64]u8 = undefined;
    const text = std.fmt.float.render(&buf, mag, .{ .mode = .decimal }) catch
        (std.fmt.float.render(&buf, mag, .{ .mode = .scientific }) catch unreachable);
    const suffix = if (std.mem.findAny(u8, text, ".eE") == null) ".0" else "";
    const owned = try std.fmt.allocPrint(allocator, "{s}{s}", .{ text, suffix });
    const magnitude: Expression = .{ .float_literal = owned };
    if (!is_neg) return magnitude;
    return wrapNegated(allocator, magnitude, owned);
}

/// Validate and format an arbitrary-width nonnegative integer string (`digits`) in `base`
/// into `allocator` as `.integer_literal`.
///
/// - `.decimal`: accepts Zig decimal integer syntax (including legal `_` separators) and
///   rejects leading zeros (`"01"`), signs (`"-1"`), base prefixes (`"0x10"`), floats,
///   whitespace, and invalid digits before allocating.
/// - `.hex`: accepts bare hex digits (`"ffffffff00000001"`) or a single lowercase `"0x"`
///   prefix (`"0xffffffff00000001"`) with optional legal `_` separators, always emitting a
///   `0x`-prefixed `.integer_literal`. Rejects empty input, uppercase `"0X"`, double prefixes,
///   signs, floats, and non-hex bytes before allocating.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` for invalid spellings or `error.OutOfMemory`.
pub fn bigUint(allocator: Allocator, base: Base, digits: []const u8) LitError!Expression {
    if (base == .decimal) {
        if (digits.len >= 2 and digits[0] == '0') return error.InvalidLiteral;
        try validate(.integer, digits);
        return .{ .integer_literal = try allocator.dupe(u8, digits) };
    }
    const body = if (std.mem.startsWith(u8, digits, "0x")) digits[2..] else digits;
    if (body.len == 0 or !std.ascii.isHex(body[0]) or !std.ascii.isHex(body[body.len - 1]))
        return error.InvalidLiteral;
    for (body[1..], body[0 .. body.len - 1]) |byte, prev| {
        if (!std.ascii.isHex(byte) and (byte != '_' or prev == '_')) return error.InvalidLiteral;
    }
    return .{ .integer_literal = try std.fmt.allocPrint(allocator, "0x{s}", .{body}) };
}

/// Quote and escape `raw_bytes` as a Zig `.string_literal` expression using `std.zig.fmtString`.
///
/// Handles arbitrary byte sequences including quotes, backslashes, newlines, NUL bytes,
/// ASCII controls, UTF-8 text, non-UTF-8 bytes (`\xNN`), and Unicode line endings.
pub fn string(allocator: Allocator, raw_bytes: []const u8) Allocator.Error!Expression {
    const fmt = std.zig.fmtString(raw_bytes);
    return .{ .string_literal = try std.fmt.allocPrint(allocator, "\"{f}\"", .{fmt}) };
}

/// Quote and escape `codepoint` as a Zig `.char_literal` expression using `std.zig.fmtChar`.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `codepoint` is not a valid Unicode scalar value
/// (`codepoint > 0x10ffff` or UTF-16 lone surrogate `0xd800..0xdfff`), or `error.OutOfMemory`.
pub fn char(allocator: Allocator, codepoint: u21) LitError!Expression {
    if (!std.unicode.utf8ValidCodepoint(codepoint)) return error.InvalidLiteral;
    const fmt = std.zig.fmtChar(codepoint);
    return .{ .char_literal = try std.fmt.allocPrint(allocator, "'{f}'", .{fmt}) };
}

/// Return a zero-allocation `true` or `false` expression.
pub fn boolean(value: bool) Expression {
    return .{ .identifier = if (value) "true" else "false" };
}

/// Zero-allocation `null` expression.
pub const null_value: Expression = .{ .identifier = "null" };

/// Zero-allocation `undefined` expression.
pub const undefined_value: Expression = .{ .identifier = "undefined" };

/// Verify that `spelling` is a single valid Zig literal of `kind` consuming all bytes.
///
/// - `.number`: any legal Zig integer or float literal via `std.zig.parseNumberLiteral`.
/// - `.integer`: any legal nonnegative Zig integer literal (decimal, hex, octal, or binary),
///   rejecting floats, signs, whitespace, leading zeros, and bad underscores.
/// - `.float`: any legal nonnegative Zig floating-point literal (decimal or hex float),
///   rejecting integers, signs, whitespace, trailing dots, and invalid exponents.
/// - `.string`: double-quoted Zig string literal validated via `token_check.checkQuoted`.
/// - `.char`: single-quoted Zig character literal validated via `std.zig.parseCharLiteral`.
///
/// Allocates nothing.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `spelling` is not a legal Zig literal of `kind`.
pub fn validate(kind: Kind, spelling: []const u8) Error!void {
    const valid = switch (kind) {
        .number, .integer, .float => spelling.len != 0 and std.ascii.isDigit(spelling[0]) and
            switch (std.zig.parseNumberLiteral(spelling)) {
                .int, .big_int => kind != .float,
                .float => kind != .integer,
                .failure => false,
            },
        .string => token_check.checkQuoted(spelling, false, .validate),
        .char => spelling.len >= 3 and spelling[0] == '\'' and
            spelling[spelling.len - 1] == '\'' and spelling[1] != '\'' and
            token_check.isLineTextByte(spelling[1]) and
            std.unicode.utf8ValidateSlice(spelling) and
            std.zig.parseCharLiteral(spelling) == .success,
    };
    if (!valid) return error.InvalidLiteral;
}
