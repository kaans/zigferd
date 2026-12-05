//! zigferd: generate ZUGFeRD / Factur-X (BASIC profile) e-invoices.
//!
//! The public entry point is `generate`, which takes an invoice described as
//! JSON and returns a single PDF with the Factur-X XML embedded.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const model = @import("model.zig");
pub const xml = @import("xml.zig");
pub const pdf = @import("pdf.zig");
pub const pdf_builder = @import("pdf_builder.zig");

pub const Invoice = model.Invoice;
pub const Error = model.ParseError;

/// Generate a ZUGFeRD/Factur-X PDF from an invoice JSON description.
///
/// The returned PDF bytes are owned by the caller and allocated with
/// `gpa`. All intermediate scratch allocations use a private arena that is
/// released before returning.
pub fn generate(gpa: Allocator, json: []const u8) (Error || Allocator.Error)![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const inv = try model.parse(a, json);
    const totals = try model.computeTotals(a, inv);
    const invoice_xml = try xml.build(a, inv, totals);
    const bytes = try pdf.build(a, inv, totals, invoice_xml);
    return gpa.dupe(u8, bytes);
}

test {
    // Pull in the unit tests of the submodules.
    std.testing.refAllDecls(@This());
    _ = model;
    _ = xml;
    _ = pdf;
    _ = pdf_builder;
}

test "generate produces a PDF" {
    const json =
        \\{
        \\  "invoiceNumber": "RE-2024-001",
        \\  "issueDate": "2024-06-01",
        \\  "dueDate": "2024-06-30",
        \\  "currency": "EUR",
        \\  "buyerReference": "PO-42",
        \\  "seller": { "name": "Muster GmbH", "street": "Musterstr. 1", "zip": "12345", "city": "Berlin", "country": "DE", "vatId": "DE123456789" },
        \\  "buyer": { "name": "Kunde AG", "street": "Kundenweg 2", "zip": "54321", "city": "Koeln", "country": "DE" },
        \\  "items": [
        \\    { "description": "Beratung", "quantity": 10, "unit": "HUR", "unitPrice": 100.0, "taxRate": 19.0 },
        \\    { "description": "Lizenz", "quantity": 1, "unit": "C62", "unitPrice": 500.0, "taxRate": 19.0 }
        \\  ],
        \\  "note": "Zahlbar innerhalb von 30 Tagen."
        \\}
    ;
    const bytes = try generate(std.testing.allocator, json);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "%PDF"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "factur-x.xml") != null);
}

test "generate rejects invalid input" {
    try std.testing.expectError(error.MissingInvoiceNumber, generate(std.testing.allocator,
        \\{ "issueDate": "2024-01-01", "seller": {"name":"a"}, "buyer": {"name":"b"}, "items": [{"description":"x","quantity":1,"unitPrice":1,"taxRate":0}] }
    ));
}
