# zigferd

Create German e-invoices (E-Rechnung) in the **ZUGFeRD / Factur-X** format,
written in Zig. The core compiles to **WebAssembly** and runs entirely in the
browser: you fill in a form, and it produces a single PDF with the
`factur-x.xml` metadata embedded (BASIC profile).

The input is JSON with the minimum information needed for an invoice; the
output is one PDF that is both human-readable and machine-readable.

## How it works

```
JSON invoice ──► model (parse + VAT/totals) ──► factur-x.xml (CII, BASIC)
                                              └─► PDF page (human-readable)
                                                   └─ embeds the XML as an
                                                      associated file + XMP
```

- `src/model.zig` — invoice data model, JSON parsing, VAT grouping and totals
  (all amounts in integer cents to avoid float rounding surprises).
- `src/xml.zig` — Cross Industry Invoice (CII) XML at the Factur-X BASIC
  profile, built with the [`zig-xml`](https://github.com/ianprime0509/zig-xml)
  streaming writer (auto-escaping, open-element tracking).
- `src/pdf_builder.zig` — a small PDF object model (typed dict/array/name/
  stream/ref values) with automatic object numbering, stream `/Length`, xref
  table and trailer. No hand-tracked byte offsets.
- `src/pdf.zig` — assembles the ZUGFeRD PDF via the builder: renders the
  invoice page and embeds the XML (`/AFRelationship /Alternative`) plus XMP
  metadata with the Factur-X extension schema and a PDF/A-3 identifier.
- `src/wasm.zig` — WebAssembly exports for the website.
- `src/main.zig` — native CLI for local testing.
- `web/index.html` — the website (form, live totals, in-browser preview,
  download).

## Dependencies

- [`zig-xml`](https://github.com/ianprime0509/zig-xml) (0BSD) — pure-Zig XML
  reader/writer, pinned in `build.zig.zon`. `zig build` fetches it
  automatically. The PDF side has no external dependency (no mature Zig PDF
  library supports PDF/A-3 embedded files for `wasm32-freestanding`), so the
  object-model builder in `src/pdf_builder.zig` is used instead.

## Build

```sh
zig build            # builds the native CLI and web/zigferd.wasm
zig build wasm       # builds only web/zigferd.wasm
zig build test       # runs the unit tests
```

## Run in the browser

`zig build` places `zigferd.wasm` next to `web/index.html`. Serve the folder
over HTTP (the browser will not load the module from a `file://` URL):

```sh
cd web
python3 -m http.server 8000
# open http://localhost:8000
```

## Run the CLI

```sh
zig build
./zig-out/bin/zigferd invoice.json invoice.pdf
```

## Input format

```json
{
  "invoiceNumber": "RE-2024-001",
  "issueDate": "2024-06-01",
  "dueDate": "2024-06-30",
  "currency": "EUR",
  "buyerReference": "PO-42",
  "note": "Zahlbar innerhalb von 30 Tagen.",
  "seller": { "name": "Muster GmbH", "street": "Musterstraße 1", "zip": "12345", "city": "Berlin", "country": "DE", "vatId": "DE123456789", "email": "rechnung@muster.de" },
  "buyer":  { "name": "Kunde AG", "street": "Kundenweg 2", "zip": "54321", "city": "Köln", "country": "DE" },
  "items": [
    { "description": "Beratung", "quantity": 10, "unit": "HUR", "unitPrice": 100.0, "taxRate": 19.0 },
    { "description": "Versand",  "quantity": 1,  "unit": "C62", "unitPrice": 15.5,  "taxRate": 7.0 }
  ]
}
```

`invoiceNumber`, `issueDate`, `seller.name`, `buyer.name` and at least one line
item are required. `unit` is a UN/ECE Rec 20 code (`C62` = piece, `HUR` = hour,
`DAY` = day, `KGM` = kg, `MTR` = metre).

## Scope / limitations

- Targets the **BASIC** Factur-X profile (header + line items + VAT breakdown).
- The PDF follows PDF/A-3 conventions (embedded file via the `/AF` array, XMP
  with the Factur-X extension schema) so invoice readers detect and extract the
  XML, but it is **not strictly PDF/A-3 conformant**: it uses the standard
  Helvetica font (not embedded) and no ICC output intent, which full PDF/A-3
  validation requires. This keeps the generator small and dependency-free.
- Validate generated files against a reference validator before production use.

## References

- [FeRD / ZUGFeRD specification](https://www.ferd-net.de/)
- [ZUGFeRD sample corpus](https://github.com/ZUGFeRD/corpus)
- [EN 16931 field to CII mapping](https://e-invoice.be/en16931-mapper)
- [Mustang validator](https://www.mustangproject.org/)
