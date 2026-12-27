package dev.crumb.core

@CrumbInternalApi
object CrumbFailureText {
    private const val credentialKeys =
        """(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie|password|passwd|secret|(?:access|refresh|id|auth|session)[_-]?token|token|client[_-]?secret|(?:x[_-]?)?api[_-]?key)"""
    private const val credentialPrefix =
        """(?i)(?<![A-Za-z0-9_-])((["']?)$credentialKeys\2\s*+[:=]\s*+)"""
    private const val headerPrefix =
        """(?i)(?<![A-Za-z0-9_-])((["']?)(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie)\2\s*+[:=]\s*+)"""

    fun sanitize(value: String, preserveNewlines: Boolean = false): String {
        var sanitized = value
        REDACTIONS.forEach { (pattern, replacement) -> sanitized = pattern.replace(sanitized, replacement) }
        return sanitized.map { character ->
            if (character == '\n' && preserveNewlines) character
            else if (character == '\t' && preserveNewlines) character
            else if (character.isISOControl()) ' ' else character
        }.joinToString("")
    }

    val REDACTIONS = listOf(
        Regex(credentialPrefix + """"(?:\\[^\r\n]|[^"\\\r\n])*+(?:"|\\?(?=[\r\n]|$))""") to
            "$1\"[REDACTED]\"",
        Regex(credentialPrefix + """'(?:\\[^\r\n]|[^'\\\r\n])*+(?:'|\\?(?=[\r\n]|$))""") to
            "$1'[REDACTED]'",
        // Unknown structured credential values fail closed, including truncated or multiline values.
        Regex(credentialPrefix + """(?!\[REDACTED\](?=[\s,;}\]]|$))[\[{][\s\S]*""") to "$1[REDACTED]",
        Regex(headerPrefix + """(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*""") to
            "$1[REDACTED]",
        Regex(credentialPrefix + """(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\s,;}\]]+""") to "$1[REDACTED]",
        Regex("(?i)(https?://)[^/\\s:@]+:[^/@\\s]+@") to "$1[REDACTED]@",
        Regex("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]+") to "Bearer [REDACTED]",
        // Matches `\b[A-Z0-9._%+-]+@...`, but tries each run of address characters once, from its start or
        // from the previous address, instead of again from every word boundary inside it. The group keeps any
        // punctuation before that boundary. `\G` needs one pass over the text, as `replace` does; not `findAll`.
        // No `++` or `{2,}`: in ICU they use stack for every character, and past about 128 KB the matcher silently
        // stops, leaving the rest of the text unredacted.
        Regex(
            """(?i)(?:\G|(?<![A-Z0-9._%+-]))((?>[A-Z0-9._%+-]*?\b))[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z][A-Z]+\b""",
        ) to "$1[REDACTED_EMAIL]",
        Regex("\\b(?:\\d[ -]*?){13,19}\\b") to "[REDACTED_NUMBER]",
        Regex("([?&][A-Za-z0-9._~-]+)=([^&#\\s]*)") to "$1=[REDACTED]",
    )
}
