import Foundation
import SwiftUI

struct TextReplacement: Codable, Identifiable, Hashable {
    var id = UUID()
    var original = ""
    var replacement = ""
}

/// User-defined cleanup rules applied to every newly decoded segment. The
/// store is intentionally tiny and lives in UserDefaults so it can be used
/// by recording, file transcription, and watch-folder jobs alike.
@MainActor
final class ReplacementStore: ObservableObject {
    @Published var rules: [TextReplacement] {
        didSet {
            compiledRulesCache = nil
            save()
        }
    }
    @Published var caseSensitive: Bool {
        didSet {
            compiledRulesCache = nil
            UserDefaults.standard.set(caseSensitive, forKey: "replacementCaseSensitive")
        }
    }
    @Published var wholeWords: Bool {
        didSet {
            compiledRulesCache = nil
            UserDefaults.standard.set(wholeWords, forKey: "replacementWholeWords")
        }
    }
    @Published var removeFillerWords: Bool {
        didSet { UserDefaults.standard.set(removeFillerWords, forKey: "removeFillerWords") }
    }

    private struct CompiledRule {
        let regex: NSRegularExpression
        let template: String
    }

    private var compiledRulesCache: [CompiledRule]?

    private static let fillerRegex = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}_])(?:um+|uh+|erm+)(?![\p{L}\p{N}_])(?:\s*,)?\s*"#
    )
    private static let punctuationSpacingRegex = try! NSRegularExpression(pattern: #"\s+([,.;:!?])"#)
    private static let multiSpaceRegex = try! NSRegularExpression(pattern: #" {2,}"#)

    nonisolated private static let rulesKey = "textReplacementRules"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.rulesKey),
           let saved = try? JSONDecoder().decode([TextReplacement].self, from: data) {
            rules = saved
        } else {
            rules = []
        }
        caseSensitive = UserDefaults.standard.bool(forKey: "replacementCaseSensitive")
        wholeWords = UserDefaults.standard.object(forKey: "replacementWholeWords") == nil
            ? true : UserDefaults.standard.bool(forKey: "replacementWholeWords")
        removeFillerWords = UserDefaults.standard.bool(forKey: "removeFillerWords")
    }

    func addRule() {
        rules.append(TextReplacement())
    }

    /// Adds a finished correction once. Empty and duplicate rules do not
    /// belong in the cleanup pass or the recognition vocabulary.
    @discardableResult
    func addRule(original: String, replacement: String) -> Bool {
        let original = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, !replacement.isEmpty,
              !rules.contains(where: {
                  $0.original.trimmingCharacters(in: .whitespacesAndNewlines)
                      .caseInsensitiveCompare(original) == .orderedSame
                      && $0.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                      .caseInsensitiveCompare(replacement) == .orderedSame
              }) else { return false }
        rules.append(TextReplacement(original: original, replacement: replacement))
        return true
    }

    /// Terms that should bias recognition toward a correction the user has
    /// already taught Scribe. This reads persisted rules for transcribers
    /// that do not share the SwiftUI store instance, such as headless jobs.
    nonisolated static func vocabularyTerms() -> [String] {
        let saved = (UserDefaults.standard.data(forKey: rulesKey))
            .flatMap { try? JSONDecoder().decode([TextReplacement].self, from: $0) } ?? []
        var seen = Set<String>()
        return saved.compactMap { rule in
            let term = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }.prefix(50).map { $0 }
    }

    func apply(to text: String) -> String {
        apply(text, compiledRules: compiledRules())
    }

    func apply(to segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let activeRules = compiledRules()
        return segments.map { segment in
            var edited = segment
            edited.text = apply(segment.text, compiledRules: activeRules)
            if edited.text != segment.text, edited.words != nil,
               TranscriptTiming.wordRanges(in: edited) == nil {
                edited.words = nil
            }
            return edited
        }
    }

    private func compiledRules() -> [CompiledRule] {
        if let cached = compiledRulesCache { return cached }
        let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        let compiled = rules.compactMap { rule -> CompiledRule? in
            let original = rule.original.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !original.isEmpty else { return nil }
            let escaped = NSRegularExpression.escapedPattern(for: original)
            let boundary = wholeWords ? #"(?<![\p{L}\p{N}_])"# + escaped + #"(?![\p{L}\p{N}_])"# : escaped
            guard let regex = try? NSRegularExpression(pattern: boundary, options: options) else { return nil }
            return CompiledRule(
                regex: regex,
                template: NSRegularExpression.escapedTemplate(for: rule.replacement)
            )
        }
        compiledRulesCache = compiled
        return compiled
    }

    private func apply(_ text: String, compiledRules: [CompiledRule]) -> String {
        var output = text
        if removeFillerWords {
            output = Self.replacing(output, regex: Self.fillerRegex, template: "")
        }
        for rule in compiledRules {
            output = Self.replacing(output, regex: rule.regex, template: rule.template)
        }
        output = Self.replacing(output, regex: Self.punctuationSpacingRegex, template: "$1")
        output = Self.replacing(output, regex: Self.multiSpaceRegex, template: " ")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacing(_ text: String, regex: NSRegularExpression, template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: Self.rulesKey)
        }
    }
}
