//! Package-internal zero-allocation validators, streaming hasher, and matcher for
//! quoted `"..."` literals and line-terminated token text (`///`, `//!`, `\\`).
//!
//! Shared by `Identifier`, `Literal`, `AstContext`, and `descriptor_check`.
//! Not re-exported from `root.zig`.

const std = @import("std");

/// Operation performed by `checkQuoted` while decoding `"..."` bytes in one pass:
/// `.validate` checks syntax only, `.hash` feeds decoded bytes into a `Wyhash`,
/// and `.equals` verifies exact equality against a target raw byte slice.
pub const QuotedMode = union(enum) { validate, hash: *std.hash.Wyhash, equals: []const u8 };

/// Line-oriented token text grammar checked by `validateLineText`:
/// `.doc_comment` permits `'\n'` line breaks plus `isLineTextByte`;
/// `.multiline_line` permits `isLineTextByte` only (no `'\n'`).
pub const LineTextKind = enum { doc_comment, multiline_line };

/// Validate single-token `"..."` literal `quoted` in one zero-allocation pass under `mode`.
///
/// Rejects unescaped `"`, raw ASCII control bytes (`0x00..0x1f`, `0x7f`), stray trailing
/// backslashes, and invalid escapes via `std.zig.string_literal.parseEscapeSequence`.
/// When `for_identifier` is `true`, requires non-empty decoded bytes free of NUL (`0x00`).
pub fn checkQuoted(quoted: []const u8, for_identifier: bool, mode: QuotedMode) bool {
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
            if (parsed != .success) return false;
            const codepoint = parsed.success;
            if (for_identifier and codepoint == 0) return false;
            if (quoted[escape_index] == 'u') {
                const len = std.unicode.utf8Encode(codepoint, &utf8_buf) catch return false;
                break :escape_blk utf8_buf[0..len];
            }
            utf8_buf[0] = @intCast(codepoint);
            break :escape_blk utf8_buf[0..1];
        } else span_blk: {
            const span_start = index;
            while (index < inner_end and quoted[index] != '\\') : (index += 1)
                if (quoted[index] == '"' or !isLineTextByte(quoted[index])) return false;
            break :span_blk quoted[span_start..index];
        };
        switch (mode) {
            .validate => {},
            .hash => |state| state.update(chunk),
            .equals => |target| if (!std.mem.startsWith(u8, target[decoded_len..], chunk))
                return false,
        }
        decoded_len += chunk.len;
    }
    if (for_identifier and decoded_len == 0) return false;
    return mode != .equals or decoded_len == mode.equals.len;
}

/// Report whether `byte` is permitted inside a single-line Zig doc comment or `\\` string line.
///
/// Matches Zig `0.17.0` `tokenizer.zig`: rejects NUL, `\r`, `\t`, ASCII control characters
/// (`0x00..0x1f`), and DEL (`0x7f`).
pub fn isLineTextByte(byte: u8) bool {
    return byte >= 0x20 and byte != 0x7f;
}

/// Verify that `text` contains only bytes legal for `kind` (`LineTextKind`).
///
/// For `.doc_comment`, permits `'\n'` line breaks and `isLineTextByte` bytes; for
/// `.multiline_line`, permits `isLineTextByte` bytes only.
pub fn validateLineText(text: []const u8, comptime kind: LineTextKind) bool {
    for (text) |byte| if ((kind == .multiline_line or byte != '\n') and !isLineTextByte(byte))
        return false;
    return true;
}

/// Report whether `bytes` is valid UTF-8 free of Unicode bidirectional control characters
/// (`U+061C`, `U+200E`, `U+200F`, `U+202A..U+202E`, `U+2066..U+2069`, Trojan Source).
pub fn isSafeUnicode(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var iter = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (iter.nextCodepoint()) |codepoint| switch (codepoint) {
        0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069 => return false,
        else => {},
    };
    return true;
}
