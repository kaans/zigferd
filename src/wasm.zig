//! WebAssembly entry points for the browser.
//!
//! Protocol (all memory is this module's linear memory):
//!   1. JS calls `alloc(len)` to get a buffer, copies the JSON input into it.
//!   2. JS calls `generate(ptr, len)`; it returns the output PDF length, or 0
//!      on error.
//!   3. On success JS reads `outputLen()` bytes starting at `outputPtr()`.
//!      On error JS reads `errorLen()` bytes at `errorPtr()` (an error name).
//!   4. JS may call `dealloc(ptr, len)` to free the input buffer.
const std = @import("std");
const zigferd = @import("zigferd");

const allocator = std.heap.wasm_allocator;

var g_output: []u8 = &.{};
var g_error: []const u8 = &.{};

/// Allocate `len` bytes in linear memory for JS to write into.
export fn alloc(len: usize) ?[*]u8 {
    const slice = allocator.alloc(u8, len) catch return null;
    return slice.ptr;
}

/// Free a buffer previously returned by `alloc`.
export fn dealloc(ptr: [*]u8, len: usize) void {
    allocator.free(ptr[0..len]);
}

/// Generate the invoice PDF from JSON at [ptr, ptr+len).
/// Returns the output length, or 0 on error (see `errorPtr`/`errorLen`).
export fn generate(ptr: [*]const u8, len: usize) usize {
    if (g_output.len != 0) {
        allocator.free(g_output);
        g_output = &.{};
    }
    g_error = &.{};

    const result = zigferd.generate(allocator, ptr[0..len]) catch |e| {
        g_error = @errorName(e);
        return 0;
    };
    g_output = result;
    return result.len;
}

export fn outputPtr() [*]const u8 {
    return g_output.ptr;
}

export fn outputLen() usize {
    return g_output.len;
}

export fn errorPtr() [*]const u8 {
    return g_error.ptr;
}

export fn errorLen() usize {
    return g_error.len;
}
