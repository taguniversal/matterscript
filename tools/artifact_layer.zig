//! Orchestrator for the parse→artifacts→simulation layer.
//! Emits `.analysis/maude/<TAG>.maude` and `.analysis/maude/<TAG>.dot`.
//! Fully non-blocking: any error is returned, the caller logs it and
//! continues with the rest of the verification pipeline.
const std = @import("std");
const matterscript = @import("matterscript");
const network = matterscript.network;

const dot = @import("artifact/dot.zig");
const maude = @import("artifact/maude.zig");

pub const out_dir = ".analysis/maude";

pub fn emitAll(
    arena: std.mem.Allocator,
    io: std.Io,
    tag: []const u8,
    net: *const network.Network,
) !void {
    try std.Io.Dir.cwd().createDirPath(io, out_dir);

    try emitOne(arena, io, tag, net, ".maude", maude.emit);
    try emitOne(arena, io, tag, net, ".dot", dot.emit);
}

fn emitOne(
    arena: std.mem.Allocator,
    io: std.Io,
    tag: []const u8,
    net: *const network.Network,
    comptime ext: []const u8,
    comptime emitters: anytype,
) !void {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ out_dir, tag, ext });
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);

    var write_buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);

    try emitters(arena, &file_writer.interface, tag, net);
    try file_writer.interface.flush();
}