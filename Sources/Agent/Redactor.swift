import Foundation

/// Masks secrets in text before it reaches any model: API keys, bearer tokens, JWTs, AWS keys,
/// private keys and card numbers (Luhn-checked). Applied to the window-as-text snapshot and to
/// every tool result. Frames of video can't be masked this way; see docs/threat-model.md.
enum Redactor {
    private struct Rule {
        let regex: NSRegularExpression
        let replacement: String
    }

    private static func rule(_ pattern: String, _ replacement: String, _ options: NSRegularExpression.Options = []) -> Rule {
        // The patterns are constants; a typo would show up in the tests at once.
        Rule(regex: try! NSRegularExpression(pattern: pattern, options: options), replacement: replacement)
    }

    private static let rules: [Rule] = [
        rule(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#, "[REDACTED_PRIVATE_KEY]"),
        rule(#"\bsk-ant-[A-Za-z0-9_\-]{20,}"#, "[REDACTED_API_KEY]"),
        rule(#"\bsk-(?:proj-)?[A-Za-z0-9_\-]{20,}"#, "[REDACTED_API_KEY]"),
        rule(#"\bAIza[0-9A-Za-z_\-]{35}\b"#, "[REDACTED_API_KEY]"),
        rule(#"\bgh[pousr]_[A-Za-z0-9]{30,}\b"#, "[REDACTED_API_KEY]"),
        rule(#"\bgithub_pat_[A-Za-z0-9_]{30,}\b"#, "[REDACTED_API_KEY]"),
        rule(#"\bxox[abprs]-[A-Za-z0-9\-]{10,}\b"#, "[REDACTED_API_KEY]"),
        rule(#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, "[REDACTED_AWS_KEY]"),
        rule(#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, "[REDACTED_TOKEN]"),
        rule(#"(?i)\bbearer\s+[A-Za-z0-9._~+/=\-]{16,}"#, "Bearer [REDACTED_TOKEN]"),
        rule(#"(?i)\b(api[_-]?key|secret|token|password|passwd)(\s*[:=]\s*)["']?[^\s"']{8,}"#, "$1$2[REDACTED_SECRET]"),
    ]

    private static let cardCandidate = try! NSRegularExpression(pattern: #"\b(?:\d[ \-]?){12,18}\d\b"#)

    static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        for r in rules {
            out = r.regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: r.replacement)
        }
        // Card numbers: only digit runs that pass the Luhn check, so order numbers and dates survive.
        let matches = cardCandidate.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed()
        for m in matches {
            guard let range = Range(m.range, in: out) else { continue }
            let digits = out[range].filter(\.isNumber)
            if (13...19).contains(digits.count), luhn(String(digits)) {
                out.replaceSubrange(range, with: "[REDACTED_CARD]")
            }
        }
        return out
    }

    /// Redacts every string inside a JSON-like value.
    static func redact(json value: Any) -> Any {
        switch value {
        case let s as String: return redact(s)
        case let d as [String: Any]: return d.mapValues { redact(json: $0) }
        case let a as [Any]: return a.map { redact(json: $0) }
        default: return value
        }
    }

    private static func luhn(_ digits: String) -> Bool {
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            guard var d = ch.wholeNumberValue else { return false }
            if i % 2 == 1 { d *= 2; if d > 9 { d -= 9 } }
            sum += d
        }
        return sum % 10 == 0
    }
}
