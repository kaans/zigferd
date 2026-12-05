//! Generates a Factur-X / ZUGFeRD Cross Industry Invoice (CII) XML document
//! at the BASIC profile level. This is the metadata that gets embedded into
//! the PDF as `factur-x.xml`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");

const Writer = std.Io.Writer;

/// Factur-X BASIC profile guideline identifier (BT-24).
const guideline_basic = "urn:cen.eu:en16931:2017#compliant#urn:factur-x.eu:1p0:basic";

/// Write `s` to `w`, escaping the five XML special characters.
fn esc(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&apos;"),
            else => try w.writeByte(c),
        }
    }
}

/// Build the CII XML for `inv` using the pre-computed `totals`.
/// Returned bytes are allocated in `a`.
pub fn build(a: Allocator, inv: model.Invoice, totals: model.Totals) Allocator.Error![]u8 {
    var aw = Writer.Allocating.init(a);
    const w = &aw.writer;
    // Allocating writer only fails on OOM; map that to Allocator.Error.
    buildInner(a, w, inv, totals) catch return error.OutOfMemory;
    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

fn buildInner(a: Allocator, w: *Writer, inv: model.Invoice, totals: model.Totals) !void {
    const cur = inv.currency;
    const issue = try model.dateYYYYMMDD(a, inv.issueDate);

    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<rsm:CrossIndustryInvoice xmlns:rsm="urn:un:unece:uncefact:data:standard:CrossIndustryInvoice:100" xmlns:ram="urn:un:unece:uncefact:data:standard:ReusableAggregateBusinessInformationEntity:100" xmlns:qdt="urn:un:unece:uncefact:data:standard:QualifiedDataType:100" xmlns:udt="urn:un:unece:uncefact:data:standard:UnqualifiedDataType:100" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        \\
    );

    // --- Document context: declares the Factur-X profile ---
    try w.writeAll(
        \\  <rsm:ExchangedDocumentContext>
        \\    <ram:GuidelineSpecifiedDocumentContextParameter>
        \\      <ram:ID>
    );
    try esc(w, guideline_basic);
    try w.writeAll(
        \\</ram:ID>
        \\    </ram:GuidelineSpecifiedDocumentContextParameter>
        \\  </rsm:ExchangedDocumentContext>
        \\
    );

    // --- Document header ---
    try w.writeAll("  <rsm:ExchangedDocument>\n    <ram:ID>");
    try esc(w, inv.invoiceNumber);
    try w.writeAll("</ram:ID>\n    <ram:TypeCode>380</ram:TypeCode>\n");
    try w.print("    <ram:IssueDateTime>\n      <udt:DateTimeString format=\"102\">{s}</udt:DateTimeString>\n    </ram:IssueDateTime>\n", .{issue});
    if (inv.note.len > 0) {
        try w.writeAll("    <ram:IncludedNote>\n      <ram:Content>");
        try esc(w, inv.note);
        try w.writeAll("</ram:Content>\n    </ram:IncludedNote>\n");
    }
    try w.writeAll("  </rsm:ExchangedDocument>\n");

    try w.writeAll("  <rsm:SupplyChainTradeTransaction>\n");

    // --- Line items ---
    for (inv.items, 0..) |item, i| {
        const line_net = try model.money(a, totals.line_net_cents[i]);
        const unit_price = try model.decimal2(a, item.unitPrice);
        const qty = try model.decimal2(a, item.quantity);
        const rate = try model.decimal2(a, item.taxRate);
        const cat = if (model.toCents(item.taxRate) == 0) "Z" else "S";

        try w.print("    <ram:IncludedSupplyChainTradeLineItem>\n", .{});
        try w.print("      <ram:AssociatedDocumentLineDocument>\n        <ram:LineID>{d}</ram:LineID>\n      </ram:AssociatedDocumentLineDocument>\n", .{i + 1});
        try w.writeAll("      <ram:SpecifiedTradeProduct>\n        <ram:Name>");
        try esc(w, item.description);
        try w.writeAll("</ram:Name>\n      </ram:SpecifiedTradeProduct>\n");
        try w.print("      <ram:SpecifiedLineTradeAgreement>\n        <ram:NetPriceProductTradePrice>\n          <ram:ChargeAmount>{s}</ram:ChargeAmount>\n        </ram:NetPriceProductTradePrice>\n      </ram:SpecifiedLineTradeAgreement>\n", .{unit_price});
        try w.print("      <ram:SpecifiedLineTradeDelivery>\n        <ram:BilledQuantity unitCode=\"{s}\">{s}</ram:BilledQuantity>\n      </ram:SpecifiedLineTradeDelivery>\n", .{ item.unit, qty });
        try w.writeAll("      <ram:SpecifiedLineTradeSettlement>\n");
        try w.print("        <ram:ApplicableTradeTax>\n          <ram:TypeCode>VAT</ram:TypeCode>\n          <ram:CategoryCode>{s}</ram:CategoryCode>\n          <ram:RateApplicablePercent>{s}</ram:RateApplicablePercent>\n        </ram:ApplicableTradeTax>\n", .{ cat, rate });
        try w.print("        <ram:SpecifiedTradeSettlementLineMonetarySummation>\n          <ram:LineTotalAmount>{s}</ram:LineTotalAmount>\n        </ram:SpecifiedTradeSettlementLineMonetarySummation>\n", .{line_net});
        try w.writeAll("      </ram:SpecifiedLineTradeSettlement>\n    </ram:IncludedSupplyChainTradeLineItem>\n");
    }

    // --- Header trade agreement (parties) ---
    try w.writeAll("    <ram:ApplicableHeaderTradeAgreement>\n");
    if (inv.buyerReference.len > 0) {
        try w.writeAll("      <ram:BuyerReference>");
        try esc(w, inv.buyerReference);
        try w.writeAll("</ram:BuyerReference>\n");
    }
    try writeParty(w, "SellerTradeParty", inv.seller);
    try writeParty(w, "BuyerTradeParty", inv.buyer);
    try w.writeAll("    </ram:ApplicableHeaderTradeAgreement>\n");

    // --- Delivery (empty in BASIC when no explicit delivery date) ---
    try w.writeAll("    <ram:ApplicableHeaderTradeDelivery/>\n");

    // --- Settlement: currency, VAT breakdown, payment terms, totals ---
    try w.writeAll("    <ram:ApplicableHeaderTradeSettlement>\n");
    try w.writeAll("      <ram:InvoiceCurrencyCode>");
    try esc(w, cur);
    try w.writeAll("</ram:InvoiceCurrencyCode>\n");

    for (totals.groups) |g| {
        const basis = try model.money(a, g.basis_cents);
        const tax = try model.money(a, g.tax_cents);
        const rate = try model.money(a, g.rate_bp);
        const cat = if (g.rate_bp == 0) "Z" else "S";
        try w.writeAll("      <ram:ApplicableTradeTax>\n");
        try w.print("        <ram:CalculatedAmount>{s}</ram:CalculatedAmount>\n", .{tax});
        try w.writeAll("        <ram:TypeCode>VAT</ram:TypeCode>\n");
        try w.print("        <ram:BasisAmount>{s}</ram:BasisAmount>\n", .{basis});
        try w.print("        <ram:CategoryCode>{s}</ram:CategoryCode>\n", .{cat});
        try w.print("        <ram:RateApplicablePercent>{s}</ram:RateApplicablePercent>\n", .{rate});
        try w.writeAll("      </ram:ApplicableTradeTax>\n");
    }

    if (inv.dueDate.len > 0) {
        const due = try model.dateYYYYMMDD(a, inv.dueDate);
        if (due.len == 8) {
            try w.print("      <ram:SpecifiedTradePaymentTerms>\n        <ram:DueDateDateTime>\n          <udt:DateTimeString format=\"102\">{s}</udt:DateTimeString>\n        </ram:DueDateDateTime>\n      </ram:SpecifiedTradePaymentTerms>\n", .{due});
        }
    }

    const line_total = try model.money(a, totals.line_total_cents);
    const tax_total = try model.money(a, totals.tax_total_cents);
    const grand = try model.money(a, totals.grand_total_cents);
    try w.writeAll("      <ram:SpecifiedTradeSettlementHeaderMonetarySummation>\n");
    try w.print("        <ram:LineTotalAmount>{s}</ram:LineTotalAmount>\n", .{line_total});
    try w.print("        <ram:TaxBasisTotalAmount>{s}</ram:TaxBasisTotalAmount>\n", .{line_total});
    try w.print("        <ram:TaxTotalAmount currencyID=\"{s}\">{s}</ram:TaxTotalAmount>\n", .{ cur, tax_total });
    try w.print("        <ram:GrandTotalAmount>{s}</ram:GrandTotalAmount>\n", .{grand});
    try w.print("        <ram:DuePayableAmount>{s}</ram:DuePayableAmount>\n", .{grand});
    try w.writeAll("      </ram:SpecifiedTradeSettlementHeaderMonetarySummation>\n");
    try w.writeAll("    </ram:ApplicableHeaderTradeSettlement>\n");

    try w.writeAll("  </rsm:SupplyChainTradeTransaction>\n");
    try w.writeAll("</rsm:CrossIndustryInvoice>\n");
}

fn writeParty(w: *Writer, tag: []const u8, p: model.Party) !void {
    try w.print("      <ram:{s}>\n        <ram:Name>", .{tag});
    try esc(w, p.name);
    try w.writeAll("</ram:Name>\n");
    if (p.street.len > 0 or p.zip.len > 0 or p.city.len > 0 or p.country.len > 0) {
        try w.writeAll("        <ram:PostalTradeAddress>\n");
        if (p.zip.len > 0) {
            try w.writeAll("          <ram:PostcodeCode>");
            try esc(w, p.zip);
            try w.writeAll("</ram:PostcodeCode>\n");
        }
        if (p.street.len > 0) {
            try w.writeAll("          <ram:LineOne>");
            try esc(w, p.street);
            try w.writeAll("</ram:LineOne>\n");
        }
        if (p.city.len > 0) {
            try w.writeAll("          <ram:CityName>");
            try esc(w, p.city);
            try w.writeAll("</ram:CityName>\n");
        }
        if (p.country.len > 0) {
            try w.writeAll("          <ram:CountryID>");
            try esc(w, p.country);
            try w.writeAll("</ram:CountryID>\n");
        }
        try w.writeAll("        </ram:PostalTradeAddress>\n");
    }
    if (p.email.len > 0) {
        try w.writeAll("        <ram:URIUniversalCommunication>\n          <ram:URIID schemeID=\"EM\">");
        try esc(w, p.email);
        try w.writeAll("</ram:URIID>\n        </ram:URIUniversalCommunication>\n");
    }
    if (p.vatId.len > 0) {
        try w.writeAll("        <ram:SpecifiedTaxRegistration>\n          <ram:ID schemeID=\"VA\">");
        try esc(w, p.vatId);
        try w.writeAll("</ram:ID>\n        </ram:SpecifiedTaxRegistration>\n");
    }
    try w.print("      </ram:{s}>\n", .{tag});
}

test "xml builds and contains key fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inv: model.Invoice = .{
        .invoiceNumber = "RE-1",
        .issueDate = "2024-06-01",
        .currency = "EUR",
        .seller = .{ .name = "Muster GmbH", .country = "DE", .vatId = "DE123456789" },
        .buyer = .{ .name = "Kunde AG" },
        .items = &.{.{ .description = "Beratung", .quantity = 10, .unit = "HUR", .unitPrice = 100, .taxRate = 19 }},
    };
    const totals = try model.computeTotals(a, inv);
    const xml = try build(a, inv, totals);
    try std.testing.expect(std.mem.indexOf(u8, xml, "urn:factur-x.eu:1p0:basic") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<ram:ID>RE-1</ram:ID>") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "20240601") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<ram:GrandTotalAmount>1190.00</ram:GrandTotalAmount>") != null);
}
