const std = @import("std");
const zigferd = @import("zigferd");

pub fn main(init: std.process.Init) !void {
    var buf: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    try zigferd.printBanner(&stdout.interface);
    try stdout.interface.flush();
}
