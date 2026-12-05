//! Assembles the ZUGFeRD/Factur-X PDF for an invoice.
//!
//! This module owns only the invoice-specific *layout*; all PDF mechanics —
//! the object model, cross-reference table, content-stream operators, WinAnsi
//! text handling and the XMP metadata packet — live in `pdf_builder.zig`.
//!
//! Scope note: the structure follows PDF/A-3 conventions (AF array, embedded
//! file, XMP with the Factur-X extension schema) so invoice readers detect and
//! extract the XML. Strict PDF/A-3 conformance (embedded fonts, ICC output
//! intent) is intentionally out of scope to keep the output simple.
const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const B = @import("pdf_builder.zig");

const Obj = B.Obj;
const page_w = 595; // A4 width in PostScript points
const page_h = 842; // A4 height
const margin = 50;

/// Build a complete ZUGFeRD/Factur-X PDF for `inv`. Bytes are allocated in `a`.
pub fn build(a: Allocator, inv: model.Invoice, totals: model.Totals, invoice_xml: []const u8) Allocator.Error![]u8 {
    const content = try buildContent(a, inv, totals);
    const xmp = try B.xmpFacturX(a, .{ .title = inv.invoiceNumber, .conformance_level = "BASIC" });
    const moddate = try model.dateYYYYMMDD(a, inv.issueDate);

    var doc = B.Document.init(a);

    // --- Leaf objects (built before the parents that reference them) ---
    const content_ref = try doc.add(.{ .stream = .{ .dict = &.{}, .data = content } });
    // Standard Type1 fonts with WinAnsi encoding. Inlined (not a returning
    // helper) so the entry slices live in this function's frame until render.
    const font_regular = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Font") },
        .{ .key = "Subtype", .value = Obj.nameOf("Type1") },
        .{ .key = "BaseFont", .value = Obj.nameOf("Helvetica") },
        .{ .key = "Encoding", .value = Obj.nameOf("WinAnsiEncoding") },
    }));
    const font_bold = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Font") },
        .{ .key = "Subtype", .value = Obj.nameOf("Type1") },
        .{ .key = "BaseFont", .value = Obj.nameOf("Helvetica-Bold") },
        .{ .key = "Encoding", .value = Obj.nameOf("WinAnsiEncoding") },
    }));

    const embedded = try doc.add(.{ .stream = .{
        .dict = &.{
            .{ .key = "Type", .value = Obj.nameOf("EmbeddedFile") },
            .{ .key = "Subtype", .value = Obj.nameOf("text/xml") },
            .{ .key = "Params", .value = Obj.dictOf(&.{
                .{ .key = "ModDate", .value = Obj.str(try std.fmt.allocPrint(a, "D:{s}000000", .{moddate})) },
                .{ .key = "Size", .value = Obj.int(@intCast(invoice_xml.len)) },
            }) },
        },
        .data = invoice_xml,
    } });

    const filespec = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Filespec") },
        .{ .key = "F", .value = Obj.str("factur-x.xml") },
        .{ .key = "UF", .value = Obj.str("factur-x.xml") },
        .{ .key = "AFRelationship", .value = Obj.nameOf("Alternative") },
        .{ .key = "Desc", .value = Obj.str("Factur-X/ZUGFeRD invoice metadata") },
        .{ .key = "EF", .value = Obj.dictOf(&.{
            .{ .key = "F", .value = Obj.refTo(embedded) },
            .{ .key = "UF", .value = Obj.refTo(embedded) },
        }) },
    }));

    const names = try doc.add(Obj.dictOf(&.{
        .{ .key = "Names", .value = Obj.arr(&.{ Obj.str("factur-x.xml"), Obj.refTo(filespec) }) },
    }));

    const metadata = try doc.add(.{ .stream = .{
        .dict = &.{
            .{ .key = "Type", .value = Obj.nameOf("Metadata") },
            .{ .key = "Subtype", .value = Obj.nameOf("XML") },
        },
        .data = xmp,
    } });

    // --- Page tree (Page <-> Pages is cyclic, so reserve Pages first) ---
    const pages_ref = try doc.reserve();
    const page = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Page") },
        .{ .key = "Parent", .value = Obj.refTo(pages_ref) },
        .{ .key = "MediaBox", .value = Obj.arr(&.{ Obj.int(0), Obj.int(0), Obj.int(page_w), Obj.int(page_h) }) },
        .{ .key = "Resources", .value = Obj.dictOf(&.{
            .{ .key = "Font", .value = Obj.dictOf(&.{
                .{ .key = "F1", .value = Obj.refTo(font_regular) },
                .{ .key = "F2", .value = Obj.refTo(font_bold) },
            }) },
        }) },
        .{ .key = "Contents", .value = Obj.refTo(content_ref) },
    }));
    doc.set(pages_ref, Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Pages") },
        .{ .key = "Kids", .value = Obj.arr(&.{Obj.refTo(page)}) },
        .{ .key = "Count", .value = Obj.int(1) },
    }));

    // --- Catalog ---
    const catalog = try doc.add(Obj.dictOf(&.{
        .{ .key = "Type", .value = Obj.nameOf("Catalog") },
        .{ .key = "Pages", .value = Obj.refTo(pages_ref) },
        .{ .key = "Names", .value = Obj.dictOf(&.{
            .{ .key = "EmbeddedFiles", .value = Obj.refTo(names) },
        }) },
        .{ .key = "AF", .value = Obj.arr(&.{Obj.refTo(filespec)}) },
        .{ .key = "Metadata", .value = Obj.refTo(metadata) },
        .{ .key = "MarkInfo", .value = Obj.dictOf(&.{
            .{ .key = "Marked", .value = .{ .boolean = true } },
        }) },
    }));

    return doc.render(catalog, inv.invoiceNumber);
}

// ------------------------------------------------------------------
// Invoice page layout
// ------------------------------------------------------------------

// Column x-positions for the item table.
const col_desc = margin;
const col_qty = 280;
const col_unit = 320;
const col_price = 370;
const col_vat = 450;
const col_net = 500;

fn buildContent(a: Allocator, inv: model.Invoice, totals: model.Totals) Allocator.Error![]const u8 {
    var c = B.Content.init(a);
    layout(a, &c, inv, totals) catch return error.OutOfMemory;
    return c.bytes();
}

fn layout(a: Allocator, c: *B.Content, inv: model.Invoice, totals: model.Totals) !void {
    var y: i32 = page_h - margin;

    try line(c, .bold, 20, margin, y, "RECHNUNG / INVOICE");
    y -= 28;

    try lineFmt(a, c, .regular, 10, margin, y, "Invoice no:  {s}", .{inv.invoiceNumber});
    y -= 14;
    try lineFmt(a, c, .regular, 10, margin, y, "Issue date:  {s}", .{inv.issueDate});
    y -= 14;
    if (inv.dueDate.len > 0) {
        try lineFmt(a, c, .regular, 10, margin, y, "Due date:    {s}", .{inv.dueDate});
        y -= 14;
    }
    if (inv.buyerReference.len > 0) {
        try lineFmt(a, c, .regular, 10, margin, y, "Buyer ref:   {s}", .{inv.buyerReference});
        y -= 14;
    }

    y -= 14;
    const block_top = y;
    try partyBlock(a, c, margin, block_top, "Seller / Verkaeufer", inv.seller);
    try partyBlock(a, c, 320, block_top, "Buyer / Kaeufer", inv.buyer);
    y = block_top - partyHeight(inv) - 10;

    try c.rule(margin, y, page_w - margin);
    y -= 16;

    // Table header
    try line(c, .bold, 9, col_desc, y, "Description");
    try line(c, .bold, 9, col_qty, y, "Qty");
    try line(c, .bold, 9, col_unit, y, "Unit");
    try line(c, .bold, 9, col_price, y, "Unit price");
    try line(c, .bold, 9, col_vat, y, "VAT%");
    try line(c, .bold, 9, col_net, y, "Net");
    y -= 4;
    try c.rule(margin, y, page_w - margin);
    y -= 14;

    for (inv.items, 0..) |item, i| {
        try line(c, .regular, 9, col_desc, y, item.description);
        try line(c, .regular, 9, col_qty, y, try model.decimal2(a, item.quantity));
        try line(c, .regular, 9, col_unit, y, item.unit);
        try line(c, .regular, 9, col_price, y, try model.decimal2(a, item.unitPrice));
        try line(c, .regular, 9, col_vat, y, try model.decimal2(a, item.taxRate));
        try line(c, .regular, 9, col_net, y, try model.money(a, totals.line_net_cents[i]));
        y -= 13;
        if (y < 120) break; // single-page guard
    }

    y -= 2;
    try c.rule(col_price - 10, y, page_w - margin);
    y -= 16;

    // Totals (right side)
    const cur = inv.currency;
    try totalLine(a, c, y, "Net total", totals.line_total_cents, cur, false);
    y -= 14;
    try totalLine(a, c, y, "VAT total", totals.tax_total_cents, cur, false);
    y -= 14;
    try totalLine(a, c, y, "Grand total", totals.grand_total_cents, cur, true);
    y -= 28;

    if (inv.note.len > 0) {
        try line(c, .bold, 9, margin, y, "Note:");
        y -= 13;
        try line(c, .regular, 9, margin, y, inv.note);
        y -= 20;
    }

    // Footer
    try line(c, .regular, 8, margin, 60, "This PDF contains an embedded ZUGFeRD / Factur-X (BASIC profile) XML invoice: factur-x.xml");
    try line(c, .regular, 8, margin, 48, "Generated by zigferd.");
}

const Font = enum { regular, bold };

fn fontRes(f: Font) []const u8 {
    return switch (f) {
        .regular => "F1",
        .bold => "F2",
    };
}

/// Draw one line of text, mapping the font role to its page resource name.
fn line(c: *B.Content, f: Font, size: i32, x: i32, y: i32, text: []const u8) !void {
    try c.text(fontRes(f), size, x, y, text);
}

fn lineFmt(a: Allocator, c: *B.Content, f: Font, size: i32, x: i32, y: i32, comptime fmt: []const u8, args: anytype) !void {
    try line(c, f, size, x, y, try std.fmt.allocPrint(a, fmt, args));
}

/// A right-column label + amount line for the totals section.
fn totalLine(a: Allocator, c: *B.Content, y: i32, label: []const u8, cents: i64, cur: []const u8, bold: bool) !void {
    const f: Font = if (bold) .bold else .regular;
    try line(c, f, 10, col_price - 10, y, label);
    try line(c, f, 10, col_net - 30, y, try std.fmt.allocPrint(a, "{s} {s}", .{ try model.money(a, cents), cur }));
}

fn partyBlock(a: Allocator, c: *B.Content, x: i32, top: i32, title: []const u8, p: model.Party) !void {
    var y = top;
    try line(c, .bold, 10, x, y, title);
    y -= 14;
    try line(c, .regular, 9, x, y, p.name);
    y -= 12;
    if (p.street.len > 0) {
        try line(c, .regular, 9, x, y, p.street);
        y -= 12;
    }
    if (p.zip.len > 0 or p.city.len > 0) {
        try line(c, .regular, 9, x, y, try std.fmt.allocPrint(a, "{s} {s}", .{ p.zip, p.city }));
        y -= 12;
    }
    if (p.country.len > 0) {
        try line(c, .regular, 9, x, y, p.country);
        y -= 12;
    }
    if (p.vatId.len > 0) {
        try line(c, .regular, 9, x, y, try std.fmt.allocPrint(a, "VAT: {s}", .{p.vatId}));
        y -= 12;
    }
    if (p.email.len > 0) {
        try line(c, .regular, 9, x, y, p.email);
        y -= 12;
    }
}

/// Worst-case height of a party block, used to place the next section.
fn partyHeight(inv: model.Invoice) i32 {
    return @max(blockLines(inv.seller), blockLines(inv.buyer)) * 12 + 14;
}

fn blockLines(p: model.Party) i32 {
    var n: i32 = 1; // name
    if (p.street.len > 0) n += 1;
    if (p.zip.len > 0 or p.city.len > 0) n += 1;
    if (p.country.len > 0) n += 1;
    if (p.vatId.len > 0) n += 1;
    if (p.email.len > 0) n += 1;
    return n;
}

test "pdf builds with header, xref and embedded file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inv: model.Invoice = .{
        .invoiceNumber = "RE-1",
        .issueDate = "2024-06-01",
        .seller = .{ .name = "Muster GmbH", .country = "DE" },
        .buyer = .{ .name = "Kunde AG" },
        .items = &.{.{ .description = "Beratung", .quantity = 10, .unit = "HUR", .unitPrice = 100, .taxRate = 19 }},
    };
    const totals = try model.computeTotals(a, inv);
    // The embedded XML payload is opaque to the PDF builder; a placeholder is
    // enough to exercise the file structure here.
    const pdf = try build(a, inv, totals, "<test/>");
    try std.testing.expect(std.mem.startsWith(u8, pdf, "%PDF-1.7"));
    try std.testing.expect(std.mem.endsWith(u8, pdf, "%%EOF\n"));
    try std.testing.expect(std.mem.indexOf(u8, pdf, "factur-x.xml") != null);
    try std.testing.expect(std.mem.indexOf(u8, pdf, "/EmbeddedFile") != null);
    try std.testing.expect(std.mem.indexOf(u8, pdf, "startxref") != null);
}
