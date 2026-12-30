// Config+Report.swift — one list of warnings out of two readers of the file: sill,
// which checks it against the declaration, and the parsers of the rows.

import ConfigSchema
import Foundation
import Toml

extension Config {
    /// sill's errors and the parsers' warnings, in the order of the file.
    ///
    /// Both see a row that lacks an input, or a delay of 0. The parser's words win: it
    /// names the binding, and it is what dropped the row. So sill's error about a row is
    /// left out when a parser spoke about the same row, except for what no parser looks
    /// at: a name nobody declared, and the keys sill decodes. Of those keys, a parser
    /// looks at `apps` and `input-source`: sill says that a value of another type is
    /// ignored, and the parser says that it cost the row.
    static func merge(
        _ errors: [ValidationError], in tree: Toml.SpannedTree, with warnings: [ConfigWarning]
    ) -> [ConfigWarning] {
        let judged = Set(warnings.compactMap { $0.source.flatMap(tree.row(at:)) })
        let decoded = Set(ChordConfigSchema.scopeFields.map { Toml.PathSegment.key($0.key) })
        let refused = Set(
            warnings.filter { $0.kind == .fieldTypeMismatch }.compactMap(\.source))
        let kept = errors.filter { error in
            if case .unknownKey = error.rule { return true }
            if case .typeMismatch(let key, _) = error.rule, error.path.last == .key(key),
                scopeKeys.contains(key),
                // The parser has no place for a table but the header of its row.
                [error.span, tree.headerSpans[error.path.dropLast()]]
                    .contains(where: { $0.map(refused.contains) ?? false })
            {
                return false
            }
            guard let row = tree.row(holding: error.path) ?? error.span.flatMap(tree.row(at:)),
                judged.contains(row)
            else { return true }
            return !decoded.isDisjoint(with: error.path)
        }
        let nowhere = Toml.SourceSpan(line: 0)
        return (kept.map { warning(for: $0, in: tree) } + warnings)
            .sorted { ($0.source ?? nowhere).isBefore($1.source ?? nowhere) }
    }

    private static func warning(
        for error: ValidationError, in tree: Toml.SpannedTree
    ) -> ConfigWarning {
        ConfigWarning(
            kind: kind(of: error), message: error.message(in: "config.toml"),
            source: error.span, bindingName: name(for: error.path, in: tree))
    }

    /// The wire names of chord.bindings.v4, which are older than sill's rules and finer
    /// in some tables.
    private static func kind(of error: ValidationError) -> ConfigWarning.Kind {
        guard case .key(let table)? = error.path.first else { return .other }
        // About one key of the table, and not about the table.
        let isInside = error.path.count > 1
        switch (table, error.rule) {
        case ("options", .unknownKey) where isInside: return .unknownOptionKey
        case (_, .unknownKey): return .unknownKey
        case ("battery", .typeMismatch) where isInside: return .fieldTypeMismatch
        case ("battery", _): return .batteryInvalid
        case ("action-aliases", .typeMismatch) where isInside: return .actionAliasNonString
        case ("input-aliases", .typeMismatch) where isInside: return .inputAliasNonString
        case ("input-aliases", .refused): return .inputAliasInvalidBody
        case ("input-aliases", .dropped):
            return InputParser.reservedModifierTokens.contains(
                error.path.last?.description.lowercased() ?? "")
                ? .inputAliasShadowsModifier : .other
        case ("v-key-aliases", _) where isInside: return .vkeyAliasInvalid
        case (_, .typeMismatch): return .fieldTypeMismatch
        case (_, .dependency("when-var-value", _)): return .conditionParseError
        case (_, .rejectedKey(let key)), (_, .dependency(let key, _)):
            return key.hasPrefix("action-drag-scroll")
                ? .dragScrollParseError : .actionSetParseError
        default: return .other
        }
    }

    /// The `name` of the row that holds `path`, or of the one around it. For an alias,
    /// the alias.
    private static func name(for path: [Toml.PathSegment], in tree: Toml.SpannedTree) -> String? {
        if path.count == 2, case .key(let table) = path[0], table.hasSuffix("-aliases") {
            return path[1].description
        }
        var here: Toml.Value? = .table(tree.tree)
        var name: String?
        for segment in path {
            switch segment {
            case .key(let key): here = here?.asTable?[key]
            case .index(let index):
                guard let rows = here?.rows, rows.indices.contains(index) else { return name }
                here = .table(rows[index].fields)
                name = rows[index]["name"]?.asString ?? name
            }
        }
        return name
    }
}

private extension Toml.SpannedTree {
    /// The `[[row]]` a place in the file belongs to.
    func row(at span: Toml.SourceSpan) -> [Toml.PathSegment]? {
        headerSpans.filter { !span.isBefore($0.value) }
            .max { $0.value.isBefore($1.value) }
            .flatMap { row(holding: $0.key) }
    }

    /// The innermost `[[row]]` on the way to `path`.
    func row(holding path: [Toml.PathSegment]) -> [Toml.PathSegment]? {
        path.indices.reversed().lazy
            .filter { if case .index = path[$0] { true } else { false } }
            .map { Array(path[...$0]) }
            .first { headerSpans[$0] != nil }
    }
}

private extension Toml.SourceSpan {
    func isBefore(_ other: Self) -> Bool {
        (line, column ?? 0) < (other.line, other.column ?? 0)
    }
}
