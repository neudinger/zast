//! Package-internal single-token quoted string and character span validators.
//!
//! Shared by `Identifier.validate` (for `@"..."` quoted identifiers) and
//! `Literal.validateStringLiteral` / `Literal.validateCharLiteral`. Not re-exported
//! from `root.zig`.

const std = @import("std");

/// Verify that `spelling` is a single delimited span (`"..."` or `'...'`) with no
/// unescaped inner delimiters, stray trailing backslashes, or raw ASCII control bytes
/// (`0x00..0x1f`, `0x7f`), matching Zig `0.17.0`'s tokenizer states.
pub fn hasSingleQuotedSpan(spelling: []const u8, quote: u8, min_len: usize) bool {
    if (spelling.len < min_len or spelling[0] != quote or spelling[spelling.len - 1] != quote) {
        return false;
    }
    const inner_end = spelling.len - 1;
    var index: usize = 1;
    while (index < inner_end) {
        const byte = spelling[index];
        if (byte == '\\') {
            if (index + 1 >= inner_end) return false;
            const escaped = spelling[index + 1];
            if (escaped <= 0x1f or escaped == 0x7f) return false;
            index += 2;
            continue;
        }
        if (byte == quote or byte <= 0x1f or byte == 0x7f) return false;
        index += 1;
    }
    return true;
}

/// Unbuffered sink inspecting decoded `string_literal.parseWrite` bytes without allocating.
const DecodedSink = struct {
    mode: union(enum) {
        validate: struct {
            reject_null: bool,
            has_bytes: bool = false,
        },
        match: struct {
            expected: []const u8,
            offset: usize = 0,
        },
    },
    writer: std.Io.Writer,

    fn drain(
        writer: *std.Io.Writer,
        slices: []const []const u8,
        splat: usize,
    ) std.Io.Writer.Error!usize {
        const self: *DecodedSink = @fieldParentPtr("writer", writer);
        var consumed: usize = 0;
        for (slices, 0..) |chunk, pos| {
            const count: usize = if (pos + 1 == slices.len) splat else 1;
            if (count == 0 or chunk.len == 0) continue;
            switch (self.mode) {
                .validate => |*state| {
                    state.has_bytes = true;
                    if (state.reject_null and std.mem.indexOfScalar(u8, chunk, 0) != null) {
                        return error.WriteFailed;
                    }
                },
                .match => |*state| for (0..count) |_| {
                    if (state.offset + chunk.len > state.expected.len) return error.WriteFailed;
                    if (!std.mem.eql(u8, state.expected[state.offset..][0..chunk.len], chunk)) {
                        return error.WriteFailed;
                    }
                    state.offset += chunk.len;
                },
            }
            consumed += chunk.len * count;
        }
        return consumed;
    }

    fn parse(self: *DecodedSink, quoted: []const u8) bool {
        const result = std.zig.string_literal.parseWrite(&self.writer, quoted) catch return false;
        return result == .success;
    }
};

/// Verify a single-token `"..."` literal via `hasSingleQuotedSpan` and
/// `std.zig.string_literal.parseWrite` with zero heap allocation.
///
/// When `for_identifier` is `true`, decoded contents must be non-empty and free of NUL bytes.
pub fn validateQuotedString(quoted: []const u8, for_identifier: bool) bool {
    if (!hasSingleQuotedSpan(quoted, '"', 2)) return false;
    var sink: DecodedSink = .{
        .mode = .{ .validate = .{ .reject_null = for_identifier } },
        .writer = .{ .vtable = &.{ .drain = DecodedSink.drain }, .buffer = &.{} },
    };
    return sink.parse(quoted) and (!for_identifier or sink.mode.validate.has_bytes);
}

/// Report whether valid quoted literal `quoted` (`"..."`) decodes to `expected` without allocating.
pub fn quotedStringEquals(quoted: []const u8, expected: []const u8) bool {
    var sink: DecodedSink = .{
        .mode = .{ .match = .{ .expected = expected } },
        .writer = .{ .vtable = &.{ .drain = DecodedSink.drain }, .buffer = &.{} },
    };
    return sink.parse(quoted) and sink.mode.match.offset == expected.len;
}
