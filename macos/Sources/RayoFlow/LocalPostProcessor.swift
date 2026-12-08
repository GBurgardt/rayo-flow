import Foundation

final class LocalPostProcessor {
    static let shared = LocalPostProcessor()

    private struct Rule {
        let regex: NSRegularExpression
        let replacement: String
    }

    private let snippetLock = NSLock()
    private var snippetRules: [Rule] = []
    private var lastDictionaryModDate: Date? = nil

    private var builtinRules: [Rule] = []
    private var hallucinationRegexes: [NSRegularExpression] = []

    // Pre-compiled hot-path regexes (zero NSRegularExpression compilation during dictation)
    private let sentenceSplitRx: NSRegularExpression?
    private let trailingWordRepeatRx: NSRegularExpression?
    private let leadingFillerRx: NSRegularExpression?
    private let stutterDupRx: NSRegularExpression?
    private let spaceBeforePunctRx: NSRegularExpression?
    private let multiSpaceRx: NSRegularExpression?
    private let normalizeWordRx: NSRegularExpression?

    private init() {
        sentenceSplitRx = Self.makeRegex("[^.!?¿¡]+[.!?]*", caseInsensitive: false)
        trailingWordRepeatRx = Self.makeRegex("(?:\\s+([\\p{L}0-9áéíóúüñ]+[.!?]?))(?:\\s+\\1[.!?]?){2,}$", caseInsensitive: true)
        leadingFillerRx = Self.makeRegex("(^|[.!?]\\s+)(?:e+h+|m+m+|a+h+|u+m+|u+h+)[,.\\s]+", caseInsensitive: true)
        stutterDupRx = Self.makeRegex("\\b(the|a|an|to|of|in|on|for|and|or|el|la|los|las|un|una|de|en|que|con|por|para|pero|y|o|me|te|se|le|nos|su)\\s+\\1\\b", caseInsensitive: true)
        spaceBeforePunctRx = Self.makeRegex("\\s+([,.;:!?])", caseInsensitive: false)
        multiSpaceRx = Self.makeRegex("\\s{2,}", caseInsensitive: false)
        normalizeWordRx = Self.makeRegex("[^\\p{L}0-9]+", caseInsensitive: false)

        buildBuiltinRules()
        reloadDictionaryIfNeeded(force: true)
    }

    private static func makeRegex(_ pattern: String, caseInsensitive: Bool = true) -> NSRegularExpression? {
        let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        return try? NSRegularExpression(pattern: pattern, options: opts)
    }

    /// Raw 4-word continuation prompt ONLY for forced mid-phrase valley splits ("" on clean silence splits or sentence endings).
    func rawContinuationPrompt(previousChunkText: String?, wasForcedMidPhraseSplit: Bool) -> String {
        guard wasForcedMidPhraseSplit,
              let prev = previousChunkText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prev.isEmpty else {
            return ""
        }
        if let last = prev.last, ".!?…".contains(last) {
            return ""
        }
        let words = prev.split(whereSeparator: \.isWhitespace)
        return words.suffix(4).joined(separator: " ")
    }

    private func buildBuiltinRules() {
        let halls = [
            "^subt[ií]tulos\\s+(realizados|creados|hechos)\\s+por\\b.*$",
            "^amara\\.org\\b.*$",
            "^gracias\\s+por\\s+(ver|escuchar|mirar)(\\s+el\\s+v[ií]deo)?[.!]*$",
            "^suscr[ií]bete\\b.*$",
            "^thank\\s+you\\s+for\\s+watching[.!]*$",
            "^thanks\\s+for\\s+watching[.!]*$",
            "^\\[(?:m[uú]sica|music|silencio|silence|aplausos|applause|risas|laughter|blank_audio)\\]$",
            "^\\((?:m[uú]sica|music|silencio|silence|aplausos|applause)\\)$",
            "^[.\\s,…!?-]+$"
        ]
        hallucinationRegexes = halls.compactMap { Self.makeRegex($0) }

        let fixes: [(String, String, Bool)] = [
            ("\\bcloud\\s+code\\b", "Claude Code", true),
            ("\\bcloudecode\\b", "Claude Code", true),
            ("\\bchatgpt\\b", "ChatGPT", true),
            ("\\bopenai\\b", "OpenAI", true),
            ("\\bpostgresql\\b", "PostgreSQL", true),
            ("\\btypescript\\b", "TypeScript", true),
            ("\\bjavascript\\b", "JavaScript", true),
            ("\\btiktok\\b", "TikTok", true),
            ("\\bwhatsapp\\b", "WhatsApp", true),
            ("\\byoutube\\b", "YouTube", true),
            ("\\bgithub\\b", "GitHub", true),
            ("\\bmacos\\b", "macOS", true),
            ("\\biphone\\b", "iPhone", true),
            ("\\bipad\\b", "iPad", true),
            ("\\bmacbook\\b", "MacBook", true),
            ("\\bwhisper\\s+flow\\b", "Wispr Flow", true),
            ("\\bwisper\\s+flow\\b", "Wispr Flow", true),
            ("\\bwhisperflow\\b", "Wispr Flow", true)
        ]
        builtinRules = fixes.compactMap { pat, rep, ci in
            guard let rx = Self.makeRegex(pat, caseInsensitive: ci) else { return nil }
            return Rule(regex: rx, replacement: rep)
        }
    }

    /// Ensures ~/Library/Application Support/RayoFlow/dictionary.json exists with an empty template.
    func ensureDictionaryFileExists() -> URL {
        let url = AppSettings.dictionaryURL
        if !FileManager.default.fileExists(atPath: url.path) {
            let template = "{\n  \"replacements\": []\n}\n"
            try? template.write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    func reloadDictionaryIfNeeded(force: Bool = false) {
        let url = AppSettings.dictionaryURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modDate = attrs?[.modificationDate] as? Date

        snippetLock.lock()
        if !force && modDate == lastDictionaryModDate {
            snippetLock.unlock()
            return
        }
        snippetLock.unlock()

        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let repls = obj["replacements"] as? [[String: Any]] else {
            snippetLock.lock()
            snippetRules = []
            lastDictionaryModDate = modDate
            snippetLock.unlock()
            return
        }

        var loaded: [Rule] = []
        for item in repls {
            guard let key = item["key"] as? String,
                  let val = item["value"] as? String,
                  !key.isEmpty, !val.isEmpty,
                  key.count >= 2 else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: key)
            let safeTemplate = NSRegularExpression.escapedTemplate(for: val)
            if let rx = Self.makeRegex("\\b\(escaped)\\b", caseInsensitive: true) {
                loaded.append(Rule(regex: rx, replacement: safeTemplate))
            }
        }

        snippetLock.lock()
        snippetRules = loaded
        lastDictionaryModDate = modDate
        snippetLock.unlock()
    }

    private func currentSnippets() -> [Rule] {
        reloadDictionaryIfNeeded(force: false)
        snippetLock.lock()
        defer { snippetLock.unlock() }
        return snippetRules
    }

    private func apply(_ rx: NSRegularExpression?, replacement: String, to text: String) -> String {
        guard let rx else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return rx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }

    private func normalizeSentence(_ s: String) -> String {
        let lowered = s.lowercased()
        let cleaned = apply(normalizeWordRx, replacement: " ", to: lowered)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stripRepetitionLoops(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        if let rx = sentenceSplitRx {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = rx.matches(in: text, options: [], range: range)
            if matches.count >= 2 {
                var kept: [String] = []
                var prevNorm = ""
                for m in matches {
                    guard let r = Range(m.range, in: text) else { continue }
                    let piece = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let norm = normalizeSentence(piece)
                    if norm.isEmpty { continue }
                    let isDup = (norm == prevNorm && norm.count >= 4) ||
                                (norm.count >= 8 && prevNorm.hasSuffix(norm)) ||
                                (prevNorm.count >= 8 && norm.hasSuffix(prevNorm))
                    if isDup {
                        if norm.count > prevNorm.count && !kept.isEmpty {
                            kept[kept.count - 1] = piece
                            prevNorm = norm
                        }
                        continue
                    }
                    kept.append(piece)
                    prevNorm = norm
                }
                if !kept.isEmpty {
                    text = kept.joined(separator: " ")
                }
            }
        }

        if let rx = trailingWordRepeatRx {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = rx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " $1")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func process(_ rawText: String, mode: String = "smart") -> String {
        var text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        for rx in hallucinationRegexes {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if rx.firstMatch(in: text, options: [], range: range) != nil {
                return ""
            }
        }

        text = stripRepetitionLoops(text)
        guard !text.isEmpty else { return "" }

        for rule in currentSnippets() {
            text = apply(rule.regex, replacement: rule.replacement, to: text)
        }
        if mode == "raw" {
            return text
        }

        text = apply(leadingFillerRx, replacement: "$1", to: text)
        text = apply(stutterDupRx, replacement: "$1", to: text)

        for rule in builtinRules {
            text = apply(rule.regex, replacement: rule.replacement, to: text)
        }

        text = apply(spaceBeforePunctRx, replacement: "$1", to: text)
        text = apply(multiSpaceRx, replacement: " ", to: text)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let first = text.first, first.isLowercase,
           !text.hasPrefix("http"), !text.hasPrefix("/"), !text.hasPrefix("--"),
           !(text.split(separator: " ").first?.contains("@") ?? false) {
            text = first.uppercased() + text.dropFirst()
        }
        return text
    }
}
