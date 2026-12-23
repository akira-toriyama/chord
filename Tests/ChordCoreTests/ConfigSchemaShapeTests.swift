import Foundation
import Testing
@testable import ChordCore

/// Structural assertions on the emitted config.toml INPUT schema — guards
/// against silent gaps (a missing action key) and enum drift from the parser,
/// beyond the byte-level drift guard.
@Suite struct ConfigSchemaShapeTests {
    private func emitted() throws -> [String: Any] {
        let data = Data(ChordConfigSchema.jsonSchema.utf8)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func bindingItem(_ root: [String: Any]) throws -> [String: Any] {
        let props = try #require(root["properties"] as? [String: Any])
        let bindings = try #require(props["bindings"] as? [String: Any])
        return try #require(bindings["items"] as? [String: Any])
    }

    @Test func topLevelIsStrictWithAllSections() throws {
        let root = try emitted()
        #expect(root["$schema"] as? String == "http://json-schema.org/draft-07/schema#")
        #expect(root["additionalProperties"] as? Bool == false)
        let props = try #require(root["properties"] as? [String: Any])
        #expect(
            Set(props.keys) == [
                "options", "action-aliases", "input-aliases",
                "v-key-aliases", "battery", "bindings", "fallbacks",
                "sequence", "remap"
            ])
    }

    /// Every action-* union member the parser reads must appear in the binding
    /// schema — a missing one is a completion gap.
    @Test func bindingHasEveryActionKey() throws {
        let item = try bindingItem(try emitted())
        let props = try #require(item["properties"] as? [String: Any])
        #expect(item["additionalProperties"] as? Bool == false)
        for key in ChordConfigSchema.actionKeys {
            #expect(props[key] != nil, "binding schema missing action key \(key)")
        }
        // on-up mirror + gate + lifecycle + scope present too.
        for key in [
            "action-shell-on-up", "when-var", "when-vars",
            "hold-while", "hold-while-timeout", "apps", "repeat", "per-app"
        ] {
            #expect(props[key] != nil, "binding schema missing \(key)")
        }
    }

    /// The `repeat` enum is sourced from RepeatStrategy — assert no drift.
    @Test func repeatEnumMatchesModel() throws {
        let item = try bindingItem(try emitted())
        let props = try #require(item["properties"] as? [String: Any])
        let repeatField = try #require(props["repeat"] as? [String: Any])
        #expect(repeatField["enum"] as? [String] == RepeatStrategy.allCases.map(\.rawValue))
    }

    /// action-* is required via an `anyOf` clause (≥1), NOT a `oneOf` — so the
    /// legal action-shell + action-keys pair is never rejected.
    @Test func actionUnionUsesAnyOfNotOneOf() throws {
        let item = try bindingItem(try emitted())
        let allOf = try #require(item["allOf"] as? [[String: Any]])
        let actionKeys = Set(ChordConfigSchema.actionKeys)
        let anyOfClause = allOf.first { clause in
            guard let anyOf = clause["anyOf"] as? [[String: Any]] else { return false }
            let req = anyOf.compactMap { ($0["required"] as? [String])?.first }
            return Set(req) == actionKeys.union(["per-app"])
        }
        #expect(anyOfClause != nil, "action union should be an anyOf(≥1), not oneOf")
    }

    /// #138-B: enum fields carry `x-taplo.docs.enumValues` index-aligned to
    /// `enum` (taplo per-value hover). A length mismatch silently drops the tail
    /// value's doc, so pin it for the `repeat` field.
    @Test func enumDocsAlignWithEnum() throws {
        let item = try bindingItem(try emitted())
        let props = try #require(item["properties"] as? [String: Any])
        let repeatField = try #require(props["repeat"] as? [String: Any])
        let enumVals = try #require(repeatField["enum"] as? [String])
        let xtaplo = try #require(repeatField["x-taplo"] as? [String: Any])
        let docs = try #require(xtaplo["docs"] as? [String: Any])
        let enumDocs = try #require(docs["enumValues"] as? [Any])
        #expect(
            enumDocs.count == enumVals.count,
            "x-taplo.docs.enumValues must be index-aligned to enum (\(enumDocs.count) vs \(enumVals.count))"
        )
    }

    /// Rows carry `x-taplo.initKeys` (the keys the editor fills in) and, where the
    /// parsers know rules the schema cannot say, `x-constraints` (the rules in words).
    @Test func bindingCarriesInitKeysAndConstraints() throws {
        let item = try bindingItem(try emitted())
        let xtaplo = try #require(item["x-taplo"] as? [String: Any])
        #expect(xtaplo["initKeys"] as? [String] == ["input", "action-keys"])
        let constraints = try #require(item["x-constraints"] as? [String])
        #expect(constraints == ChordConfigSchema.runtimeConstraints.map(\.text))
    }

    /// An `-on-up` form that no action has is refused with a reason, so it is known to
    /// the parsers and absent from the schema.
    @Test func refusedKeysAreNotInTheSchema() throws {
        let props = try #require(
            try bindingItem(try emitted())["properties"] as? [String: Any])
        for key in [
            "action-toggle-var-on-up", "action-hold-var-on-up", "action-drag-scroll-on-up"
        ] {
            #expect(ChordConfigSchema.onUpKeys.contains(key))
            #expect(!ChordConfigSchema.perAppOverrides.contains(key))
            #expect(props[key] == nil, "\(key)")
        }
    }

    /// Whatever a per-app entry may hold replaces the same key of the row above it.
    @Test func everyPerAppKeyOverridesTheRow() throws {
        let binding = try #require(
            try bindingItem(try emitted())["properties"] as? [String: Any])
        let perApp = try #require(
            (binding["per-app"] as? [String: Any])?["items"] as? [String: Any])
        let keys = try #require(perApp["properties"] as? [String: Any]).keys
        #expect(Set(ChordConfigSchema.perAppOverrides) == Set(keys).subtracting(["bundle-id"]))
    }
}
