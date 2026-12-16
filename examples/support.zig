//! Shared finalization and printing for the small standalone examples.
//! Descriptions emit tokens and nodes directly. This helper connects the root
//! and renders that AST; parsing source is not part of code generation.

const std = @import("std");
const zast = @import("zast");

/// Print a declaration and release all temporary AST storage.
/// Pass `.public` to include `pub`, or `.private` to omit it.
/// The description and its borrowed fields remain owned by the example.
pub fn printDeclaration(
    init: std.process.Init,
    description: anytype,
    name: []const u8,
    visibility: zast.Declaration.Visibility,
) !void {
    const allocator = init.gpa;
    var context = try zast.AstContext.init(allocator);
    defer context.deinit(allocator);
    try context.emitChecked(allocator, description, name, visibility);

    var owned = try context.finishOwned(allocator);
    defer owned.deinit(allocator);
    const rendered = try owned.renderAlloc(allocator);
    defer allocator.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(init.io, rendered);
}
