//! Invoice data model, JSON parsing, and amount/formatting helpers.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A trade party (seller or buyer).
pub const Party = struct {
    name: []const u8 = "",
    street: []const u8 = "",
    zip: []const u8 = "",
    city: []const u8 = "",
    country: []const u8 = "", // ISO 3166-1 alpha-2, e.g. "DE"
    vatId: []const u8 = "", // VAT identifier, e.g. "DE123456789"
    email: []const u8 = "",
};

/// A single invoice line item.
pub const Item = struct {
    description: []const u8 = "",
    quantity: f64 = 0,
    unit: []const u8 = "C62", // UN/ECE Rec 20 code; C62 = "one/piece", HUR = hour
    unitPrice: f64 = 0,
    taxRate: f64 = 0, // VAT percent, e.g. 19
};

/// The raw invoice as parsed from the input JSON.
pub const Invoice = struct {
    invoiceNumber: []const u8 = "",
    issueDate: []const u8 = "", // ISO date "YYYY-MM-DD"
    dueDate: []const u8 = "",
    currency: []const u8 = "EUR",
    buyerReference: []const u8 = "",
    note: []const u8 = "",
    seller: Party = .{},
    buyer: Party = .{},
    items: []const Item = &.{},
};

pub const ParseError = error{
    InvalidJson,
    MissingInvoiceNumber,
    MissingIssueDate,
    MissingSellerName,
    MissingBuyerName,
    NoItems,
} || Allocator.Error;

/// Parse and validate the input JSON into an `Invoice`.
/// All allocations are made in `a` (use an arena).
pub fn parse(a: Allocator, json: []const u8) ParseError!Invoice {
    const inv = std.json.parseFromSliceLeaky(Invoice, a, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidJson;

    if (inv.invoiceNumber.len == 0) return error.MissingInvoiceNumber;
    if (inv.issueDate.len == 0) return error.MissingIssueDate;
    if (inv.seller.name.len == 0) return error.MissingSellerName;
    if (inv.buyer.name.len == 0) return error.MissingBuyerName;
    if (inv.items.len == 0) return error.NoItems;
    return inv;
}

/// A VAT breakdown group: all lines sharing one tax rate.
pub const TaxGroup = struct {
    rate_bp: i64, // rate in basis points (percent * 100), e.g. 19% -> 1900
    basis_cents: i64, // net sum this rate applies to
    tax_cents: i64, // VAT amount for this group
};

/// Computed monetary totals, all in integer minor units (cents).
pub const Totals = struct {
    line_net_cents: []i64, // net amount per line item
    groups: []TaxGroup,
    line_total_cents: i64, // sum of line nets (BT-106)
    tax_total_cents: i64, // sum of VAT (BT-110)
    grand_total_cents: i64, // line_total + tax_total (BT-112)
};

/// Convert a currency/quantity f64 to integer cents, rounded to nearest.
pub fn toCents(x: f64) i64 {
    return @intFromFloat(@round(x * 100.0));
}

/// Compute line nets, VAT groups, and document totals from the invoice.
pub fn computeTotals(a: Allocator, inv: Invoice) Allocator.Error!Totals {
    const nets = try a.alloc(i64, inv.items.len);
    var groups: std.ArrayList(TaxGroup) = .empty;

    var line_total: i64 = 0;
    for (inv.items, 0..) |item, i| {
        const net = toCents(item.quantity * item.unitPrice);
        nets[i] = net;
        line_total += net;

        const rate_bp = toCents(item.taxRate); // percent * 100
        // Accumulate into the matching VAT group, or create a new one.
        var found = false;
        for (groups.items) |*g| {
            if (g.rate_bp == rate_bp) {
                g.basis_cents += net;
                found = true;
                break;
            }
        }
        if (!found) try groups.append(a, .{ .rate_bp = rate_bp, .basis_cents = net, .tax_cents = 0 });
    }

    var tax_total: i64 = 0;
    for (groups.items) |*g| {
        // tax = basis * (rate_bp / 10000), rounded to nearest cent.
        const num: i128 = @as(i128, g.basis_cents) * @as(i128, g.rate_bp);
        g.tax_cents = @intCast(@divTrunc(num + 5000, 10000));
        tax_total += g.tax_cents;
    }

    return .{
        .line_net_cents = nets,
        .groups = groups.items,
        .line_total_cents = line_total,
        .tax_total_cents = tax_total,
        .grand_total_cents = line_total + tax_total,
    };
}

/// Format integer cents as a plain decimal string, e.g. 119050 -> "1190.50".
pub fn money(a: Allocator, cents: i64) Allocator.Error![]u8 {
    const neg = cents < 0;
    const abs: u64 = @intCast(if (neg) -cents else cents);
    return std.fmt.allocPrint(a, "{s}{d}.{d:0>2}", .{
        if (neg) "-" else "",
        abs / 100,
        abs % 100,
    });
}

/// Format an f64 amount/quantity with exactly two decimals.
pub fn decimal2(a: Allocator, x: f64) Allocator.Error![]u8 {
    return money(a, toCents(x));
}

/// Convert an ISO date "YYYY-MM-DD" to the CII "102" format "YYYYMMDD".
/// Keeps only the first 8 digits found; returns "" if there are fewer.
pub fn dateYYYYMMDD(a: Allocator, iso: []const u8) Allocator.Error![]u8 {
    var buf: [8]u8 = undefined;
    var n: usize = 0;
    for (iso) |c| {
        if (c >= '0' and c <= '9') {
            if (n == 8) break;
            buf[n] = c;
            n += 1;
        }
    }
    if (n < 8) return a.dupe(u8, "");
    return a.dupe(u8, buf[0..8]);
}

test "computeTotals single rate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inv: Invoice = .{
        .invoiceNumber = "1",
        .issueDate = "2024-01-01",
        .seller = .{ .name = "S" },
        .buyer = .{ .name = "B" },
        .items = &.{
            .{ .description = "A", .quantity = 10, .unitPrice = 100, .taxRate = 19 },
            .{ .description = "B", .quantity = 2, .unitPrice = 50, .taxRate = 19 },
        },
    };
    const t = try computeTotals(a, inv);
    try std.testing.expectEqual(@as(i64, 110000), t.line_total_cents);
    try std.testing.expectEqual(@as(usize, 1), t.groups.len);
    try std.testing.expectEqual(@as(i64, 20900), t.tax_total_cents);
    try std.testing.expectEqual(@as(i64, 130900), t.grand_total_cents);
}

test "money formatting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("1190.50", try money(a, 119050));
    try std.testing.expectEqualStrings("0.09", try money(a, 9));
    try std.testing.expectEqualStrings("19.00", try money(a, 1900));
}

test "date conversion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("20240601", try dateYYYYMMDD(a, "2024-06-01"));
}
