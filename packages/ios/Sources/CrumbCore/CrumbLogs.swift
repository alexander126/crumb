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

        init(_ pattern: String, _ template: String, required: UInt16? = nil) {
            expression = try! NSRegularExpression(pattern: pattern)
            self.template = template
            self.required = required
        }
    }

    // Compiling these costs far more than matching a short value, so each is compiled once, on first
    // use, and shared. NSRegularExpression is immutable and safe to use from several threads.
    static let redactions: [Replacement] = {
        let credentialKeys = #"(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie|password|passwd|secret|(?:access|refresh|id|auth|session)[_-]?token|token|client[_-]?secret|(?:x[_-]?)?api[_-]?key)"#
        let headerKeys = #"(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie)"#
        let credentialPrefix = #"(?i)(?<![A-Za-z0-9_-])((["']?)"#
            + credentialKeys + #"\2\s*+[:=]\s*+)"#
        let headerPrefix = #"(?i)(?<![A-Za-z0-9_-])((["']?)"#
            + headerKeys + #"\2\s*+[:=]\s*+)"#
        return [
            // Preserve quoted keys and safe siblings while consuming escaped or truncated values.
            Replacement(
                credentialPrefix + #""(?:\\[^\r\n]|[^"\\\r\n])*+(?:"|\\?(?=[\r\n]|$))"#,
                "$1\"[REDACTED]\""
            ),
            Replacement(
                credentialPrefix + #"'(?:\\[^\r\n]|[^'\\\r\n])*+(?:'|\\?(?=[\r\n]|$))"#,
                "$1'[REDACTED]'"
            ),
            // Unexpected containers fail closed, including multiline values, rather than leaking a suffix.
            Replacement(credentialPrefix + #"(?!\[REDACTED\](?=[\s,;}\]]|$))[\[{][\s\S]*"#, "$1[REDACTED]"),
            // Entire header values may contain spaces, commas, cookies, and folded continuations.
            // Skip existing markers so another pass cannot consume the following safe log context.
            Replacement(
                headerPrefix + #"(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*"#,
                "$1[REDACTED]"
            ),
            Replacement(credentialPrefix + #"(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\s,;}\]]+"#, "$1[REDACTED]"),
            Replacement(#"(?i)(https?://)[^/\s:@]+:[^/@\s]+@"#, "$1[REDACTED]@"),
            Replacement(#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer [REDACTED]"),
            // Matches `\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b`, but tries each run of address characters once,
            // from its start or from the previous address, instead of again from every word boundary inside it.
            // The group keeps any punctuation before that boundary. Avoid `++` and `{2,}` here: they use matcher
            // stack for every character, and past its limit NSRegularExpression silently leaves the rest unredacted.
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
        return replacement.expression.stringByReplacingMatches(
            in: value,
            range: NSRange(location: 0, length: value.utf16.count),
            withTemplate: replacement.template
        )
    }
}
