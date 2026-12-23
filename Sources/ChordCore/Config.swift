import ConfigSchema
import Foundation
import Toml

/// config.toml → [ChordConfig]. sill's ConfigSchema reads the file, decodes the plain
/// tables and checks the whole of it against one declaration (Config+Spec.swift). The
/// rows, whose values have grammars of their own, are parsed here.
///
/// A mistake costs the key or the binding it is in, and is reported: a typo in one
/// binding never disables the daemon. `chord config --validate --strict` is the
/// strict path.
public enum Config {
    public struct ParseResult: Sendable {
        public var config: ChordConfig
        /// In the order of the file.
        public var warnings: [ConfigWarning]
        public var droppedBindings: Int
        /// Absolute path the result was loaded from, or `nil` if
        /// `parse(_:)` was called directly with an in-memory string.
        public var sourcePath: String?

        /// Whether `config --validate` has more to say about the file. A config that
        /// is not there is a warning, and there is nothing in it to look at.
        public var hasDetails: Bool {
            droppedBindings > 0 || warnings.contains { $0.kind != .configNotFound }
        }
    }

    /// The file cannot be read, or is not TOML. Nothing in it is used.
    public struct LoadError: Error, CustomStringConvertible {
        public let description: String
    }

    /// Read + parse the file at [ChordConfig.path]. A missing file
    /// is *not* an error: returns an empty config. (The README
    /// tells users to `curl` the template into place; an empty
    /// daemon is a perfectly reasonable startup state.)
    public static func load(path: String = ChordConfig.path) throws -> ParseResult {
        var result = try read(ChordConfigSchema.file(path).load())
        result.sourcePath = path
        return result
    }

    /// `load` for text that is not on disk.
    public static func parse(_ text: String) throws -> ParseResult {
        try read(ChordConfigSchema.file(ChordConfig.path).load(text: text))
    }

    private static func read(_ load: ConfigLoad<ConfigRoot>) throws -> ParseResult {
        guard let root = load.root else {
            throw LoadError(description: load.messages.joined(separator: "\n"))
        }
        if load.status == .missing {
            return ParseResult(
                config: .init(),
                warnings: [
                    ConfigWarning(
                        kind: .configNotFound, message: "config not found at \(load.path)")
                ], droppedBindings: 0)
        }
        var warnings: [ConfigWarning] = []
        let battery = battery(
            root.battery, span: load.tree.entrySpan(.key("battery"), .key("action-shell"))?.value,
            actionAliases: root.actionAliases, warnings: &warnings)
        let rows = parseRows(
            load.tree, actionAliases: root.actionAliases,
            inputAliases: root.inputAliases.mapValues(\.modifiers),
            vkeyAliases: root.vkeyAliases, warnings: &warnings)
        return ParseResult(
            config: ChordConfig(
                options: root.options, bindings: rows.bindings, fallbacks: rows.fallbacks,
                actionAliases: root.actionAliases,
                inputAliases: Dictionary(
                    uniqueKeysWithValues: root.inputAliases.values.map { ($0.name, $0.body) }),
                battery: battery),
            warnings: merge(load.errors, in: load.tree, with: warnings),
            droppedBindings: rows.dropped)
    }

    /// The four kinds of `[[row]]`, as the bindings the matcher runs on.
    private static func parseRows(
        _ spanned: Toml.SpannedTree,
        actionAliases: [String: String],
        inputAliases: [String: Modifiers],
        vkeyAliases: [String: UInt8],
        warnings: inout [ConfigWarning]
    ) -> (bindings: [Binding], fallbacks: [Binding], dropped: Int) {
        let root = spanned.tree

        // v0.7.0 sequence sugar: parse `[[sequence]]` rows first and
        // expand them into prefix + child bindings. The expansion
        // produces ordinary Binding values (no new runtime concepts),
        // and the expanded set is prepended to `[[bindings]]` so the
        // prefix wins over a regular binding with the same trigger
        // (= first-match-wins yields the documented "sequence wins"
        // semantics without needing an extra precedence dimension).
        let seq = parseSequences(
            spanned: spanned,
            actionAliases: actionAliases,
            inputAliases: inputAliases,
            vkeyAliases: vkeyAliases,
            warnings: &warnings)

        var bindings: [Binding] = seq.expanded
        var dropped = seq.dropped
        let rows = root["bindings"]?.rows ?? []
        var bindingIndex = 0
        for (ri, row) in rows.enumerated() {
            // v0.8.0 per-app sugar: a `[[bindings]]` row with a
            // `[[bindings.per-app]]` AoT child expands to N siblings,
            // one per per-app entry, with `apps = [bundle-id]` and
            // the entry's action-* fields layered onto the base row.
            // Each synthesized row carries its resolved spans alongside
            // its fields (the per-app entry's field spans win).
            let prefix: [Toml.PathSegment] = [.key("bindings"), .index(ri)]
            let synthRows: [(row: [String: Toml.Value], spans: RowSpans)]
            switch expandBindingPerApp(row, at: prefix, in: spanned, warnings: &warnings) {
            case .single(let r, let s): synthRows = [(r, s)]
            case .many(let rs): synthRows = rs
            case .invalid: dropped += 1; continue
            }

            for synth in synthRows {
                guard
                    let b = makeBinding(
                        from: synth.row,
                        spans: synth.spans,
                        index: bindingIndex,
                        isFallback: false,
                        actionAliases: actionAliases,
                        inputAliases: inputAliases,
                        vkeyAliases: vkeyAliases,
                        warnings: &warnings)
                else {
                    dropped += 1
                    continue
                }
                bindingIndex += 1
                // Sequence-prefix collision: a regular binding sharing
                // (trigger, modifiers) with a `[[sequence]]` prefix is
                // dropped with a warning (sequence wins, document order).
                // Children carry a `.variable` condition so they don't
                // collide unconditionally.
                if let collision = seq.prefixes.first(where: { p in
                    p.trigger == b.trigger && p.modifiers == b.modifiers
                }) {
                    let span = synth.spans.value("input")
                    warnings.append(
                        ConfigWarning(
                            kind: .sequenceParseError,
                            message:
                                "[[bindings]] '\(b.name)'" + sourceTag(span)
                                + ": input '\(b.inputRaw)' collides with "
                                + "[[sequence]] prefix '\(collision.name)' — "
                                + "regular binding dropped (sequence wins)",
                            source: span, bindingName: b.name))
                    dropped += 1
                    continue
                }
                bindings.append(b)
            }
        }

        // Duplicate `name` detection. Two user-named bindings sharing
        // a name still both load (chord doesn't enforce uniqueness),
        // but `config --show --json` consumers and the `daemon --reload --dry-run`
        // name-keyed diff can't distinguish them. Synthetic
        // `binding-N` names from makeBinding's index fallback are
        // exempt — they're unique by construction.
        let synthBindingName = #/^binding-\d+$/#
        var seenUserNames: [String: Int] = [:]
        for b in bindings {
            if b.name.contains(synthBindingName) { continue }
            seenUserNames[b.name, default: 0] += 1
        }
        for (name, count) in seenUserNames where count > 1 {
            warnings.append(
                ConfigWarning(
                    kind: .duplicateBindingName,
                    message:
                        "duplicate binding name '\(name)' appears \(count) times — "
                        + "name-keyed tooling (config --show / daemon --reload --dry-run diff) "
                        + "cannot distinguish them",
                    bindingName: name))
        }

        // v0.8.0 [[remap]] sugar: expand each row into N action-keys
        // bindings (one per `map` entry). Appended AFTER regular
        // bindings so a specific `[[bindings]]` row can override a
        // bulk remap entry via first-match-wins.
        let remap = parseRemaps(
            spanned: spanned,
            actionAliases: actionAliases,
            inputAliases: inputAliases,
            vkeyAliases: vkeyAliases,
            warnings: &warnings)
        bindings.append(contentsOf: remap.expanded)
        dropped += remap.dropped

        var fallbacks: [Binding] = []
        let fbRows = root["fallbacks"]?.rows ?? []
        var fbExpansionIndex = 0
        for (ri, row) in fbRows.enumerated() {
            let expanded = expandFallbackRow(
                row,
                at: [.key("fallbacks"), .index(ri)], in: spanned,
                warnings: &warnings)
            switch expanded {
            case .single(let r, let s):
                if let b = makeBinding(
                    from: r, spans: s,
                    index: fbExpansionIndex,
                    isFallback: true,
                    actionAliases: actionAliases,
                    inputAliases: inputAliases,
                    vkeyAliases: vkeyAliases,
                    warnings: &warnings)
                {
                    fallbacks.append(b)
                    fbExpansionIndex += 1
                } else {
                    dropped += 1
                }
            case .many(let rows):
                for (r, s) in rows {
                    if let b = makeBinding(
                        from: r, spans: s,
                        index: fbExpansionIndex,
                        isFallback: true,
                        actionAliases: actionAliases,
                        inputAliases: inputAliases,
                        vkeyAliases: vkeyAliases,
                        warnings: &warnings)
                    {
                        fallbacks.append(b)
                        fbExpansionIndex += 1
                    } else {
                        dropped += 1
                    }
                }
            case .invalid:
                dropped += 1
            }
        }

        return (bindings, fallbacks, dropped)
    }

    /// Render the `(config.toml:N:C)` suffix attached to warnings —
    /// `(config.toml:N)` when the span carries no column, the empty
    /// string when there is no span at all (better to drop the suffix
    /// than print "config.toml:?"). Internal so extension parsers
    /// format the suffix consistently with the in-file emitters.
    static func sourceTag(_ span: Toml.SourceSpan?) -> String {
        guard let span else { return "" }
        guard let column = span.column else {
            return " (config.toml:\(span.line))"
        }
        return " (config.toml:\(span.line):\(column))"
    }
}
