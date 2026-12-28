package dev.crumb.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Random

class LogSanitizerTest {
    @Test
    fun redactsQuotedNestedCredentialsWithoutRemovingSafeMetadata() {
        val raw = """metadata={"credentials":{"password":"synthetic-password","api_key":"synthetic-api-key"},"screen":"checkout"}"""

        val sanitized = LogSanitizer.sanitize(raw)

        assertFalse(sanitized.contains("synthetic-password"))
        assertFalse(sanitized.contains("synthetic-api-key"))
        assertTrue(sanitized.contains("\"screen\":\"checkout\""))
    }

    @Test
    fun redactsCommonTokenAndSecretKeySpellings() {
        val keys = listOf(
            "access_token", "accessToken", "access-token",
            "refresh_token", "refreshToken", "refresh-token",
            "id_token", "idToken", "id-token", "authToken", "sessionToken",
            "client_secret", "clientSecret", "client-secret", "apiKey", "X-API-Key",
        )

        keys.forEach { key ->
            val sanitized = LogSanitizer.sanitize("""{"$key":"synthetic-credential","event":"checkout"}""")
            assertFalse("credential retained for $key", sanitized.contains("synthetic-credential"))
            assertTrue("safe sibling removed for $key", sanitized.contains("\"event\":\"checkout\""))
        }
    }

    @Test
    fun redactsCredentialsAcrossSeparatorLineBreaks() {
        val plain = LogSanitizer.sanitize("password:\nsynthetic-value status=503")
        assertFalse(plain.contains("synthetic-value"))
        assertTrue(plain.contains("status=503"))
        val json = LogSanitizer.sanitize("{\"password\"\n:\n\"synthetic-value\",\"safe\":true}")
        assertFalse(json.contains("synthetic-value"))
        assertTrue(json.contains("\"safe\":true"))
    }

    @Test
    fun redactsEscapedAndTruncatedQuotedValues() {
        val samples = listOf(
            """{"password":"synthetic-head\"synthetic-tail","screen":"checkout"}""",
            """{'password':'synthetic-head\'synthetic-tail','screen':'checkout'}""",
            """{"password":"synthetic-head\\synthetic-tail","screen":"checkout"}""",
            """{"password":"synthetic-head\"synthetic-tail""",
            """{"password":"synthetic-head\""",
        )

        samples.forEach { sample ->
            val sanitized = LogSanitizer.sanitize(sample)
            assertFalse("credential prefix retained", sanitized.contains("synthetic-head"))
            assertFalse("credential suffix retained", sanitized.contains("synthetic-tail"))
        }
    }

    @Test
    fun redactsSensitiveContainersWithoutLeavingCredentialSuffixes() {
        val samples = listOf(
            """{"secret":{"nested":"synthetic-first","other":"synthetic-second"},"screen":"checkout"}""",
            """{"cookie":["a=synthetic-first","b=synthetic-second"],"screen":"checkout"}""",
            """{"Set-Cookie":["a=synthetic-first; Path=/","b=synthetic-second"],"screen":"checkout"}""",
            "{\"cookie\":[\n\"a=synthetic-first\",\n\"b=synthetic-second\"\n]}",
        )

        samples.forEach { sample ->
            val sanitized = LogSanitizer.sanitize(sample)
            assertFalse("sensitive container retained credential bytes", sanitized.contains("synthetic-"))
            assertEquals(sanitized, LogSanitizer.sanitize(sanitized))
        }
    }

    @Test
    fun redactsLongEscapedValuesWithoutRecursiveRegexBacktracking() {
        val escapedValue = "synthetic-\\\"".repeat(6_000)
        val raw = """{"password":"$escapedValue","screen":"checkout"}"""

        assertEquals(
            """{"password":"[REDACTED]","screen":"checkout"}""",
            LogSanitizer.sanitize(raw),
        )
    }

    @Test
    fun redactsCredentialsThatOnlyBeginWithAnExistingMarker() {
        val samples = listOf(
            "token=[REDACTED]synthetic-tail",
            "password=[REDACTED]{nested:synthetic-tail}",
        )

        samples.forEach { sample ->
            assertFalse(LogSanitizer.sanitize(sample).contains("synthetic-tail"))
        }
    }

    @Test
    fun preservesOnlyCompleteMarkersAtScalarAndJsonBoundaries() {
        val samples = listOf(
            "token=[REDACTED]",
            "token=[REDACTED] screen=checkout",
            "cookie=[REDACTED]; screen=checkout",
            """{"token":[REDACTED],"screen":"checkout"}""",
            """{"password":[REDACTED]}""",
            "cookie=[REDACTED]]",
        )

        samples.forEach { sample ->
            assertEquals(sample, LogSanitizer.sanitize(sample))
        }
    }

    @Test
    fun redactsWholeAuthorizationAndProxyAuthorizationValues() {
        val raw = "Authorization: Basic synthetic-basic\r\n" +
            "Authorization: Digest username=synthetic-user, response=synthetic-response\r\n" +
            "Proxy-Authorization: Custom synthetic-proxy value\r\n" +
            "screen=checkout"

        val sanitized = LogSanitizer.sanitize(raw)

        assertFalse(sanitized.contains("synthetic-"))
        assertTrue(sanitized.contains("screen=checkout"))
        assertEquals(sanitized, LogSanitizer.sanitize(sanitized))
        val json = LogSanitizer.sanitize("""{"Authorization":"Basic synthetic-json","screen":"checkout"}""")
        assertFalse(json.contains("synthetic-json"))
        assertTrue(json.contains("\"screen\":\"checkout\""))
    }

    @Test
    fun redactsWholeCookieHeadersAndFoldedContinuations() {
        val raw = "Cookie: session=synthetic-session; refresh=synthetic-refresh\r\n" +
            "Set-Cookie: session=synthetic-set; Secure; HttpOnly\r\n" +
            "Cookie: session=synthetic-folded\r\n\trefresh=synthetic-continuation\r\n" +
            "screen=checkout"

        val sanitized = LogSanitizer.sanitize(raw)

        assertFalse(sanitized.contains("synthetic-"))
        assertTrue(sanitized.contains("screen=checkout"))
        assertEquals(sanitized, LogSanitizer.sanitize(sanitized))
        val json = LogSanitizer.sanitize("""{"Cookie":"a=synthetic-a; b=synthetic-b","screen":"checkout"}""")
        assertFalse(json.contains("synthetic-"))
        assertTrue(json.contains("\"screen\":\"checkout\""))
    }

    @Test
    fun preservesSafeKeysExistingRedactionsAndIdempotence() {
        val safe = """{"tokenCount":3,"secretary":"public","screen":"checkout"}"""
        assertEquals(safe, LogSanitizer.sanitize(safe))
        val raw = "email=person@example.test https://synthetic-user:synthetic-pass@example.test?a=synthetic-query " +
            "card=4111111111111111\npassword=synthetic-password"

        val sanitized = LogSanitizer.sanitize(raw)

        assertFalse(sanitized.contains("synthetic-"))
        assertFalse(sanitized.contains("person@example.test"))
        assertFalse(sanitized.contains("4111111111111111"))
        assertFalse(sanitized.contains('\n'))
        assertEquals(sanitized, LogSanitizer.sanitize(sanitized))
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
        ).forEach { (raw, expected) -> assertEquals(expected, LogSanitizer.sanitize(raw)) }
    }

    @Test
    fun redactsExactlyWhatTheBacktrackingEmailRuleRedacted() {
        val backtracking = Regex("(?i)\\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}\\b")
        val random = Random(7)
        listOf("abZ1.@-_%+ /,", "aB.@-", "a.@\u00e9\u0301\u017f\u212a", "co.@-_%+", "co.@").forEach { alphabet ->
            repeat(40_000) {
                val raw = String(CharArray(1 + random.nextInt(24)) { alphabet[random.nextInt(alphabet.length)] })
                assertEquals(raw, raw.replace(backtracking, "[REDACTED_EMAIL]"), LogSanitizer.sanitize(raw))
            }
        }
    }

    // The backtracking rule needed minutes for these; the limit only has to tell the two apart.
    @Test(timeout = 20_000)
    fun sanitizesLongUnbrokenTokensInLinearTime() {
        val token = "%7B%22id%22%3A%22a%20b%22%7D".repeat(10_000)
        listOf(token, "$token@", "a@" + "a.b.1".repeat(50_000)).forEach { raw ->
            assertEquals(raw, LogSanitizer.sanitize(raw))
        }
        assertEquals("[REDACTED_EMAIL]", LogSanitizer.sanitize("x$token@example.test"))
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
            assertTrue(token.take(8), LogSanitizer.sanitize("$token $address") == "$expected [REDACTED_EMAIL]")
        }
    }
}
