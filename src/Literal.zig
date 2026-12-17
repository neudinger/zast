//! Safe typed literal constructors and single-token literal validators for `Expression`.
//!
//! Covers arbitrary-width unsigned and signed integers (`u8`..`u256`, `i8`..`i256`,
//! `comptime_int`), arbitrary-width decimal and hexadecimal bigint strings, escaped Zig
//! string and character literals, and zero-allocation `bool` / `null` / `undefined` values.
//!
//! ## Ownership and errors
//!
//! Allocating helpers (`uint`, `uintHex`, `int`, `bigUintDecimal`, `bigUintHex`, `string`,
//! `char`) allocate token spellings — and, for negative integers in `int`, the inner
//! magnitude `Expression` node — using `allocator`. Supply a parent arena allocator (such as
//! `Builder.allocator()` or a caller-managed `std.heap.ArenaAllocator`) so descriptor
//! allocations are released together after emission.
//!
//! `boolean`, `nullValue`, `undefinedValue`, and all `validate*` functions allocate nothing.
//! Non-allocation validation errors use `errors.LiteralError` (aliased here as `Error`).
//!
//! ## Example
//!
//! Inside a function with `std`, an arena `allocator`, and `const Literal = zast.Literal;`:
//!
//! ```zig
//! const prime = try Literal.uintHex(allocator, @as(u64, 0xffffffff00000001));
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

/// Literal formatting and validation error set (`errors.LiteralError`).
pub const Error = errors.LiteralError;

/// Format a nonnegative integer (`u8`..`u256`, `usize`, or nonnegative `comptime_int`)
/// as a decimal `.integer_literal` expression.
///
/// Rejects signed integer types and negative `comptime_int` values at compile time.
pub fn uint(allocator: Allocator, value: anytype) Allocator.Error!Expression {
    return formatUnsigned(allocator, "{d}", value);
}

/// Format a nonnegative integer (`u8`..`u256`, `usize`, or nonnegative `comptime_int`)
/// as a lowercase hexadecimal `0x...` `.integer_literal` expression.
///
/// Rejects signed integer types and negative `comptime_int` values at compile time.
pub fn uintHex(allocator: Allocator, value: anytype) Allocator.Error!Expression {
    return formatUnsigned(allocator, "0x{x}", value);
}

fn formatUnsigned(
    allocator: Allocator,
    comptime format_str: []const u8,
    value: anytype,
) Allocator.Error!Expression {
    const ValueType = @TypeOf(value);
    switch (@typeInfo(ValueType)) {
        .comptime_int => if (value < 0) {
            @compileError("Literal.uint/uintHex requires a nonnegative comptime_int");
        },
        .int => |info| if (info.signedness != .unsigned) {
            @compileError("Literal.uint/uintHex expects an unsigned integer, found " ++
                @typeName(ValueType));
        },
        else => @compileError(
            "Literal.uint/uintHex expects an unsigned integer or comptime_int, found " ++
                @typeName(ValueType),
        ),
    }
    return .{ .integer_literal = try std.fmt.allocPrint(allocator, format_str, .{value}) };
}

/// Format any signed, unsigned, or `comptime_int` integer as an `Expression`.
///
/// Nonnegative values emit `.integer_literal`. Negative values format the unsigned magnitude
/// via `@abs` (preventing overflow on `std.math.minInt(i64)`, `minInt(i128)`, `minInt(i256)`,
/// etc.) and wrap it structurally in `.unary = .{ .operator = .negation, .operand = ... }`.
/// Both the digit string and, when negative, the child `Expression` live in `allocator`.
pub fn int(allocator: Allocator, value: anytype) Allocator.Error!Expression {
    const ValueType = @TypeOf(value);
    return switch (@typeInfo(ValueType)) {
        .comptime_int => if (value >= 0) uint(allocator, value) else makeNegated(allocator, -value),
        .int => |info| if (info.signedness == .unsigned)
            uint(allocator, value)
        else if (value >= 0)
            uint(allocator, @abs(value))
        else
            makeNegated(allocator, @abs(value)),
        else => @compileError("Literal.int expects an integer or comptime_int, found " ++
            @typeName(ValueType)),
    };
}

fn makeNegated(allocator: Allocator, magnitude_value: anytype) Allocator.Error!Expression {
    const digits = try std.fmt.allocPrint(allocator, "{d}", .{magnitude_value});
    errdefer allocator.free(digits);
    const magnitude = try allocator.create(Expression);
    magnitude.* = .{ .integer_literal = digits };
    return .{ .unary = .{ .operator = .negation, .operand = magnitude } };
}

/// Validate and copy an arbitrary-width nonnegative base-10 integer spelling (`digits`)
/// into `allocator` as `.integer_literal`.
///
/// Accepts Zig decimal integer syntax (including legal `_` digit separators) and rejects
/// leading zeros (`"01"`), signs (`"-1"`), base prefixes (`"0x10"`), floats (`"1.0"`),
/// whitespace, and invalid digits before allocating.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` for invalid decimal spellings or `error.OutOfMemory`.
pub fn bigUintDecimal(
    allocator: Allocator,
    digits: []const u8,
) (Allocator.Error || Error)!Expression {
    if (digits.len >= 2 and digits[0] == '0') return error.InvalidLiteral;
    try validateIntegerLiteral(digits);
    return .{ .integer_literal = try allocator.dupe(u8, digits) };
}

/// Validate and format an arbitrary-width nonnegative hexadecimal integer (`hex_digits`)
/// into `allocator` as a `0x`-prefixed `.integer_literal`.
///
/// Accepts either bare hex digits (`"ffffffff00000001"`) or a single lowercase `"0x"`
/// prefix (`"0xffffffff00000001"`), with optional legal `_` separators between hex digits.
/// Rejects empty input, uppercase `"0X"`, double prefixes, signs, floats, and non-hex bytes
/// before allocating.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` for invalid hexadecimal spellings or `error.OutOfMemory`.
pub fn bigUintHex(
    allocator: Allocator,
    hex_digits: []const u8,
) (Allocator.Error || Error)!Expression {
    const body = if (std.mem.startsWith(u8, hex_digits, "0x")) hex_digits[2..] else hex_digits;
    if (body.len == 0 or !std.ascii.isHex(body[0])) return error.InvalidLiteral;
    var saw_underscore = false;
    for (body) |byte| {
        if (byte == '_') {
            if (saw_underscore) return error.InvalidLiteral;
            saw_underscore = true;
        } else if (std.ascii.isHex(byte)) {
            saw_underscore = false;
        } else return error.InvalidLiteral;
    }
    if (saw_underscore) return error.InvalidLiteral;
    return .{ .integer_literal = try std.fmt.allocPrint(allocator, "0x{s}", .{body}) };
}

/// Quote and escape `raw_bytes` as a Zig `.string_literal` expression using `std.zig.fmtString`.
///
/// Handles arbitrary byte sequences including quotes, backslashes, newlines, NUL bytes,
/// ASCII controls, UTF-8 text, non-UTF-8 bytes (`\xNN`), and Unicode line endings.
pub fn string(allocator: Allocator, raw_bytes: []const u8) Allocator.Error!Expression {
    return .{ .string_literal = try std.fmt.allocPrint(
        allocator,
        "\"{f}\"",
        .{std.zig.fmtString(raw_bytes)},
    ) };
}

/// Quote and escape `codepoint` as a Zig `.char_literal` expression using `std.zig.fmtChar`.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `codepoint > 0x10ffff` (outside Unicode codepoint
/// range accepted by Zig `0.17.0`), or `error.OutOfMemory`.
pub fn char(allocator: Allocator, codepoint: u21) (Allocator.Error || Error)!Expression {
    if (codepoint > 0x10ffff) return error.InvalidLiteral;
    return .{ .char_literal = try std.fmt.allocPrint(
        allocator,
        "'{f}'",
        .{std.zig.fmtChar(codepoint)},
    ) };
}

/// Return a zero-allocation `true` or `false` expression.
pub fn boolean(value: bool) Expression {
    return .{ .identifier = if (value) "true" else "false" };
}

/// Return a zero-allocation `null` expression.
pub fn nullValue() Expression {
    return .{ .identifier = "null" };
}

/// Return a zero-allocation `undefined` expression.
pub fn undefinedValue() Expression {
    return .{ .identifier = "undefined" };
}

/// Verify that `spelling` is a single valid Zig integer or float literal consuming all bytes.
///
/// Uses Zig `0.17.0`'s `std.zig.parseNumberLiteral` (plus `std.fmt.parseFloat` for floats).
/// Rejects signs, whitespace, leading zeros, invalid base prefixes, bad underscores, and
/// trailing tokens. Allocates nothing.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `spelling` is not a legal Zig number literal.
pub fn validateNumberLiteral(spelling: []const u8) Error!void {
    return validateNumber(spelling, true);
}

/// Verify that `spelling` is a single valid nonnegative Zig integer literal (decimal, hex,
/// octal, or binary) consuming all bytes. Rejects floats and all invalid spellings.
/// Allocates nothing.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `spelling` is not a legal Zig integer literal.
pub fn validateIntegerLiteral(spelling: []const u8) Error!void {
    return validateNumber(spelling, false);
}

fn validateNumber(spelling: []const u8, allow_float: bool) Error!void {
    if (spelling.len == 0 or !std.ascii.isDigit(spelling[0])) return error.InvalidLiteral;
    switch (std.zig.parseNumberLiteral(spelling)) {
        .int, .big_int => {},
        .float => {
            if (!allow_float) return error.InvalidLiteral;
            _ = std.fmt.parseFloat(f128, spelling) catch return error.InvalidLiteral;
        },
        .failure => return error.InvalidLiteral,
    }
}

/// Verify that `spelling` is a single valid double-quoted Zig string literal consuming all bytes.
///
/// Checks Zig `0.17.0` tokenizer rules and every escape sequence via `string_literal.parseWrite`.
/// Allocates nothing.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `spelling` is not a legal Zig string literal.
pub fn validateStringLiteral(spelling: []const u8) Error!void {
    if (!token_check.validateQuotedString(spelling, false)) return error.InvalidLiteral;
}

/// Verify that `spelling` is a single valid single-quoted Zig char literal consuming all bytes.
///
/// Checks Zig `0.17.0` tokenizer rules and `std.zig.parseCharLiteral`. Allocates nothing.
///
/// ### Errors
///
/// Returns `error.InvalidLiteral` when `spelling` is not a legal Zig character literal.
pub fn validateCharLiteral(spelling: []const u8) Error!void {
    if (!token_check.hasSingleQuotedSpan(spelling, '\'', 3)) return error.InvalidLiteral;
    if (!std.unicode.utf8ValidateSlice(spelling)) return error.InvalidLiteral;
    if (std.zig.parseCharLiteral(spelling) != .success) return error.InvalidLiteral;
}
