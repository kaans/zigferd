//! A tiny PDF document object model and serializer.
//!
//! Instead of concatenating raw PDF syntax and hand-tracking byte offsets for
//! the cross-reference table, callers build a tree of typed `Obj` values, add
//! them as indirect objects, and call `render`. Object numbering, `/Length`
//! for streams, the xref table, and the trailer are all computed here.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// An indirect-object reference ("n 0 R").
pub const Ref = struct { n: u32 };

/// A PDF object value.
pub const Obj = union(enum) {
    boolean: bool,
    integer: i64,
    real: f64,
    /// A name; written as "/...". Characters that are not regular are
    /// #-escaped, so e.g. "text/xml" becomes "text#2Fxml".
    name: []const u8,
    /// A literal string; written as "(...)" with escaping.
    string: []const u8,
    /// Raw, already-formatted PDF bytes, inserted verbatim.
    raw: []const u8,
    ref: Ref,
    array: []const Obj,
    dict: []const Entry,
    stream: Stream,

    pub fn int(v: i64) Obj {
        return .{ .integer = v };
    }
    pub fn nameOf(s: []const u8) Obj {
        return .{ .name = s };
    }
    pub fn str(s: []const u8) Obj {
        return .{ .string = s };
    }
    pub fn refTo(r: Ref) Obj {
        return .{ .ref = r };
    }
    pub fn arr(items: []const Obj) Obj {
        return .{ .array = items };
    }
    pub fn dictOf(entries: []const Entry) Obj {
        return .{ .dict = entries };
    }
};

pub const Entry = struct { key: []const u8, value: Obj };

/// A stream object: a dictionary plus a byte payload. `/Length` is added
/// automatically at render time.
pub const Stream = struct { dict: []const Entry, data: []const u8 };

pub const Document = struct {
    a: Allocator,
    objects: std.ArrayList(Obj),

    pub fn init(a: Allocator) Document {
        return .{ .a = a, .objects = .empty };
    }

    /// Append an indirect object and return its reference. Build children
    /// before parents so their refs are available.
    pub fn add(self: *Document, obj: Obj) Allocator.Error!Ref {
        try self.objects.append(self.a, obj);
        return .{ .n = @intCast(self.objects.items.len) };
    }

    /// Reserve an object number before its contents are known, for cyclic
    /// references (e.g. the Page/Pages tree). Fill it in later with `set`.
    pub fn reserve(self: *Document) Allocator.Error!Ref {
        return self.add(.{ .boolean = false });
    }

    /// Provide the contents of a previously `reserve`d object.
    pub fn set(self: *Document, ref: Ref, obj: Obj) void {
        self.objects.items[ref.n - 1] = obj;
    }

    /// Serialize the whole document. `root` is the document catalog.
    /// `id_seed` seeds the trailer /ID (use the invoice number).
    pub fn render(self: *Document, root: Ref, id_seed: []const u8) Allocator.Error![]u8 {
        var aw = Writer.Allocating.init(self.a);
        const w = &aw.writer;
        self.renderInner(w, root, id_seed) catch return error.OutOfMemory;
        return aw.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn renderInner(self: *Document, w: *Writer, root: Ref, id_seed: []const u8) !void {
        const n = self.objects.items.len;
        const offsets = try self.a.alloc(usize, n + 1);

        try w.writeAll("%PDF-1.7\n%\xE2\xE3\xCF\xD3\n");
        for (self.objects.items, 1..) |obj, i| {
            offsets[i] = w.end;
            try w.print("{d} 0 obj\n", .{i});
            try writeObj(self.a, w, obj);
            try w.writeAll("\nendobj\n");
        }

        const xref_off = w.end;
        try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{n + 1});
        var i: usize = 1;
        while (i <= n) : (i += 1) try w.print("{d:0>10} 00000 n \n", .{offsets[i]});

        const id = std.hash.Wyhash.hash(0x2b1e, id_seed);
        try w.print("trailer\n<< /Size {d} /Root {d} 0 R /ID [<{x:0>16}><{x:0>16}>] >>\nstartxref\n{d}\n%%EOF\n", .{ n + 1, root.n, id, id, xref_off });
    }
};

fn writeObj(a: Allocator, w: *Writer, obj: Obj) Writer.Error!void {
    switch (obj) {
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |v| try w.print("{d}", .{v}),
        .real => |v| try w.print("{d}", .{v}),
        .name => |s| {
            try w.writeByte('/');
            try writeName(w, s);
        },
        .string => |s| {
            try w.writeByte('(');
            try writeLiteralString(w, s);
            try w.writeByte(')');
        },
        .raw => |s| try w.writeAll(s),
        .ref => |r| try w.print("{d} 0 R", .{r.n}),
        .array => |items| {
            try w.writeByte('[');
            for (items, 0..) |it, idx| {
                if (idx != 0) try w.writeByte(' ');
                try writeObj(a, w, it);
            }
            try w.writeByte(']');
        },
        .dict => |entries| try writeDict(a, w, entries, null),
        .stream => |s| {
            try writeDict(a, w, s.dict, s.data.len);
            try w.writeAll("\nstream\n");
            try w.writeAll(s.data);
            try w.writeAll("\nendstream");
        },
    }
}

/// Write a dictionary. When `stream_len` is set, a `/Length` entry with that
/// value is appended (used for stream objects).
fn writeDict(a: Allocator, w: *Writer, entries: []const Entry, stream_len: ?usize) Writer.Error!void {
    try w.writeAll("<<");
    for (entries) |e| {
        try w.writeByte(' ');
        try w.writeByte('/');
        try writeName(w, e.key);
        try w.writeByte(' ');
        try writeObj(a, w, e.value);
    }
    if (stream_len) |len| try w.print(" /Length {d}", .{len});
    try w.writeAll(" >>");
}

/// Write a PDF name body, #-escaping non-regular characters.
fn writeName(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| {
        const regular = c > 0x20 and c < 0x7f and switch (c) {
            '(', ')', '<', '>', '[', ']', '{', '}', '/', '%', '#' => false,
            else => true,
        };
        if (regular) {
            try w.writeByte(c);
        } else {
            try w.print("#{X:0>2}", .{c});
        }
    }
}

/// Escape the body of a literal string: backslash-escape (), \ and turn
/// control bytes into spaces. (High bytes pass through for WinAnsi text.)
fn writeLiteralString(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| switch (c) {
        '(', ')', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(c);
        },
        0...0x1f => try w.writeByte(' '),
        else => try w.writeByte(c),
    };
}

// ------------------------------------------------------------------
// Content streams
// ------------------------------------------------------------------

/// A PDF content-stream builder. Emits text and graphics operators so callers
/// never hand-write `BT ... Tj ET`. Text is transcoded from UTF-8 to WinAnsi
/// (so Latin-1 / German characters render with the standard fonts) and PDF
/// string specials are escaped.
pub const Content = struct {
    aw: Writer.Allocating,

    pub fn init(a: Allocator) Content {
        return .{ .aw = Writer.Allocating.init(a) };
    }

    pub fn deinit(self: *Content) void {
        self.aw.deinit();
    }

    /// Draw one line of text at absolute position (x, y) using the font
    /// resource name (e.g. "F1") and point size.
    pub fn text(self: *Content, font_res: []const u8, size: i32, x: i32, y: i32, s: []const u8) Allocator.Error!void {
        const w = &self.aw.writer;
        writeText(w, font_res, size, x, y, s) catch return error.OutOfMemory;
    }

    /// Stroke a 0.5pt horizontal rule from x1 to x2 at height y.
    pub fn rule(self: *Content, x1: i32, y: i32, x2: i32) Allocator.Error!void {
        const w = &self.aw.writer;
        w.print("{d} {d} m {d} {d} l 0.5 w S\n", .{ x1, y, x2, y }) catch return error.OutOfMemory;
    }

    /// The accumulated content-stream bytes (valid for the allocator's lifetime).
    pub fn bytes(self: *Content) []const u8 {
        return self.aw.written();
    }
};

fn writeText(w: *Writer, font_res: []const u8, size: i32, x: i32, y: i32, s: []const u8) Writer.Error!void {
    try w.print("BT /{s} {d} Tf {d} {d} Td (", .{ font_res, size, x, y });
    try writeWinAnsi(w, s);
    try w.writeAll(") Tj ET\n");
}

/// Transcode UTF-8 to WinAnsi and escape PDF literal-string specials.
fn writeWinAnsi(w: *Writer, text_utf8: []const u8) Writer.Error!void {
    var it = std.unicode.Utf8Iterator{ .bytes = text_utf8, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        const b: u8 = if (cp < 0x80)
            @intCast(cp)
        else if (cp <= 0xFF)
            @intCast(cp)
        else switch (cp) {
            0x20AC => 0x80, // euro sign
            else => '?',
        };
        switch (b) {
            '(', ')', '\\' => {
                try w.writeByte('\\');
                try w.writeByte(b);
            },
            0...0x1f => try w.writeByte(' '),
            else => try w.writeByte(b),
        }
    }
}

// ------------------------------------------------------------------
// XMP metadata
// ------------------------------------------------------------------

pub const XmpOptions = struct {
    /// Document title (e.g. the invoice number).
    title: []const u8,
    /// File name of the embedded CII XML.
    document_file_name: []const u8 = "factur-x.xml",
    /// Factur-X conformance level (MINIMUM, BASIC, EN 16931, ...).
    conformance_level: []const u8 = "BASIC",
    producer: []const u8 = "zigferd",
};

/// Build the XMP metadata packet for a Factur-X document: PDF/A-3 identifier,
/// the Factur-X PDF/A extension schema, and the `fx:` property values.
pub fn xmpFacturX(a: Allocator, opts: XmpOptions) Allocator.Error![]u8 {
    var aw = Writer.Allocating.init(a);
    const w = &aw.writer;
    writeXmp(w, opts) catch return error.OutOfMemory;
    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeXmpText(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(c),
    };
}

fn writeXmp(w: *Writer, opts: XmpOptions) Writer.Error!void {
    try w.writeAll("<?xpacket begin=\"\xEF\xBB\xBF\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n");
    try w.writeAll(
        \\<x:xmpmeta xmlns:x="adobe:ns:meta/">
        \\ <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        \\  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\   <dc:title><rdf:Alt><rdf:li xml:lang="x-default">
    );
    try writeXmpText(w, opts.title);
    try w.writeAll(
        \\</rdf:li></rdf:Alt></dc:title>
        \\  </rdf:Description>
        \\  <rdf:Description rdf:about="" xmlns:pdf="http://ns.adobe.com/pdf/1.3/">
        \\   <pdf:Producer>
    );
    try writeXmpText(w, opts.producer);
    try w.writeAll(
        \\</pdf:Producer>
        \\  </rdf:Description>
        \\  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/">
        \\   <xmp:CreatorTool>
    );
    try writeXmpText(w, opts.producer);
    try w.writeAll(
        \\</xmp:CreatorTool>
        \\  </rdf:Description>
        \\  <rdf:Description rdf:about="" xmlns:pdfaid="http://www.aiim.org/pdfa/ns/id/">
        \\   <pdfaid:part>3</pdfaid:part>
        \\   <pdfaid:conformance>B</pdfaid:conformance>
        \\  </rdf:Description>
        \\  <rdf:Description rdf:about="" xmlns:pdfaExtension="http://www.aiim.org/pdfa/ns/extension/" xmlns:pdfaSchema="http://www.aiim.org/pdfa/ns/schema#" xmlns:pdfaProperty="http://www.aiim.org/pdfa/ns/property#">
        \\   <pdfaExtension:schemas>
        \\    <rdf:Bag>
        \\     <rdf:li rdf:parseType="Resource">
        \\      <pdfaSchema:schema>Factur-X PDFA Extension Schema</pdfaSchema:schema>
        \\      <pdfaSchema:namespaceURI>urn:factur-x:pdfa:CrossIndustryDocument:invoice:1p0#</pdfaSchema:namespaceURI>
        \\      <pdfaSchema:prefix>fx</pdfaSchema:prefix>
        \\      <pdfaSchema:property>
        \\       <rdf:Seq>
        \\        <rdf:li rdf:parseType="Resource"><pdfaProperty:name>DocumentFileName</pdfaProperty:name><pdfaProperty:valueType>Text</pdfaProperty:valueType><pdfaProperty:category>external</pdfaProperty:category><pdfaProperty:description>Name of the embedded XML invoice file</pdfaProperty:description></rdf:li>
        \\        <rdf:li rdf:parseType="Resource"><pdfaProperty:name>DocumentType</pdfaProperty:name><pdfaProperty:valueType>Text</pdfaProperty:valueType><pdfaProperty:category>external</pdfaProperty:category><pdfaProperty:description>INVOICE</pdfaProperty:description></rdf:li>
        \\        <rdf:li rdf:parseType="Resource"><pdfaProperty:name>Version</pdfaProperty:name><pdfaProperty:valueType>Text</pdfaProperty:valueType><pdfaProperty:category>external</pdfaProperty:category><pdfaProperty:description>Version of the Factur-X standard</pdfaProperty:description></rdf:li>
        \\        <rdf:li rdf:parseType="Resource"><pdfaProperty:name>ConformanceLevel</pdfaProperty:name><pdfaProperty:valueType>Text</pdfaProperty:valueType><pdfaProperty:category>external</pdfaProperty:category><pdfaProperty:description>Conformance level of the embedded XML</pdfaProperty:description></rdf:li>
        \\       </rdf:Seq>
        \\      </pdfaSchema:property>
        \\     </rdf:li>
        \\    </rdf:Bag>
        \\   </pdfaExtension:schemas>
        \\  </rdf:Description>
        \\  <rdf:Description rdf:about="" xmlns:fx="urn:factur-x:pdfa:CrossIndustryDocument:invoice:1p0#">
        \\   <fx:DocumentType>INVOICE</fx:DocumentType>
        \\   <fx:DocumentFileName>
    );
    try writeXmpText(w, opts.document_file_name);
    try w.writeAll(
        \\</fx:DocumentFileName>
        \\   <fx:Version>1.0</fx:Version>
        \\   <fx:ConformanceLevel>
    );
    try writeXmpText(w, opts.conformance_level);
    try w.writeAll(
        \\</fx:ConformanceLevel>
        \\  </rdf:Description>
        \\ </rdf:RDF>
        \\</x:xmpmeta>
        \\<?xpacket end="w"?>
    );
}

test "builder renders objects, xref and trailer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var doc = Document.init(a);
    const content = try doc.add(.{ .stream = .{ .dict = &.{}, .data = "BT ET" } });
    const page = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Page") },
        .{ .key = "Contents", .value = Obj.refTo(content) },
    }));
    const root = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Catalog") },
        .{ .key = "Kids", .value = Obj.arr(&.{Obj.refTo(page)}) },
    }));
    const pdf = try doc.render(root, "RE-1");

    try std.testing.expect(std.mem.startsWith(u8, pdf, "%PDF-1.7"));
    try std.testing.expect(std.mem.endsWith(u8, pdf, "%%EOF\n"));
    try std.testing.expect(std.mem.indexOf(u8, pdf, "/Length 5") != null); // auto length
    try std.testing.expect(std.mem.indexOf(u8, pdf, "3 0 R") != null); // root ref
    try std.testing.expect(std.mem.indexOf(u8, pdf, "/Root 3 0 R") != null);
}

test "name escaping encodes slash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = Document.init(a);
    const r = try doc.add(Obj.dictOf(&.{.{ .key = "Subtype", .value = Obj.nameOf("text/xml") }}));
    const pdf = try doc.render(r, "x");
    try std.testing.expect(std.mem.indexOf(u8, pdf, "/Subtype /text#2Fxml") != null);
}

test "content stream text transcodes and escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = Content.init(arena.allocator());
    try c.text("F1", 10, 50, 700, "Köln (x)"); // ö -> 0xF6, parens escaped
    try c.rule(50, 690, 545);
    const out = c.bytes();
    try std.testing.expect(std.mem.indexOf(u8, out, "BT /F1 10 Tf 50 700 Td (") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "K\xF6ln \\(x\\)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "50 690 m 545 690 l 0.5 w S") != null);
}

test "xmp contains Factur-X markers and parametrized values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try xmpFacturX(arena.allocator(), .{ .title = "RE&1", .conformance_level = "EN 16931" });
    try std.testing.expect(std.mem.indexOf(u8, out, "<pdfaid:part>3</pdfaid:part>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "urn:factur-x:pdfa:CrossIndustryDocument") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "RE&amp;1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<fx:ConformanceLevel>EN 16931</fx:ConformanceLevel>") != null);
}
