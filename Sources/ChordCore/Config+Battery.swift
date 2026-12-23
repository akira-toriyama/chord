// Config+Battery.swift — the `[battery]` table (chord 3.1.0+).
// Members of `enum Config`.

import Foundation
import Toml

extension Config {
    /// The battery watch, or `nil` when there is none to run. sill has checked the two
    /// keys; what is left is the command: its `@name` resolves the way a binding's
    /// does, and an empty one would announce nothing.
    static func battery(
        _ keys: ConfigRoot.BatteryKeys, span: Toml.SourceSpan?,
        actionAliases: [String: String],
        warnings: inout [ConfigWarning]
    ) -> ChordConfig.Battery? {
        guard let threshold = keys.threshold, let raw = keys.actionShell else { return nil }
        func warn(_ kind: ConfigWarning.Kind, _ text: String) {
            warnings.append(
                ConfigWarning(
                    kind: kind,
                    message:
                        "[battery] 'action-shell'\(sourceTag(span)): \(text) — "
                        + "battery watch disabled",
                    source: span))
        }
        switch resolveAlias(raw, actionAliases: actionAliases) {
        case .body(let body, _):
            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ChordConfig.Battery(threshold: threshold, actionShell: body)
            }
            warn(.batteryInvalid, "empty command")
        case .undefined(let aliasName):
            warn(.undefinedActionAlias, "references undefined alias '@\(aliasName)'")
        case .callError(let aliasName, let message):
            warn(.actionAliasCallError, "@\(aliasName) call error: \(message)")
        }
        return nil
    }
}
