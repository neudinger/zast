//! Package-internal single-pass validator, streaming hasher, and matcher for `"..."` literals.
//!
//! Shared by `Identifier.validate`, `Identifier.NameScope`, `Literal.validateStringLiteral`,
//! and `descriptor_check.externLibrary`. Not re-exported from `root.zig`.

const std = @import("std");

/// Validate single-token `"..."` literal `quoted` in one zero-allocation pass.
///
/// Rejects unescaped `"`, raw ASCII control bytes (`0x00..0x1f`, `0x7f`), stray trailing
/// backslashes, and invalid escapes via `std.zig.string_literal.parseEscapeSequence`.
/// When `for_identifier` is `true`, requires non-empty decoded bytes free of NUL (`0x00`).
/// When `hasher` is non-null, feeds decoded bytes into it; when `expected` is non-null,
/// checks exact equality with the decoded byte sequence.
pub fn checkQuotedString(
    quoted: []const u8,
    for_identifier: bool,
    hasher: ?*std.hash.Wyhash,
    expected: ?[]const u8,
) bool {
    if (quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') return false;
    const inner_end = quoted.len - 1;
    var index: usize = 1;
    var decoded_len: usize = 0;
    while (index < inner_end) {
        var utf8_buf: [4]u8 = undefined;
        const chunk: []const u8 = if (quoted[index] == '\\') escape_blk: {
            const escape_index = index + 1;
            if (escape_index >= inner_end) return false;
            const parsed = std.zig.string_literal.parseEscapeSequence(quoted[0..inner_end], &index);
            const codepoint = switch (parsed) {
                .success => |value| value,
                .failure => return false,
            };
            if (for_identifier and codepoint == 0) return false;
            if (quoted[escape_index] == 'u') {
                const len = std.unicode.utf8Encode(codepoint, &utf8_buf) catch return false;
                break :escape_blk utf8_buf[0..len];
            }
            utf8_buf[0] = @intCast(codepoint);
            break :escape_blk utf8_buf[0..1];
        } else span_blk: {
            const span_start = index;
            while (index < inner_end) : (index += 1) {
                const byte = quoted[index];
                if (byte == '\\') break;
                if (byte == '"' or byte <= 0x1f or byte == 0x7f) return false;
            }
            break :span_blk quoted[span_start..index];
        };
        if (hasher) |state| state.update(chunk);
        if (expected) |target| {
            if (decoded_len + chunk.len > target.len or
                !std.mem.eql(u8, target[decoded_len..][0..chunk.len], chunk)) return false;
        }
        decoded_len += chunk.len;
    }
    if (for_identifier and decoded_len == 0) return false;
    return if (expected) |target| decoded_len == target.len else true;
}

/// Verify a single-token `"..."` literal with zero heap allocation.
///
/// When `for_identifier` is `true`, decoded contents must be non-empty and free of NUL bytes.
pub fn validateQuotedString(quoted: []const u8, for_identifier: bool) bool {
    return checkQuotedString(quoted, for_identifier, null, null);
}

/// Report whether `byte` is permitted inside a single-line Zig doc comment or `\\` string line.
///
/// Matches Zig `0.17.0` `Tokenizer.zig`: rejects NUL, `\r`, `\t`, ASCII control characters
/// (`0x00..0x1f`), and DEL (`0x7f`).
pub fn isLineTextByte(byte: u8) bool {
    return byte >= 0x20 and byte != 0x7f;
}

/// Verify that `text` contains only valid Zig doc-comment bytes (`'\n'` or `isLineTextByte`).
pub fn validateDocComment(text: []const u8) bool {
    for (text) |byte| {
        if (byte != '\n' and !isLineTextByte(byte)) return false;
    }
    return true;
}

/// Verify that a single `\\` multiline string line contains only `isLineTextByte` bytes.
pub fn validateMultilineLine(line: []const u8) bool {
    for (line) |byte| {
        if (!isLineTextByte(byte)) return false;
    }
    return true;
}
