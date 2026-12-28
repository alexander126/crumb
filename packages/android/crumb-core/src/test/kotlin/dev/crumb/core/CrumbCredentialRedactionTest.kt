package dev.crumb.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Random

class CrumbCredentialRedactionTest {
    @Test
    fun distinguishesCompleteMarkersFromCredentialPrefixesInAllCoreSinks() {
        val credentials = listOf(
            "token=[REDACTED]synthetic-tail",
            "password=[REDACTED]{nested:synthetic-tail}",
        )
        credentials.forEach { sample ->
            assertFalse(CrumbFailureText.sanitize(sample).contains("synthetic-tail"))
            val context = CrumbCustomContextSanitizer.sanitize(
                CrumbCustomContextOptions(values = mapOf("diagnostic" to sample), allowedKeys = setOf("diagnostic")),
            ).getValue("diagnostic")
            assertFalse(context.contains("synthetic-tail"))
        }
        val completeMarkers = listOf(
            "token=[REDACTED]",
            "cookie=[REDACTED]; screen=checkout",
            """{"token":[REDACTED],"screen":"checkout"}""",
            """{"password":[REDACTED]}""",
            "cookie=[REDACTED]]",
        )
        completeMarkers.forEach { sample ->
            assertEquals(sample, CrumbFailureText.sanitize(sample))
            val context = CrumbCustomContextSanitizer.sanitize(
                CrumbCustomContextOptions(values = mapOf("diagnostic" to sample), allowedKeys = setOf("diagnostic")),
            ).getValue("diagnostic")
            assertEquals(sample, context)
        }
    }

    @Test
    fun redactsCredentialsInFailureFieldsAndCustomContextValues() {
        val longEscapedValue = "synthetic-\\\"".repeat(6_000)
        val samples = listOf(
            """{"password":"synthetic-password","screen":"checkout"}""",
            """{"accessToken":"synthetic-token","client_secret":"synthetic-client","screen":"checkout"}""",
            """{"password":"synthetic-head\"synthetic-tail","screen":"checkout"}""",
            """{"password":"synthetic-head\"synthetic-tail""",
            "Authorization: Basic synthetic-basic\nscreen=checkout",
            "Authorization: Digest username=synthetic-user, response=synthetic-response\nscreen=checkout",
            "Proxy-Authorization: Basic synthetic-proxy\nscreen=checkout",
            "Cookie: a=synthetic-a; b=synthetic-b\nscreen=checkout",
            "Set-Cookie: a=synthetic-a; Secure\n\tb=synthetic-b\nscreen=checkout",
            "password:\nsynthetic-value screen=checkout",
            "{\"password\"\n:\n\"synthetic-value\",\"screen\":\"checkout\"}",
            """{"password":"$longEscapedValue","screen":"checkout"}""",
        )

        samples.forEach { sample ->
            val failure = CrumbFailureText.sanitize(sample, preserveNewlines = true)
            val context = CrumbCustomContextSanitizer.sanitize(
                CrumbCustomContextOptions(values = mapOf("diagnostic" to sample), allowedKeys = setOf("diagnostic")),
            ).getValue("diagnostic")
            listOf(failure, context).forEach { sanitized ->
                assertFalse("credential retained in diagnostic field", sanitized.contains("synthetic-"))
                if (sample.contains("checkout")) {
                    assertTrue("safe sibling removed", sanitized.contains("checkout"))
                }
            }
            assertEquals(failure, CrumbFailureText.sanitize(failure, preserveNewlines = true))
        }
    }

    @Test
    fun redactsTheSameCharactersAroundEveryEmailAddress() {
        mapOf(
            "person@example.test" to "[REDACTED_EMAIL]",
            "to=<first.last+tag@mail.example.test>," to "to=<[REDACTED_EMAIL]>,",
            "..person@example.test" to "..[REDACTED_EMAIL]",
            "a@b.co-x@y.com" to "[REDACTED_EMAIL][REDACTED_EMAIL]",
            "a@b.co-@y.com" to "[REDACTED_EMAIL][REDACTED_EMAIL]",
            "-@b.co-x@y.com" to "-@[REDACTED_EMAIL]",
            "..@b.co@c.co" to "..@[REDACTED_EMAIL]",
            "a@b.co@c.co" to "[REDACTED_EMAIL]@c.co",
            "a@b@c.co" to "a@[REDACTED_EMAIL]",
            "a@b.c d@e" to "a@b.c d@e",
        ).forEach { (raw, expected) -> assertEquals(expected, CrumbFailureText.sanitize(raw)) }
    }

    @Test
    fun redactsExactlyWhatTheBacktrackingEmailRuleRedacted() {
        val backtracking = Regex("(?i)\\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}\\b")
        val random = Random(7)
        listOf("abZ1.@-_%+ /,", "aB.@-", "a.@\u00e9\u0301\u017f\u212a", "co.@-_%+", "co.@").forEach { alphabet ->
            repeat(40_000) {
                val raw = String(CharArray(1 + random.nextInt(24)) { alphabet[random.nextInt(alphabet.length)] })
                assertEquals(raw, raw.replace(backtracking, "[REDACTED_EMAIL]"), CrumbFailureText.sanitize(raw))
            }
        }
    }

    // The backtracking rule needed minutes for these; the limit only has to tell the two apart.
    @Test(timeout = 20_000)
    fun sanitizesLongUnbrokenTokensInLinearTime() {
        val token = "%7B%22id%22%3A%22a%20b%22%7D".repeat(10_000)
        listOf(token, "$token@", "a@" + "a.b.1".repeat(50_000)).forEach { raw ->
            assertEquals(raw, CrumbFailureText.sanitize(raw))
        }
        assertEquals("[REDACTED_EMAIL]", CrumbFailureText.sanitize("x$token@example.test"))
    }

    @Test(timeout = 20_000)
    fun redactsAddressesInsideAndAfterAMegabyteToken() {
        val size = 1 shl 20
        val address = "me@example.test"
        listOf(
            "a".repeat(size) to "a".repeat(size),
            "a.b%".repeat(size / 4) to "a.b%".repeat(size / 4),
            "a@".repeat(size / 2) to "a@".repeat(size / 2),
            "a".repeat(size) + "@example.test" to "[REDACTED_EMAIL]",
            "a@b." + "c".repeat(size) to "[REDACTED_EMAIL]",
            "a@b." + "c".repeat(size) + "1" to "a@b." + "c".repeat(size) + "1",
        ).forEach { (token, expected) ->
            // Not assertEquals: a failure would print megabytes.
            assertTrue(token.take(8), CrumbFailureText.sanitize("$token $address") == "$expected [REDACTED_EMAIL]")
        }
    }

    @Test
    fun redactsExactlyWhatTheOriginalRulesRedactedForEveryShortValue() {
        val symbols = listOf("\"", "'", "\\", "\n", "\r", " ", "a", "=", "token", ":")
        val values = mutableListOf("")
        var last: List<String> = values.toList()
        repeat(3) {
            last = last.flatMap { value -> symbols.map { value + it } }
            values += last
        }
        listOf("", "token", "token=", "token=\"", "token='", "\"token\":", "Cookie:", "cookie:a", "'cookie'").forEach { start ->
            values.forEach { value ->
                assertOriginalRedaction(start + value)
                assertOriginalRedaction("$start$value\"token\":\"b\" c")
            }
        }
    }

    @Test
    fun redactsExactlyWhatTheOriginalRulesRedactedForEveryKey() {
        val keys = listOf(
            "proxyauthorization", "Proxy-Authorization", "proxy_authorization", "Authorization", "cookie", "setcookie",
            "Set-Cookie", "set_cookie", "password", "PASSWD", "secret", "accessToken", "access_token", "refresh-token",
            "refreshToken", "id_token", "idtoken", "auth-token", "authToken", "session_token", "sessionToken", "Token",
            "client_secret", "client-secret", "clientSecret", "x-api-key", "x_api_key", "xapikey", "api_key", "api-key",
            "apiKey",
        )
        val values = listOf(
            """"a\"b" c""", """'a\'b' c""", "a b, c", "{a: b} c", "a\r\n\tb\nc", "[REDACTED] b", "[REDACTED]b c", "",
        )
        for (key in keys + listOf("\u017fecret", "to\u212aen")) for (quote in listOf("", "\"", "'")) {
            for (separator in listOf("=", " : ", "\t=\r\n", "\u00a0:\u2028")) for (value in values) {
                val raw = "x $quote$key$quote$separator$value"
                assertOriginalRedaction(raw)
                if (key in keys && separator != "\u00a0:\u2028" && 'a' in value) {
                    assertTrue(raw, "[REDACTED]" in CrumbFailureText.redact(raw))
                }
            }
        }
    }

    @Test
    fun redactsExactlyWhatTheOriginalRulesRedactedInRandomText() {
        val pieces = listOf(
            "password", "token", "Cookie", "set-cookie", "Authorization", "api_key", "\"", "\"", "'", "'", "\\", "\\\"",
            "\n", "\r", "\r\n", " ", "\t", "=", ":", ": ", "=\"", "\":\"", "{", "}", "[", "]", "[REDACTED]", ",", ";", "a", "b c",
            "\u00e9", "\u2028", "\u0085", "\u00a0", "\ud83d\ude00", "\ud83d", "\ude00", "\u212a", "\u017f", "$1", "Bearer ",
            "https://u:p@h", "a@b.co", "?q=1", "4111 1111 1111 1111",
        )
        val random = Random(11)
        repeat(60_000) {
            assertOriginalRedaction(
                (0..random.nextInt(18)).joinToString("") { pieces[random.nextInt(pieces.size)] },
            )
        }
    }

    @Test(timeout = 120_000)
    fun redactsCredentialsInLargeText() {
        val secret = "synthetic-secret"
        fun fill(text: String) = text.repeat(4_200_000 / text.length)
        val quoted = "password=\"[REDACTED]\" token=\"[REDACTED]\" ok"
        val bare = "[REDACTED] token=[REDACTED] ok"
        val headers = "Cookie: [REDACTED]\nCookie: [REDACTED]\nok"
        // Built one at a time: together they would not fit in a small heap.
        listOf<Pair<() -> String, () -> String>>(
            { "password=\"${fill("a")}$secret\" token=\"$secret\" ok" } to { quoted },
            { "password=\"${fill("\\\"")}$secret\" token=\"$secret\" ok" } to { quoted },
            { "password='${fill("a")}$secret' token='$secret' ok" } to { quoted.replace('"', '\'') },
            { "password=\"${fill("a")}$secret" } to { "password=\"[REDACTED]\"" },
            { "password=${fill(" ")}$secret token=$secret ok" } to { "password=${fill(" ")}$bare" },
            { "password${fill(" ")}=$secret token=$secret ok" } to { "password${fill(" ")}=$bare" },
            { "password={${fill("a\n")}$secret}" } to { "password=[REDACTED]" },
            { "Cookie: a${fill("\r\n\tb")}$secret\nCookie: $secret\nok" } to { headers },
            { "Cookie: ${fill("a; ")}$secret\nCookie: $secret\nok" } to { headers },
            { "password=${fill("a")}$secret token=$secret ok" } to { "password=$bare" },
            { "Bearer${fill(" ")}$secret Bearer $secret ok" } to { "Bearer [REDACTED] Bearer [REDACTED] ok" },
            { "https://${fill("u")}:$secret@h https://u:$secret@h" } to
                { "https://[REDACTED]@h https://[REDACTED]@h" },
            { "4111${fill(" ")}111111111111 4111111111111111 ok" } to { "[REDACTED_NUMBER] [REDACTED_NUMBER] ok" },
            { "?a=${fill("a")}$secret&b=$secret ok" } to { "?a=[REDACTED]&b=[REDACTED] ok" },
        ).forEachIndexed { index, (raw, expected) ->
            // Not assertEquals: a failure would print megabytes.
            assertTrue("case $index", CrumbFailureText.redact(raw()) == expected())
        }
    }

    /** Only `*`, `+`, and `*?` on a single bracketed class: the JVM cannot show how others behave on Android. */
    @Test
    fun rulesUseOnlyQuantifiersThatSuitTextOfAnyLengthOnAndroid() {
        fun field(name: String) = CrumbFailureText::class.java.getDeclaredField(name)
            .apply { isAccessible = true }
            .get(null)
        val patterns = (field("rules") as List<*>).flatMap { rule ->
            rule!!.javaClass.declaredFields.filter { it.type == Regex::class.java }
                .map { it.apply { isAccessible = true }.get(rule) as Regex }
        } + (field("emailPattern") as Regex)

        assertEquals(10, patterns.size)
        patterns.forEach { assertFalse(it.pattern, usesUnsuitableQuantifier(it.pattern)) }
        listOf(
            "[A-Z]++@", "[A-Z]*+@", "[A-Z]{2,}", "(?:[A-Z]+@)*", "(?:[A-Z]@)+", """\s*""", """\s+""",
        ).forEach { assertTrue(it, usesUnsuitableQuantifier(it)) }
    }

    @Test
    fun emailRuleReturnsTextWithoutAnAtSignUnchanged() {
        val value = "%7B%22id%22%7D plain text, no address"

        assertEquals(value, CrumbFailureText.redactEmails(value))
    }

    private fun usesUnsuitableQuantifier(pattern: String): Boolean {
        val simplified = pattern.replace(Regex("""\\."""), "E").replace(Regex("""\[[^\]]*\]"""), "C")
        return Regex("""[*+?]\+|\{\d*,\}|[)E][*+]""").containsMatchIn(simplified)
    }

    /** Every rule as one pattern, as they were before some values were scanned in code. */
    private val originalRules = run {
        val credentialKeys =
            """(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie|password|passwd|secret|(?:access|refresh|id|auth|session)[_-]?token|token|client[_-]?secret|(?:x[_-]?)?api[_-]?key)"""
        val headerKeys = """(?:proxy[-_]?authorization|authorization|(?:set[-_]?)?cookie)"""
        val credential = """(?i)(?<![A-Za-z0-9_-])((["']?)$credentialKeys\2\s*+[:=]\s*+)"""
        val header = """(?i)(?<![A-Za-z0-9_-])((["']?)$headerKeys\2\s*+[:=]\s*+)"""
        listOf(
            Regex(credential + """"(?:\\[^\r\n]|[^"\\\r\n])*+(?:"|\\?(?=[\r\n]|$))""") to "$1\"[REDACTED]\"",
            Regex(credential + """'(?:\\[^\r\n]|[^'\\\r\n])*+(?:'|\\?(?=[\r\n]|$))""") to "$1'[REDACTED]'",
            Regex(credential + """(?!\[REDACTED\](?=[\s,;}\]]|$))[\[{][\s\S]*""") to "$1[REDACTED]",
            Regex(header + """(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*""") to
                "$1[REDACTED]",
            Regex(credential + """(?!["']|\[REDACTED\](?=[\s,;}\]]|$))[^\s,;}\]]+""") to "$1[REDACTED]",
            Regex("(?i)(https?://)[^/\\s:@]+:[^/@\\s]+@") to "$1[REDACTED]@",
            Regex("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]+") to "Bearer [REDACTED]",
            Regex("(?i)\\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}\\b") to "[REDACTED_EMAIL]",
            Regex("\\b(?:\\d[ -]*?){13,19}\\b") to "[REDACTED_NUMBER]",
            Regex("([?&][A-Za-z0-9._~-]+)=([^&#\\s]*)") to "$1=[REDACTED]",
        )
    }

    private fun assertOriginalRedaction(raw: String) = assertEquals(
        raw,
        originalRules.fold(raw) { result, (pattern, replacement) -> result.replace(pattern, replacement) },
        CrumbFailureText.redact(raw),
    )
}
