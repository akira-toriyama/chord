// Config+Spans.swift — where a row's fields are, for the parsers of the rows.
//
// `Toml.parseWithSpans` reports every surviving assignment's key/value
// location in a side index keyed by tree path. This file is the bridge
// between that index and the row-shaped world the config parsers live
// in: a `RowSpans` view resolves "field name → location" for ONE row,
// with the row header as the fallback for fields that have no source
// bytes (synthesized desugar fields, absent fields, dotted keys the
// direct lookup misses).

import Foundation
import Toml

extension Config {

    /// Per-row view of `parseWithSpans`' location index: the row's
    /// `[[header]]` span plus each top-level field's key/value spans.
    /// Lookups fall back to the header so warnings about a field the
    /// index can't place still attribute to the row.
    struct RowSpans: Sendable {
        var header: Toml.SourceSpan?
        var fields: [String: Toml.EntrySpans]

        static let none = RowSpans(header: nil, fields: [:])

        /// The field's key position — unknown-key and
        /// conflicting-field warnings point here.
        func key(_ field: String) -> Toml.SourceSpan? {
            fields[field]?.key ?? header
        }

        /// The field's value position — malformed-value warnings
        /// point here.
        func value(_ field: String) -> Toml.SourceSpan? {
            fields[field]?.value ?? header
        }
    }

    /// Resolve the per-field spans for one array-of-tables `row`
    /// living at `prefix` (e.g. `[.key("bindings"), .index(0)]`).
    static func rowSpans(
        _ row: Toml.Row,
        at prefix: [Toml.PathSegment],
        in spanned: Toml.SpannedTree
    ) -> RowSpans {
        var fields: [String: Toml.EntrySpans] = [:]
        for f in row.fields.keys {
            if let es = spanned.entrySpans[prefix + [.key(f)]] {
                fields[f] = es
            }
        }
        return RowSpans(
            // A row written inline has no header of its own.
            header: row.span ?? spanned.headerSpans[prefix]
                ?? spanned.entrySpans[prefix.dropLast()]?.value,
            fields: fields)
    }
}

extension Toml.Value {
    /// `[[x]]` rows, or the same rows written inline (`x = [{ … }, { … }]`), which the
    /// declaration accepts too.
    var rows: [Toml.Row]? {
        if let rows = asArrayOfTables { return rows }
        guard let items = asArray else { return nil }
        let tables = items.compactMap(\.asTable)
        return tables.count == items.count
            ? tables.map { Toml.Row(fields: $0, span: nil) } : nil
    }
}
