package dev.crumb.core

@CrumbInternalApi
object CrumbFailureText {
    private const val credentialKeys =
        """(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie|password|passwd|secret|(?:access|refresh|id|auth|session)[_-]?token|token|client[_-]?secret|(?:x[_-]?)?api[_-]?key)"""
    private const val headerKeys = """(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie)"""
    private const val keyStart = """(?i)(?<![A-Za-z0-9_-])"""
    /** Every first character of a key. It also lets the matcher skip the positions where no key can start. */
    private const val keyInitial = """["'aciprstx]"""
    private const val credentialStart = """((["']?)$credentialKeys\2(?>[\s]*)[:=](?>[\s]*))"""
    private const val headerStart = """((["']?)$headerKeys\2(?>[\s]*)[:=](?>[\s]*))"""
    private const val credentialPrefix = keyStart + credentialStart

    fun sanitize(value: String, preserveNewlines: Boolean = false): String {
        return redact(value).map { character ->
            if (character == '\n' && preserveNewlines) character
            else if (character == '\t' && preserveNewlines) character
            else if (character.isISOControl()) ' ' else character
        }.joinToString("")
    }

    /** Every redaction rule, shared with `LogSanitizer` in `crumb-ui`. Leaves control characters as they are. */
    fun redact(value: String): String =
        rules.fold(value) { result, rule -> rule.redact(result) }

    /**
     * Matches `\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b`, but tries each run of address characters once, from its
     * start or from the previous address, instead of again from every word boundary inside it. The group keeps any
     * punctuation before that boundary.
     *
     * `\G` needs one pass over the text, as `replace` does; `findAll` would miss an address that directly follows
     * another.
     */
    fun redactEmails(value: String): String =
        if ('@' in value) emailPattern.replace(value, "$1[REDACTED_EMAIL]") else value

    private val emailPattern = Regex(
        """(?i)(?:\G|(?<![A-Z0-9._%+-]))((?>[A-Z0-9._%+-]*?\b))[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z][A-Z]+\b""",
    )

    private fun interface Rule {
        fun redact(value: String): String
    }

    private class PatternRule(val pattern: Regex, val replacement: String) : Rule {
        override fun redact(value: String) = value.replace(pattern, replacement)
    }

    /**
     * Redacts values that a pattern could only consume by repeating a group. [start] looks ahead for the key and
     * consumes only [keyInitial], so that it reports every place where such a value could start, with everything
     * before the value in group 1. [end] returns the index after the value that starts at an index.
     */
    private class ScannedRule(
        val start: Regex,
        val marker: String,
        val end: (String, Int) -> Int,
    ) : Rule {
        override fun redact(value: String): String {
            // One matcher for the whole text: on Android, each new one copies the text.
            val matcher = start.toPattern().matcher(value)
            if (!matcher.find()) return value
            val result = StringBuilder()
            var copied = 0
            do {
                // Ignores a key inside a value that is already redacted.
                if (matcher.start() < copied) continue
                result.append(value, copied, matcher.end(1)).append(marker)
                copied = end(value, matcher.end(1))
            } while (matcher.find())
            return result.append(value, copied, value.length).toString()
        }
    }

    /** Up to the closing quote, the end of the line, or the end of the text. A backslash escapes one character. */
    private fun quotedValueEnd(text: String, start: Int): Int {
        val quote = text[start]
        var index = start + 1
        while (index < text.length && !text[index].isLineBreak()) {
            if (text[index] == quote) return index + 1
            val escapes = text[index] == '\\' && index + 1 < text.length && !text[index + 1].isLineBreak()
            index += if (escapes) 2 else 1
        }
        return index
    }

    /** Up to the end of the line, and of every following line that starts with a space or a tab. */
    private fun foldedLinesEnd(text: String, start: Int): Int {
        var index = start
        while (true) {
            while (index < text.length && !text[index].isLineBreak()) index += 1
            var next = index
            if (next < text.length && text[next] == '\r') next += 1
            val continues = next + 1 < text.length && text[next] == '\n' &&
                (text[next + 1] == ' ' || text[next + 1] == '\t')
            if (!continues) return index
            index = next + 2
        }
    }

    private fun Char.isLineBreak() = this == '\n' || this == '\r'

    /**
     * Without an upper limit, repeat only a single bracketed class, with `*`, `+` or `*?`. Then Android's matcher
     * needs the same small amount of stack for any text; a repeated group, a bare `\s`, `++`, `*+` and `{2,}` need
     * more as it grows. `(?>[\s]*)` is the form to use for `\s*+`. A value that needs a repeated group is a
     * [ScannedRule]. The JVM's matcher differs, so `CrumbCredentialRedactionTest` checks the patterns themselves.
     */
    private val rules: List<Rule> = listOf(
        // Preserve quoted keys and safe siblings while consuming escaped or truncated values.
        ScannedRule(Regex("$keyStart(?=$credentialStart\")$keyInitial"), "\"[REDACTED]\"", ::quotedValueEnd),
        ScannedRule(Regex("$keyStart(?=$credentialStart')$keyInitial"), "'[REDACTED]'", ::quotedValueEnd),
        // Unknown structured credential values fail closed, including truncated or multiline values.
        PatternRule(
            Regex(credentialPrefix + """(?!\[REDACTED\](?=[\s,;}\]]|$))[\[{][\s\S]*"""),
            "$1[REDACTED]",
        ),
        // Consume all header segments and folded continuations before flattening line endings.
        ScannedRule(
            Regex(keyStart + "(?=" + headerStart + """(?!["']|\[REDACTED\](?=[\s,;}\]]|$)))""" + keyInitial),
            "[REDACTED]",
            ::foldedLinesEnd,
        ),
        PatternRule(
            Regex(credentialPrefix + """(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\s,;}\]]+"""),
            "$1[REDACTED]",
        ),
        PatternRule(Regex("""(?i)(https?://)[^/\s:@]+:[^/@\s]+@"""), "$1[REDACTED]@"),
        PatternRule(Regex("""(?i)\bBearer[\s]+[A-Za-z0-9._~+/=-]+"""), "Bearer [REDACTED]"),
        Rule(::redactEmails),
        PatternRule(Regex("""\b(?:\d[ -]*?){13,19}\b"""), "[REDACTED_NUMBER]"),
        PatternRule(Regex("""([?&][A-Za-z0-9._~-]+)=([^&#\s]*)"""), "$1=[REDACTED]"),
    )
}
