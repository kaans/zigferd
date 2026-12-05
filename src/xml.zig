//! Generates a Factur-X / ZUGFeRD Cross Industry Invoice (CII) XML document
//! at the BASIC profile level. This is the metadata that gets embedded into
//! the PDF as `factur-x.xml`.
//!
//! Uses the `xml` library's streaming `Writer`, which tracks the open-element
//! stack (so tags can never mismatch) and escapes all text/attribute values.
const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const xml = @import("xml");

/// Factur-X BASIC profile guideline identifier (BT-24).
const guideline_basic = "urn:cen.eu:en16931:2017#compliant#urn:factur-x.eu:1p0:basic";

// CII namespace URIs.
const ns_rsm = "urn:un:unece:uncefact:data:standard:CrossIndustryInvoice:100";
const ns_ram = "urn:un:unece:uncefact:data:standard:ReusableAggregateBusinessInformationEntity:100";
const ns_qdt = "urn:un:unece:uncefact:data:standard:QualifiedDataType:100";
const ns_udt = "urn:un:unece:uncefact:data:standard:UnqualifiedDataType:100";

const W = xml.Writer;

/// Build the CII XML for `inv` using the pre-computed `totals`.
/// Returned bytes are allocated in `a`.
pub fn build(a: Allocator, inv: model.Invoice, totals: model.Totals) Allocator.Error![]u8 {
    var aw = std.Io.Writer.Allocating.init(a);
    // We keep conventional rsm/ram/udt prefixes by driving the writer in
    // non-namespace-aware mode and declaring the namespaces ourselves.
    var w = W.init(a, &aw.writer, .{ .indent = "  ", .namespace_aware = false });
    defer w.deinit();
    buildInner(a, &w, inv, totals) catch return error.OutOfMemory;
    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

/// Write an element whose entire content is a single text value.
fn leaf(w: *W, name: []const u8, value: []const u8) !void {
    try w.elementStart(name);
    try w.text(value);
    try w.elementEnd();
}

fn buildInner(a: Allocator, w: *W, inv: model.Invoice, totals: model.Totals) !void {
    const cur = inv.currency;
    const issue = try model.dateYYYYMMDD(a, inv.issueDate);

    try w.xmlDeclaration("UTF-8", null);

    try w.elementStart("rsm:CrossIndustryInvoice");
    try w.attribute("xmlns:rsm", ns_rsm);
    try w.attribute("xmlns:ram", ns_ram);
    try w.attribute("xmlns:qdt", ns_qdt);
    try w.attribute("xmlns:udt", ns_udt);

    // --- Document context: declares the Factur-X profile ---
    try w.elementStart("rsm:ExchangedDocumentContext");
    try w.elementStart("ram:GuidelineSpecifiedDocumentContextParameter");
    try leaf(w, "ram:ID", guideline_basic);
    try w.elementEnd();
    try w.elementEnd();

    // --- Document header ---
    try w.elementStart("rsm:ExchangedDocument");
    try leaf(w, "ram:ID", inv.invoiceNumber);
    try leaf(w, "ram:TypeCode", "380");
    try w.elementStart("ram:IssueDateTime");
    try dateString(w, issue);
    try w.elementEnd();
    if (inv.note.len > 0) {
        try w.elementStart("ram:IncludedNote");
        try leaf(w, "ram:Content", inv.note);
        try w.elementEnd();
    }
    try w.elementEnd();

    try w.elementStart("rsm:SupplyChainTradeTransaction");

    // --- Line items ---
    for (inv.items, 0..) |item, i| {
        const line_net = try model.money(a, totals.line_net_cents[i]);
        const unit_price = try model.decimal2(a, item.unitPrice);
        const qty = try model.decimal2(a, item.quantity);
        const rate = try model.decimal2(a, item.taxRate);
        const cat = if (model.toCents(item.taxRate) == 0) "Z" else "S";

        try w.elementStart("ram:IncludedSupplyChainTradeLineItem");

        try w.elementStart("ram:AssociatedDocumentLineDocument");
        try leaf(w, "ram:LineID", try std.fmt.allocPrint(a, "{d}", .{i + 1}));
        try w.elementEnd();

        try w.elementStart("ram:SpecifiedTradeProduct");
        try leaf(w, "ram:Name", item.description);
        try w.elementEnd();

        try w.elementStart("ram:SpecifiedLineTradeAgreement");
        try w.elementStart("ram:NetPriceProductTradePrice");
        try leaf(w, "ram:ChargeAmount", unit_price);
        try w.elementEnd();
        try w.elementEnd();

        try w.elementStart("ram:SpecifiedLineTradeDelivery");
        try w.elementStart("ram:BilledQuantity");
        try w.attribute("unitCode", item.unit);
        try w.text(qty);
        try w.elementEnd();
        try w.elementEnd();

        try w.elementStart("ram:SpecifiedLineTradeSettlement");
        try w.elementStart("ram:ApplicableTradeTax");
        try leaf(w, "ram:TypeCode", "VAT");
        try leaf(w, "ram:CategoryCode", cat);
        try leaf(w, "ram:RateApplicablePercent", rate);
        try w.elementEnd();
        try w.elementStart("ram:SpecifiedTradeSettlementLineMonetarySummation");
        try leaf(w, "ram:LineTotalAmount", line_net);
        try w.elementEnd();
        try w.elementEnd();

        try w.elementEnd(); // IncludedSupplyChainTradeLineItem
    }

    // --- Header trade agreement (parties) ---
    try w.elementStart("ram:ApplicableHeaderTradeAgreement");
    if (inv.buyerReference.len > 0) try leaf(w, "ram:BuyerReference", inv.buyerReference);
    try writeParty(w, "ram:SellerTradeParty", inv.seller);
    try writeParty(w, "ram:BuyerTradeParty", inv.buyer);
    try w.elementEnd();

    // --- Delivery (empty in BASIC when no explicit delivery date) ---
    try w.elementStart("ram:ApplicableHeaderTradeDelivery");
    try w.elementEnd();

    // --- Settlement: currency, VAT breakdown, payment terms, totals ---
    try w.elementStart("ram:ApplicableHeaderTradeSettlement");
    try leaf(w, "ram:InvoiceCurrencyCode", cur);

    for (totals.groups) |g| {
        const cat = if (g.rate_bp == 0) "Z" else "S";
        try w.elementStart("ram:ApplicableTradeTax");
        try leaf(w, "ram:CalculatedAmount", try model.money(a, g.tax_cents));
        try leaf(w, "ram:TypeCode", "VAT");
        try leaf(w, "ram:BasisAmount", try model.money(a, g.basis_cents));
        try leaf(w, "ram:CategoryCode", cat);
        try leaf(w, "ram:RateApplicablePercent", try model.money(a, g.rate_bp));
        try w.elementEnd();
    }

    if (inv.dueDate.len > 0) {
        const due = try model.dateYYYYMMDD(a, inv.dueDate);
        if (due.len == 8) {
            try w.elementStart("ram:SpecifiedTradePaymentTerms");
            try w.elementStart("ram:DueDateDateTime");
            try dateString(w, due);
            try w.elementEnd();
            try w.elementEnd();
        }
    }

    const line_total = try model.money(a, totals.line_total_cents);
    try w.elementStart("ram:SpecifiedTradeSettlementHeaderMonetarySummation");
    try leaf(w, "ram:LineTotalAmount", line_total);
    try leaf(w, "ram:TaxBasisTotalAmount", line_total);
    try w.elementStart("ram:TaxTotalAmount");
    try w.attribute("currencyID", cur);
    try w.text(try model.money(a, totals.tax_total_cents));
    try w.elementEnd();
    try leaf(w, "ram:GrandTotalAmount", try model.money(a, totals.grand_total_cents));
    try leaf(w, "ram:DuePayableAmount", try model.money(a, totals.grand_total_cents));
    try w.elementEnd();

    try w.elementEnd(); // ApplicableHeaderTradeSettlement
    try w.elementEnd(); // SupplyChainTradeTransaction
    try w.elementEnd(); // CrossIndustryInvoice
    try w.eof();
}

/// Write the `<udt:DateTimeString format="102">YYYYMMDD</udt:DateTimeString>`.
fn dateString(w: *W, yyyymmdd: []const u8) !void {
    try w.elementStart("udt:DateTimeString");
    try w.attribute("format", "102");
    try w.text(yyyymmdd);
    try w.elementEnd();
}

fn writeParty(w: *W, tag: []const u8, p: model.Party) !void {
    try w.elementStart(tag);
    try leaf(w, "ram:Name", p.name);
    if (p.street.len > 0 or p.zip.len > 0 or p.city.len > 0 or p.country.len > 0) {
        try w.elementStart("ram:PostalTradeAddress");
        if (p.zip.len > 0) try leaf(w, "ram:PostcodeCode", p.zip);
        if (p.street.len > 0) try leaf(w, "ram:LineOne", p.street);
        if (p.city.len > 0) try leaf(w, "ram:CityName", p.city);
        if (p.country.len > 0) try leaf(w, "ram:CountryID", p.country);
        try w.elementEnd();
    }
    if (p.email.len > 0) {
        try w.elementStart("ram:URIUniversalCommunication");
        try w.elementStart("ram:URIID");
        try w.attribute("schemeID", "EM");
        try w.text(p.email);
        try w.elementEnd();
        try w.elementEnd();
    }
    if (p.vatId.len > 0) {
        try w.elementStart("ram:SpecifiedTaxRegistration");
        try w.elementStart("ram:ID");
        try w.attribute("schemeID", "VA");
        try w.text(p.vatId);
        try w.elementEnd();
        try w.elementEnd();
    }
    try w.elementEnd();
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
    const out = try build(a, inv, totals);
    try std.testing.expect(std.mem.indexOf(u8, out, "urn:factur-x.eu:1p0:basic") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<ram:ID>RE-1</ram:ID>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "20240601") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<ram:GrandTotalAmount>1190.00</ram:GrandTotalAmount>") != null);
}

test "xml escapes special characters in text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inv: model.Invoice = .{
        .invoiceNumber = "A&B<1>",
        .issueDate = "2024-06-01",
        .seller = .{ .name = "S" },
        .buyer = .{ .name = "B" },
        .items = &.{.{ .description = "x", .quantity = 1, .unitPrice = 1, .taxRate = 0 }},
    };
    const totals = try model.computeTotals(a, inv);
    const out = try build(a, inv, totals);
    try std.testing.expect(std.mem.indexOf(u8, out, "A&amp;B&lt;1>") != null);
}
