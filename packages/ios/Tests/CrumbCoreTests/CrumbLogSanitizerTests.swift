import Foundation
import Testing
@testable import CrumbCore

struct CrumbLogSanitizerTests {
    @Test
    func redactsNestedReactNativeMetadataWithoutLosingSafeFields() {
        let raw = #"Checkout failed metadata={"credentials":{"password":"synthetic-password","api_key":"synthetic-api-key"},"screen":"checkout"}"#
        let expected = #"Checkout failed metadata={"credentials":{"password":"[REDACTED]","api_key":"[REDACTED]"},"screen":"checkout"}"#

        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
        #expect(CrumbLogSanitizer.sanitize(expected) == expected)
    }

    @Test(arguments: [
        #"{"token":{"value":"synthetic-container"},"safe":true}"#,
        "{\"Cookie\":[\n\"synthetic-session\",\n\"synthetic-refresh\"\n],\"safe\":true}"
    ])
    func failsClosedForComplexCredentialValues(raw: String) {
        let sanitized = CrumbLogSanitizer.sanitize(raw)

        #expect(!sanitized.contains("synthetic"))
        #expect(sanitized.contains("[REDACTED]"))
        #expect(CrumbLogSanitizer.sanitize(sanitized) == sanitized)
    }

    @Test(arguments: [
        "access_token", "access-token", "accessToken", "refresh_token", "refresh-token", "refreshToken",
        "id_token", "id-token", "idToken", "authToken", "sessionToken", "client_secret", "client-secret",
        "clientSecret", "api_key", "api-key", "apiKey", "X-API-Key"
    ])
    func redactsCommonCredentialKeySpellings(key: String) {
        let raw = #"{"\#(key)":"synthetic-credential","safe":"retained"}"#
        let expected = #"{"\#(key)":"[REDACTED]","safe":"retained"}"#

        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
        #expect(CrumbLogSanitizer.sanitize(expected) == expected)
    }

    @Test(arguments: [
        (#"{"password":"synthetic-\"suffix","safe":true}"#, #"{"password":"[REDACTED]","safe":true}"#),
        (#"{"client_secret":"synthetic-\\path","safe":true}"#, #"{"client_secret":"[REDACTED]","safe":true}"#),
        (#"{'password':'synthetic-\'suffix','safe':true}"#, #"{'password':'[REDACTED]','safe':true}"#),
        (#"{"password":"synthetic-unclosed"#, #"{"password":"[REDACTED]""#),
        (#"{"password":"synthetic-trailing\"#, #"{"password":"[REDACTED]""#),
        (#"{'password':'synthetic-unclosed"#, #"{'password':'[REDACTED]'"#),
        (#"{"Authorization":"Basic synthetic-encoded","safe":true}"#, #"{"Authorization":"[REDACTED]","safe":true}"#),
        (#"{"Cookie":"session=synthetic-session; refresh=synthetic-refresh","safe":true}"#, #"{"Cookie":"[REDACTED]","safe":true}"#)
    ])
    func redactsWholeQuotedValuesIncludingEscapesAndTruncation(raw: String, expected: String) {
        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
    }

    @Test
    func redactsWholeAuthorizationAndCookieHeadersIncludingFoldedLines() {
        let raw = "Authorization: Basic c3ludGhldGljOnZhbHVl\r\n"
            + "Proxy-Authorization: Digest username=\"synthetic-user\", response=\"synthetic-response\"\r\n"
            + "Cookie: session=synthetic-session; refresh=synthetic-refresh\r\n"
            + "\tcontinued=synthetic-continuation\r\n"
            + "Set-Cookie: session=synthetic-session; Expires=Wed, 01 Jan 2030 00:00:00 GMT; HttpOnly\r\n"
            + "status=503 screen=checkout"
        let expected = "Authorization: [REDACTED]  Proxy-Authorization: [REDACTED]  "
            + "Cookie: [REDACTED]  Set-Cookie: [REDACTED]  status=503 screen=checkout"

        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
        #expect(CrumbLogSanitizer.sanitize(expected) == expected)
    }

    @Test
    func leavesSafeContextAndSimilarKeyNamesUnchanged() {
        let raw = #"{"tokenCount":2,"passwordHint":"retained","secretary":"retained","screen":"checkout"} status=503 retry_count=2"#

        #expect(CrumbLogSanitizer.sanitize(raw) == raw)
        #expect(CrumbLogSanitizer.sanitize("password=synthetic-password status=503")
            == "password=[REDACTED] status=503")
    }

    @Test(arguments: [
        #"{"password":"synthetic-password","apiKey":"synthetic-api-key","safe":true}"#,
        "Authorization: Basic c3ludGhldGljOnZhbHVl\nCookie: session=synthetic; refresh=synthetic-refresh",
        "email=user@example.invalid password=synthetic-password https://synthetic-user:synthetic-password@example.invalid?a=synthetic-query&b=synthetic-query 4111 1111 1111 1111\nforged-line",
        #"{"password":"synthetic-trailing\"#
    ])
    func redactionIsIdempotent(raw: String) {
        let once = CrumbLogSanitizer.sanitize(raw)

        #expect(CrumbLogSanitizer.sanitize(once) == once)
    }

    @Test(arguments: [
        ("token=[REDACTED]synthetic-tail", "token=[REDACTED]"),
        ("password=[REDACTED]{nested:synthetic-tail}", "password=[REDACTED]")
    ])
    func redactsCredentialSuffixesAfterAnExistingMarker(raw: String, expected: String) {
        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
    }

    @Test(arguments: [
        "token=[REDACTED] status=503",
        #"{"token":[REDACTED],"safe":true}"#,
        "password=[REDACTED]; safe=retained",
        #"{"Cookie":[REDACTED]}"#,
        #"[token=[REDACTED]]"#,
        "Authorization: [REDACTED]",
        "Set-Cookie: [REDACTED] safe=retained"
    ])
    func preservesOnlyStandaloneRedactionMarkers(raw: String) {
        #expect(CrumbLogSanitizer.sanitize(raw) == raw)
    }

    @Test
    func redactsLongEscapedValuesWithoutLeavingASuffix() {
        let raw = #"{"password":""# + String(repeating: #"synthetic-\""#, count: 8_192)
            + #"synthetic-tail","safe":true}"#

        #expect(raw.utf8.count > 65_536)
        #expect(CrumbLogSanitizer.sanitize(raw) == #"{"password":"[REDACTED]","safe":true}"#)
    }

    @Test(arguments: [
        ("password:\nsynthetic-value status=503", "password: [REDACTED] status=503"),
        ("{\"password\":\n\"synthetic-value\",\"safe\":true}", #"{"password": "[REDACTED]","safe":true}"#)
    ])
    func redactsCredentialsSeparatedByLineBreaks(raw: String, expected: String) {
        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
        #expect(CrumbLogSanitizer.sanitize(expected) == expected)
    }

    @Test
    func preservesExistingRedactionCategories() {
        let raw = "email=user@example.invalid password=synthetic-password "
            + "https://synthetic-user:synthetic-password@example.invalid?a=synthetic-query&b=synthetic-query "
            + "4111 1111 1111 1111\nforged-line"
        let sanitized = CrumbLogSanitizer.sanitize(raw)

        #expect(!sanitized.contains("user@example.invalid"))
        #expect(!sanitized.contains("synthetic-password"))
        #expect(!sanitized.contains("synthetic-query"))
        #expect(!sanitized.contains("4111"))
        #expect(!sanitized.contains("\n"))
        #expect(sanitized.contains("https://[REDACTED]@example.invalid"))
        #expect(sanitized.contains("[REDACTED_EMAIL]"))
        #expect(sanitized.contains("[REDACTED_NUMBER]"))
        #expect(sanitized.contains("forged-line"))
    }

    @Test
    func compilesEachPatternOnceAndReusesIt() {
        let first = CrumbLogSanitizer.redactions
        _ = CrumbLogSanitizer.sanitize("password=synthetic-password")
        let second = CrumbLogSanitizer.redactions

        #expect(first.count == 10)
        #expect(zip(first, second).allSatisfy { $0.expression === $1.expression })
        #expect(CrumbLogSanitizer.controlCharacters.expression === CrumbLogSanitizer.controlCharacters.expression)
        #expect(CrumbLogSanitizer.controlCharactersExceptNewlines.expression
            === CrumbLogSanitizer.controlCharactersExceptNewlines.expression)
    }

    @Test
    func matchesUncompiledReplacementForGeneratedInput() {
        var generator = SeededGenerator(state: 0x5EED)
        for _ in 0..<1_500 {
            let raw = generatedInput(using: &generator)
            for preserveNewlines in [false, true] {
                #expect(CrumbLogSanitizer.sanitize(raw, preserveNewlines: preserveNewlines)
                    == uncompiledSanitize(raw, preserveNewlines: preserveNewlines))
            }
        }
    }

    @Test(arguments: [
        ("person@example.test", "[REDACTED_EMAIL]"),
        ("to=<first.last+tag@mail.example.test>,", "to=<[REDACTED_EMAIL]>,"),
        ("..person@example.test", "..[REDACTED_EMAIL]"),
        ("a@b.co-x@y.com", "[REDACTED_EMAIL][REDACTED_EMAIL]"),
        ("a@b.co-@y.com", "[REDACTED_EMAIL][REDACTED_EMAIL]"),
        ("-@b.co-x@y.com", "-@[REDACTED_EMAIL]"),
        ("..@b.co@c.co", "..@[REDACTED_EMAIL]"),
        ("a@b.co@c.co", "[REDACTED_EMAIL]@c.co"),
        ("a@b@c.co", "a@[REDACTED_EMAIL]"),
        ("a@b.c d@e", "a@b.c d@e")
    ])
    func redactsTheSameCharactersAroundEveryEmailAddress(raw: String, expected: String) {
        #expect(CrumbLogSanitizer.sanitize(raw) == expected)
    }

    /// Runs the whole sanitizer against a copy that has the old rule, on addresses that are chained, adjacent
    /// or overlapping, with combining marks, case-folding letters, and paired and lone surrogates.
    @Test(arguments: [
        ["a", "b", "Z", "1", ".", "@", "-", "_", "%", "+", " ", "/", ",", "@b.co"],
        ["a", "B", ".", "@", "-"],
        ["c", "o", ".", "@"],
        ["a", ".", "@", "@a.\u{212a}\u{17f}", "\u{e9}", "\u{301}", "\u{17f}", "\u{212a}", "\u{1f600}", "\u{200d}"],
        ["a@b.co", "x.y@m.test", "b.co@c.co", "..@b.co", "-@b.co", "a@b.c", "@c.co", "co", "a", "-", ".", "@", "%", " "],
        ["a@b.co", "@b.co", ".\u{212a}\u{17f}", "@\u{301}", "\u{301}", "\u{e9}@b.co", "\u{1f600}", "\u{200d}", "-x@y.com", "a"],
        ["a@b.co", "password=a@b.co", "https://u:p@h.co/?q=a@b.co", "Bearer a@b.co", "token: ", "\"", "\n", "-", "@c.co"]
    ])
    func redactsExactlyWhatTheBacktrackingEmailRuleRedacted(pieces: [String]) {
        let units = pieces.map { Array($0.utf16) } + (pieces.contains("\u{1f600}") ? [[0xD83D], [0xDE00]] : [])
        var generator = SeededGenerator(state: 0xE3A1)
        var redacted = 0
        for _ in 0..<10_000 {
            let raw = (0..<Int.random(in: 1...16, using: &generator))
                .flatMap { _ in units.randomElement(using: &generator)! }
            let value = NSString(characters: raw, length: raw.count) as String
            let expected = backtrackingSanitize(value)
            let sanitized = CrumbLogSanitizer.sanitize(value)
            if expected.contains("[REDACTED_EMAIL]") { redacted += 1 }
            if !sanitized.utf16.elementsEqual(expected.utf16) {
                Issue.record("\(value.debugDescription) became \(sanitized), not \(expected)")
            }
        }
        #expect(redacted > 100)
    }

    @Test
    func skipsTheEmailExpressionOnlyWithoutAnAtSign() {
        let requirements = CrumbLogSanitizer.redactions.filter { $0.required != nil }
        #expect(requirements.map(\.template) == ["$1[REDACTED_EMAIL]"])
        #expect(requirements.map(\.required) == ["@".utf16.first])
        // A combined "@" is not the `Character` "@", but it still counts as one here.
        #expect(CrumbLogSanitizer.sanitize("@\u{301} a@b.co") == "@\u{301} [REDACTED_EMAIL]")
        #expect(CrumbLogSanitizer.sanitize("person at example.test") == "person at example.test")
    }

    // The backtracking rule needs minutes for these; the limit only has to tell the two apart.
    @Test
    func sanitizesLongUnbrokenTokensInLinearTime() {
        let token = String(repeating: "%7B%22id%22%3A%22a%20b%22%7D", count: 3_000)
        let startedAt = Date()
        for raw in [token, token + "@", "a@" + String(repeating: "a.b.1", count: 16_000)] {
            #expect(CrumbLogSanitizer.sanitize(raw) == raw)
        }
        #expect(Date().timeIntervalSince(startedAt) < 20)
    }

    // A pattern that uses matcher stack for every character runs out of it from about 250,000 characters.
    // NSRegularExpression reports no error then: it leaves that address and every later one unredacted.
    @Test(arguments: [250_000, 400_000, 1_100_000])
    func redactsAddressesAroundVeryLongTokens(length: Int) {
        let marker = "[REDACTED_EMAIL]"
        let letters = String(repeating: "a", count: length)
        let encoded = "x" + String(repeating: "%7B%22", count: length / 6 + 1)
        let dotted = String(repeating: "ab.", count: length / 3 + 1)
        let numbered = String(repeating: "b1.", count: length / 3 + 1)
        let cases = [
            ("no address", letters, letters),
            ("encoded, no address", encoded, encoded),
            ("local part", letters + "@example.test", marker),
            ("encoded local part", encoded + "@example.test", marker),
            ("domain", "a@" + dotted + "test", marker),
            ("top-level domain", "a@example." + letters, marker),
            ("failing domain", "a@" + numbered, "a@" + numbered),
            ("punctuation", String(repeating: ".", count: length) + "a@b.co", String(repeating: ".", count: length) + marker)
        ]
        for (name, raw, expected) in cases {
            let sanitized = CrumbLogSanitizer.sanitize("first@example.test \(raw) second@example.test third@example.test")
            // Compared outside #expect, which would print the whole text on failure.
            let matches = sanitized == "\(marker) \(expected) \(marker) \(marker)"
            #expect(matches, "\(name)")
        }
    }

    @Test
    func redactsConsistentlyFromConcurrentCallers() {
        var generator = SeededGenerator(state: 0xC0C0)
        let inputs = (0..<64).map { _ in generatedInput(using: &generator) }
        let expected = inputs.map { uncompiledSanitize($0, preserveNewlines: false) }
        let mismatches = MismatchCounter()

        DispatchQueue.concurrentPerform(iterations: 4_000) { index in
            if CrumbLogSanitizer.sanitize(inputs[index % 64]) != expected[index % 64] {
                mismatches.increment()
            }
        }

        #expect(mismatches.count == 0)
    }
}

/// The same patterns, order and templates applied through `String.replacingOccurrences`, which
/// compiles on every call. Sharing compiled expressions must never change what is redacted.
private func uncompiledSanitize(_ value: String, preserveNewlines: Bool) -> String {
    let final = preserveNewlines
        ? CrumbLogSanitizer.controlCharactersExceptNewlines
        : CrumbLogSanitizer.controlCharacters
    return (CrumbLogSanitizer.redactions + [final]).reduce(value) { result, replacement in
        result.replacingOccurrences(
            of: replacement.expression.pattern,
            with: replacement.template,
            options: .regularExpression
        )
    }
}

/// The sanitizer with the email rule it had before, which scanned a run again from every word boundary.
private func backtrackingSanitize(_ value: String) -> String {
    let rules = CrumbLogSanitizer.redactions.map {
        $0.template.contains("[REDACTED_EMAIL]") ? backtrackingEmailRule : $0
    }
    return (rules + [CrumbLogSanitizer.controlCharacters]).reduce(value) { result, rule in
        rule.expression.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: result.utf16.count),
            withTemplate: rule.template
        )
    }
}

private let backtrackingEmailRule = CrumbLogSanitizer.Replacement(
    #"(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#,
    "[REDACTED_EMAIL]"
)

private func generatedInput(using generator: inout SeededGenerator) -> String {
    let fragments = [
        "password=synthetic", #""token": "a\"b c""#, "'secret':'x", "Authorization: Bearer abc.def==, x",
        "Cookie: a=b; c=d\n  folded", #"api_key={"a":[1,2]}"#, "https://u:p@example.invalid/a?b=c&d=e#f",
        "user@example.invalid", "4111 1111 1111 1111", "\u{0}\u{7}\t", "\r\n", "\n", "\u{2028}", "\u{85}",
        "é😀", "e\u{301}", "\u{661}\u{662}", "to\u{212A}en=x", "[REDACTED]", "token=[REDACTED] ok",
        "set-cookie : z", "plain words", " ", "\\", "\"", "'", "$1", "{", "}", ":", "="
    ]
    let separator = Bool.random(using: &generator) ? " " : ""
    return (0..<Int.random(in: 1...9, using: &generator))
        .map { _ in fragments.randomElement(using: &generator)! }
        .joined(separator: separator)
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

private final class MismatchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}
