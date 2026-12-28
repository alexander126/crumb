package dev.crumb.demo

import androidx.test.ext.junit.runners.AndroidJUnit4
import dev.crumb.core.CrumbFailureText
import dev.crumb.core.CrumbInternalApi
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.Random

/** Android's regex engine differs from the JVM's, so the redaction rules are also checked on a device. */
@OptIn(CrumbInternalApi::class)
@RunWith(AndroidJUnit4::class)
class CrumbCredentialRedactionDeviceTest {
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
