import Foundation

public enum CrumbLogLevel: String, Equatable, Sendable {
    case debug
    case info
    case notice
    case warning
    case error
    case fault
}

public struct CrumbLogEntry: Equatable, Sendable {
    public let timestamp: Date
    public let level: CrumbLogLevel
    public let source: String
    public let category: String
    public let message: String

    public init(
        timestamp: Date,
        level: CrumbLogLevel,
        source: String = "application",
        category: String,
        message: String
    ) {
        self.timestamp = timestamp
        self.level = level
        self.source = source
        self.category = category
        self.message = message
    }
}

/// Supplies already-buffered application logs when a report is explicitly opened.
/// Implementations must be thread-safe and return promptly from an in-memory snapshot.
public protocol CrumbLogProvider: AnyObject, Sendable {
    func recentLogs() throws -> [CrumbLogEntry]
}

public struct CrumbLogOptions: Equatable, Sendable {
    public let enabled: Bool
    public let lookback: TimeInterval
    public let maximumEntries: Int
    public let maximumBytes: Int
    public let provider: (any CrumbLogProvider)?

    public init(
        enabled: Bool = true,
        lookback: TimeInterval = 60,
        maximumEntries: Int = 200,
        maximumBytes: Int = 65_536,
        provider: (any CrumbLogProvider)? = nil
    ) {
        self.enabled = enabled
        self.lookback = lookback
        self.maximumEntries = maximumEntries
        self.maximumBytes = maximumBytes
        self.provider = provider
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        let sameProvider: Bool
        switch (lhs.provider, rhs.provider) {
        case (nil, nil):
            sameProvider = true
        case let (lhsProvider?, rhsProvider?):
            sameProvider = lhsProvider === rhsProvider
        default:
            sameProvider = false
        }

        return lhs.enabled == rhs.enabled
            && lhs.lookback == rhs.lookback
            && lhs.maximumEntries == rhs.maximumEntries
            && lhs.maximumBytes == rhs.maximumBytes
            && sameProvider
    }
}

public enum CrumbLogCaptureStatus: String, Equatable, Sendable {
    case captured
    case empty
    case unavailable
    case disabled
    case disabledByPolicy = "disabled_by_policy"
}

public struct CrumbLogDiagnostic: Equatable, Sendable {
    public let status: CrumbLogCaptureStatus
    public let sources: [String]
    public let entries: [CrumbLogEntry]
    public let truncated: Bool
    public let droppedEntryCount: Int
    public let failures: [String]

    public init(
        status: CrumbLogCaptureStatus,
        sources: [String],
        entries: [CrumbLogEntry],
        truncated: Bool,
        droppedEntryCount: Int,
        failures: [String]
    ) {
        self.status = status
        self.sources = sources
        self.entries = entries
        self.truncated = truncated
        self.droppedEntryCount = droppedEntryCount
        self.failures = failures
    }
}

package enum CrumbLogSanitizer {
    struct Replacement: Sendable {
        let expression: NSRegularExpression
        let template: String
        /// A UTF-16 code unit every match contains, so text without it can skip the expression.
        let required: UInt16?
        /// Set when the expression only finds where a value starts, and code finds where it ends.
        let value: ScannedValue?

        init(_ pattern: String, _ template: String, required: UInt16? = nil, value: ScannedValue? = nil) {
            expression = try! NSRegularExpression(pattern: pattern)
            self.template = template
            self.required = required
            self.value = value
        }
    }

    /// A value that an expression could only consume by repeating a group. See `redactions`.
    enum ScannedValue: Sendable {
        /// Up to the closing quote, the end of the line, or the end of the text. A backslash escapes one character.
        case quoted(UInt16)
        /// Up to the end of the line, and of every following line that starts with a space or a tab.
        case foldedLines

        func end(in text: [UInt16], from start: Int) -> Int {
            switch self {
            case let .quoted(quote):
                var index = start + 1
                while index < text.count, !Self.isLineBreak(text[index]) {
                    if text[index] == quote { return index + 1 }
                    let escapes = text[index] == 0x5C && index + 1 < text.count && !Self.isLineBreak(text[index + 1])
                    index += escapes ? 2 : 1
                }
                return index
            case .foldedLines:
                var index = start
                while true {
                    while index < text.count, !Self.isLineBreak(text[index]) { index += 1 }
                    var next = index
                    if next < text.count, text[next] == 0x0D { next += 1 }
                    guard next + 1 < text.count, text[next] == 0x0A,
                          text[next + 1] == 0x20 || text[next + 1] == 0x09 else { return index }
                    index = next + 2
                }
            }
        }

        private static func isLineBreak(_ unit: UInt16) -> Bool { unit == 0x0A || unit == 0x0D }
    }

    // Compiling these costs far more than matching a short value, so each is compiled once, on first
    // use, and shared. NSRegularExpression is immutable and safe to use from several threads.
    //
    // Without an upper limit, repeat only a single bracketed class, with `*`, `+` or `*?`. Then the matcher needs the
    // same small amount of stack for any text; a repeated group, a bare `\s`, `++`, `*+` and `{2,}` need more as it
    // grows. `(?>[\s]*)` is the form to use for `\s*+`. A value that needs a repeated group is a `ScannedValue`: its
    // expression looks ahead for the key and consumes only `keyInitial`, so that it reports every place where such a
    // value could start.
    static let redactions: [Replacement] = {
        let credentialKeys = #"(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie|password|passwd|secret|(?:access|refresh|id|auth|session)[_-]?token|token|client[_-]?secret|(?:x[_-]?)?api[_-]?key)"#
        let headerKeys = #"(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie)"#
        let keyStart = #"(?i)(?<![A-Za-z0-9_-])"#
        // Every first character of a key. It also lets the matcher skip the positions where no key can start.
        let keyInitial = #"["'aciprstx]"#
        let credentialStart = #"((["']?)"# + credentialKeys + #"\2(?>[\s]*)[:=](?>[\s]*))"#
        let headerStart = #"((["']?)"# + headerKeys + #"\2(?>[\s]*)[:=](?>[\s]*))"#
        let credentialPrefix = keyStart + credentialStart
        return [
            // Preserve quoted keys and safe siblings while consuming escaped or truncated values.
            Replacement(
                keyStart + "(?=" + credentialStart + #"")"# + keyInitial,
                "$1\"[REDACTED]\"",
                value: .quoted(0x22)
            ),
            Replacement(
                keyStart + "(?=" + credentialStart + "')" + keyInitial,
                "$1'[REDACTED]'",
                value: .quoted(0x27)
            ),
            // Unexpected containers fail closed, including multiline values, rather than leaking a suffix.
            Replacement(credentialPrefix + #"(?!\[REDACTED\](?=[\s,;}\]]|$))[\[{][\s\S]*"#, "$1[REDACTED]"),
            // Entire header values may contain spaces, commas, cookies, and folded continuations.
            // Skip existing markers so another pass cannot consume the following safe log context.
            Replacement(
                keyStart + "(?=" + headerStart + #"(?!["']|\[REDACTED\](?=[\s,;}\]]|$)))"# + keyInitial,
                "$1[REDACTED]",
                value: .foldedLines
            ),
            Replacement(credentialPrefix + #"(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\s,;}\]]+"#, "$1[REDACTED]"),
            Replacement(#"(?i)(https?://)[^/\s:@]+:[^/@\s]+@"#, "$1[REDACTED]@"),
            Replacement(#"(?i)\bBearer[\s]+[A-Za-z0-9._~+/=-]+"#, "Bearer [REDACTED]"),
            // Matches `\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b`, but tries each run of address characters once,
            // from its start or from the previous address, instead of again from every word boundary inside it.
            // The group keeps any punctuation before that boundary.
            Replacement(
                #"(?i)(?:\G|(?<![A-Z0-9._%+-]))((?>[A-Z0-9._%+-]*?\b))[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z][A-Z]+\b"#,
                "$1[REDACTED_EMAIL]",
                required: 0x40 // "@"
            ),
            Replacement(#"\b(?:\d[ -]*?){13,19}\b"#, "[REDACTED_NUMBER]"),
            Replacement(#"([?&][A-Za-z0-9._~-]+)=([^&#\s]*)"#, "$1=[REDACTED]")
        ]
    }()
    static let controlCharacters = Replacement(#"[\u0000-\u001F\u007F]"#, " ")
    static let controlCharactersExceptNewlines = Replacement(#"[\u0000-\u0008\u000B-\u001F\u007F]"#, " ")

    package static func sanitize(_ value: String) -> String {
        sanitize(value, preserveNewlines: false)
    }

    package static func sanitize(_ value: String, preserveNewlines: Bool) -> String {
        var sanitized = value
        for redaction in redactions {
            sanitized = replace(redaction, in: sanitized)
        }
        return replace(preserveNewlines ? controlCharactersExceptNewlines : controlCharacters, in: sanitized)
    }

    private static func replace(_ replacement: Replacement, in value: String) -> String {
        // Compares code units, as the expression does: a `Character` search would miss a combined "@".
        if let required = replacement.required, !value.utf16.contains(required) { return value }
        let range = NSRange(location: 0, length: value.utf16.count)
        if let scanned = replacement.value {
            return replace(scanned, startingAt: replacement.expression.matches(in: value, range: range),
                           with: replacement, in: value)
        }
        return replacement.expression.stringByReplacingMatches(
            in: value,
            range: range,
            withTemplate: replacement.template
        )
    }

    private static func replace(
        _ scanned: ScannedValue,
        startingAt matches: [NSTextCheckingResult],
        with replacement: Replacement,
        in value: String
    ) -> String {
        guard !matches.isEmpty else { return value }
        let text = value as NSString
        var units = [UInt16](repeating: 0, count: text.length)
        text.getCharacters(&units, range: NSRange(location: 0, length: text.length))
        let result = NSMutableString()
        var copied = 0
        // Ignores a key inside a value that is already redacted.
        for match in matches where match.range.location >= copied {
            let prefix = match.range(at: 1)
            result.append(text.substring(with: NSRange(location: copied, length: match.range.location - copied)))
            result.append(replacement.expression.replacementString(
                for: match, in: value, offset: 0, template: replacement.template
            ))
            copied = scanned.end(in: units, from: NSMaxRange(prefix))
        }
        result.append(text.substring(from: copied))
        return result as String
    }
}
