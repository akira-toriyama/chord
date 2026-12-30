// Config+Binding.swift — #51 split of Config.swift.
// `makeBinding` (the per-row Binding synthesiser, internal so the
// sugar-expansion extensions can route synthetic rows through it)
// + its `hasOnUpAction` helper. Members of `enum Config`.

import Foundation
import Toml

extension Config {
    /// Internal so the extension files (Config+Sequence.swift,
    /// Config+Remap.swift, Config+Expansion.swift) can synthesize TOML
    /// rows and route them through the same validation as user-authored
    /// rows.
    static func makeBinding(
        from row: [String: Toml.Value], spans: RowSpans, index: Int,
        isFallback: Bool,
        actionAliases: [String: String],
        inputAliases: [String: Modifiers],
        vkeyAliases: [String: UInt8] = [:],
        allowReservedVarNames: Bool = false,
        warnings: inout [ConfigWarning]
    ) -> Binding? {
        let section = isFallback ? "[[fallbacks]]" : "[[bindings]]"
        let name = row["name"]?.asString ?? "binding-\(index + 1)"
        // Locations are resolved by the caller from parseWithSpans' entry
        // index and passed in as a per-field view — synthesized desugar rows
        // carry no source bytes, so the spans travel alongside the fields,
        // not inside them (no synthetic dict key). Each warning below picks
        // the field it is actually about; a field with no source falls back
        // to the row header.
        guard let inputRaw = row["input"]?.asString else {
            let span = spans.header
            warnings.append(
                ConfigWarning(
                    kind: .missingInput,
                    message: "\(section) '\(name)'\(sourceTag(span)): missing 'input'",
                    source: span, bindingName: name))
            return nil
        }
        let parsed: InputParser.Parsed
        do {
            parsed = try InputParser.parse(
                inputRaw,
                allowWildcard: isFallback,
                allowModifiersOnly: !isFallback,
                inputAliases: inputAliases,
                vkeyAliases: vkeyAliases)
        } catch let e as InputParser.InputParseError {
            // Differentiate `$name` typos (undefinedInputAlias) from
            // plain modifier typos (unknownToken) so CI / schema
            // consumers can branch on the structured kind.
            let kind: ConfigWarning.Kind
            if case .undefinedInputAlias = e {
                kind = .undefinedInputAlias
            } else {
                kind = .unknownInputToken
            }
            let span = spans.value("input")
            warnings.append(
                ConfigWarning(
                    kind: kind,
                    message: "\(section) '\(name)'\(sourceTag(span)): \(e)",
                    source: span, bindingName: name))
            return nil
        } catch {
            let span = spans.value("input")
            warnings.append(
                ConfigWarning(
                    kind: .unknownInputToken,
                    message: "\(section) '\(name)'\(sourceTag(span)): \(error)",
                    source: span, bindingName: name))
            return nil
        }
        // `action-drag-scroll-*` tuning with no `action-drag-scroll` to tune.
        // Checked ahead of parseAction so the message names the orphan key
        // instead of the generic "no action-* key provided".
        if rejectOrphanDragScrollTuning(
            row: row, section: section, name: name,
            spans: spans, warnings: &warnings)
        {
            return nil
        }
        let actionResult = parseAction(
            row: row,
            section: section,
            name: name,
            spans: spans,
            actionAliases: actionAliases,
            suffix: "",
            required: true,
            allowReservedVarNames: allowReservedVarNames,
            warnings: &warnings)
        guard let parsedAction = actionResult else { return nil }

        // Drag-scroll is bounded by its own release. A trigger that has no
        // paired release would open a mode only the watchdog could ever
        // close — the cursor would stay pinned for `max-ms` with nothing
        // the user could press to stop it. `.scroll` has no up half at all
        // (registerPendingUp skips it), and `.modifiersOnly` reports mask
        // transitions rather than a down/up pair.
        if case .dragScroll = parsedAction.action {
            let unpaired: String?
            switch parsed.trigger {
            case .scroll: unpaired = "a scroll trigger"
            case .modifiersOnly: unpaired = "a modifiers-only trigger"
            case .key, .mouseButton, .vkey, .anyKey, .anyVKey: unpaired = nil
            }
            if let unpaired {
                let span = spans.value("action-drag-scroll") ?? spans.header
                warnings.append(
                    ConfigWarning(
                        kind: .dragScrollParseError,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "action-drag-scroll needs a trigger with a paired "
                            + "release; \(unpaired) has none",
                        source: span, bindingName: name))
                return nil
            }
        }

        // Multi-action on down. Three sources combine here:
        //   1. action-shell as primary + sibling action-keys (string or
        //      array — chord 0.9.0+). Karabiner-style: shell first, then
        //      one or more synthetic key posts.
        //   2. action-keys ARRAY as primary (chord 0.9.0+). parseAction
        //      already split the first element into `action` and parked
        //      the rest in `parsedAction.extraKeys`.
        //   3. All other primaries (noop / setVariable): no extras.
        let extraDownActions: [Action]
        if case .shell = parsedAction.action,
            let keysVal = row["action-keys"]
        {
            do {
                let parsed = try parseKeysListValue(keysVal)
                extraDownActions = parsed.map { .keys($0.0, $0.1) }
            } catch {
                let span = spans.value("action-keys")
                warnings.append(
                    ConfigWarning(
                        kind: .actionKeysParseError,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): " + "action-keys: \(error)",
                        source: span, bindingName: name))
                return nil
            }
        } else if !parsedAction.extraKeys.isEmpty {
            extraDownActions = parsedAction.extraKeys
        } else {
            extraDownActions = []
        }

        // On-up action: optional. Failure to parse drops the binding —
        // a broken on-up declaration is a user error, not silent
        // ignore (same severity as a broken primary action-keys).
        // chord 0.9.0+: action-hold-var auto-synthesises an on-up
        // (setVariable(name, 0)). If the user ALSO wrote an explicit
        // action-*-on-up, that's a conflict — they're contradicting
        // hold-var's contract.
        let onUpResult: ParsedAction?
        let explicitOnUpKey = firstOnUpActionKey(row: row)
        if let explicitOnUpKey {
            if parsedAction.autoOnUpAction != nil {
                let span = spans.key(explicitOnUpKey)
                warnings.append(
                    ConfigWarning(
                        kind: .missingAction,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "action-hold-var owns the on-up half — remove "
                            + "the explicit action-*-on-up entry",
                        source: span, bindingName: name))
                return nil
            }
            onUpResult = parseAction(
                row: row,
                section: section,
                name: name,
                spans: spans,
                actionAliases: actionAliases,
                suffix: "-on-up",
                required: false,
                allowReservedVarNames: allowReservedVarNames,
                warnings: &warnings)
            if onUpResult == nil { return nil }
        } else if let auto = parsedAction.autoOnUpAction {
            // hold-var synthetic on-up.
            onUpResult = ParsedAction(action: auto)
        } else {
            onUpResult = nil
        }

        // Optional v2 fields. Each parser returns nil for "field
        // absent", or appends a warning + drops the binding when the
        // field is present but malformed.
        guard
            let condition = parseCondition(
                row: row, section: section,
                name: name, spans: spans,
                warnings: &warnings)
        else { return nil }
        guard
            let holdWhile = parseHoldWhile(
                row: row, section: section,
                name: name, spans: spans,
                warnings: &warnings)
        else { return nil }
        guard
            let holdWhileTimeout = parseHoldWhileTimeout(
                row: row, section: section,
                name: name, spans: spans,
                warnings: &warnings)
        else { return nil }
        guard
            let actionKeysDelay = parseActionKeysDelay(
                row: row, section: section,
                name: name, spans: spans,
                warnings: &warnings)
        else { return nil }
        // hold-while and hold-while-timeout are mutually exclusive —
        // they pick different lifecycles for the same variable. The
        // user almost certainly meant one or the other; offer a clear
        // error rather than silently picking.
        if holdWhile.value != nil && holdWhileTimeout.value != nil {
            let span = spans.key("hold-while-timeout")
            warnings.append(
                ConfigWarning(
                    kind: .holdWhileParseError,
                    message:
                        "\(section) '\(name)'\(sourceTag(span)): "
                        + "hold-while and hold-while-timeout are mutually "
                        + "exclusive — pick one",
                    source: span, bindingName: name))
            return nil
        }

        if rejectOpenScope(
            row, section: section, name: name, spans: spans, warnings: &warnings)
        {
            return nil
        }
        // A row the expansions made is decoded like one the user wrote. What is wrong
        // with these keys is in sill's report of the file.
        var keys = RowKeys()
        _ = ChordConfigSchema.Table(fields: ChordConfigSchema.scopeFields).decode(row, into: &keys)
        // Without it the key would repeat when the user asked for something else.
        if row["repeat"] != nil && keys.repeatStrategy == nil { return nil }

        // chord 0.9.0+ passthrough: fire action AND let the original
        // event reach the OS. Restricted to `action-shell` only —
        // posting `action-keys` while the original passes through
        // would deliver two key events (duplicate). On-up doesn't
        // fire either (we never register pendingUps), so reject that
        // combination explicitly. `noop` + passthrough is also
        // nonsense (the whole point of noop is to consume).
        if keys.passthrough {
            let span = spans.key("passthrough")
            if !extraDownActions.isEmpty {
                warnings.append(
                    ConfigWarning(
                        kind: .actionKeysParseError,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "passthrough is incompatible with action-keys "
                            + "(the original event already reaches the OS)",
                        source: span, bindingName: name))
                return nil
            }
            switch parsedAction.action {
            case .keys:
                warnings.append(
                    ConfigWarning(
                        kind: .actionKeysParseError,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "passthrough requires action-shell (or no action) — "
                            + "action-keys would duplicate the keystroke",
                        source: span, bindingName: name))
                return nil
            case .noop:
                warnings.append(
                    ConfigWarning(
                        kind: .missingAction,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "passthrough is incompatible with action-noop "
                            + "(noop = absorb; passthrough = relay)",
                        source: span, bindingName: name))
                return nil
            case .dragScroll:
                warnings.append(
                    ConfigWarning(
                        kind: .dragScrollParseError,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "passthrough is incompatible with action-drag-scroll "
                            + "(the mode ends on the paired release, which "
                            + "passthrough never captures)",
                        source: span, bindingName: name))
                return nil
            case .shell, .setVariable, .toggleVariable:
                break
            }
            if onUpResult != nil {
                warnings.append(
                    ConfigWarning(
                        kind: .missingAction,
                        message:
                            "\(section) '\(name)'\(sourceTag(span)): "
                            + "passthrough cannot carry an action-*-on-up — "
                            + "no paired-up is captured when the event flows through",
                        source: span, bindingName: name))
                return nil
            }
        }

        return Binding(
            name: name, trigger: parsed.trigger,
            modifiers: parsed.modifiers, apps: globs(keys.apps),
            action: parsedAction.action,
            extraDownActions: extraDownActions,
            condition: condition.value,
            onUpAction: onUpResult?.action,
            holdWhile: holdWhile.value,
            holdWhileTimeoutMs: holdWhileTimeout.value,
            passthrough: keys.passthrough,
            repeatStrategy: keys.repeatStrategy ?? .fireEach,
            actionKeysDelayMs: actionKeysDelay.value,
            inputSource: keys.inputSource.isEmpty ? nil : globs(keys.inputSource),
            inputRaw: inputRaw,
            actionRaw: parsedAction.raw,
            aliasName: parsedAction.aliasName,
            sourceSpan: spans.header)
    }

    /// A list that lets everything through is no filter.
    private static func globs(_ patterns: [String]?) -> [String]? {
        patterns == ["*"] ? nil : patterns
    }

    /// A key that limits where a row fires.
    private struct Scope {
        let key: String
        /// What one string in it names.
        let noun: String
        /// The value it takes, in the words of the report.
        let type: String
        /// Whether a string alone stands for a list of one.
        let takesString: Bool
        let whenEmpty: ConfigWarning.Kind
    }

    /// The keys `rejectOpenScope` looks at.
    static let scopeKeys = Set(scopes.map(\.key))

    private static let scopes = [
        Scope(
            key: "apps", noun: "app", type: "an array of strings",
            takesString: false, whenEmpty: .emptyApps),
        Scope(
            key: "input-source", noun: "input source", type: "a string or an array of strings",
            takesString: true, whenEmpty: .emptyInputSource)
    ]

    /// Whether `apps` or `input-source` is there and limits nothing: a value of another
    /// type, or a list without a string in it. Each such key is reported. The caller
    /// drops the row: without the key it would fire everywhere.
    static func rejectOpenScope(
        _ row: [String: Toml.Value], section: String, name: String?, spans: RowSpans,
        warnings: inout [ConfigWarning]
    ) -> Bool {
        var rejected = false
        for scope in scopes {
            guard let value = row[scope.key] else { continue }
            if scope.takesString && value.asString != nil { continue }
            let kind: ConfigWarning.Kind
            let problem: String
            if let list = value.asArray {
                guard list.allSatisfy({ $0.asString == nil }) else { continue }
                kind = scope.whenEmpty
                problem =
                    "'\(scope.key)' names no \(scope.noun), so the row is dropped — "
                    + "leave '\(scope.key)' out to match every \(scope.noun)"
            } else {
                kind = .fieldTypeMismatch
                let fix = value.asString.map {
                    " — write \(scope.key) = \(Toml.encode(.array([.string($0)])))"
                }
                problem =
                    "'\(scope.key)' must be \(scope.type), so the row is dropped" + (fix ?? "")
            }
            let span = spans.value(scope.key)
            warnings.append(
                ConfigWarning(
                    kind: kind,
                    message:
                        "\(section) '\(name ?? "\(section) entry")'\(sourceTag(span)): \(problem)",
                    source: span, bindingName: name))
            rejected = true
        }
        return rejected
    }

    /// The first `action-*-on-up` key present in `row`, or `nil` when
    /// none is. Lets `makeBinding` decide whether to even invoke the
    /// parser (keeps the absent-on-up case zero-cost) AND attribute
    /// the hold-var conflict warning to the offending key.
    private static func firstOnUpActionKey(row: [String: Toml.Value]) -> String? {
        // The forms no action has are listed too, so parseAction can refuse them
        // instead of dropping the field on the floor. A value alone is no action: sill
        // reports it, and the binding keeps its press.
        return ChordConfigSchema.onUpKeys.first {
            row[$0] != nil && $0 != "action-set-value-on-up"
        }
    }
}
