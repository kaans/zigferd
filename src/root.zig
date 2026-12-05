//! zigferd: ZUGFeRD / Factur-X e-invoices.
const std = @import("std");

pub const banner =
    \\      _          __                  _
    \\ ____(_)  __ _  / _|  ___  _ __   __| |
    \\|_  /| | / _` || |_  / _ \| '__| / _` |
    \\ / / | || (_| ||  _||  __/| |   | (_| |
    \\/___||_| \__, ||_|   \___||_|    \__,_|
    \\         |___/
    \\
;

pub fn printBanner(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(banner);
}

test printBanner {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try printBanner(&w);
    try std.testing.expectEqualStrings(banner, w.buffered());
}
