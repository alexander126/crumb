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

    /** Only `*`, `+`, and `*?` on a single character class: the JVM cannot show what others do on Android. */
    @Test
    fun emailRuleUsesOnlyQuantifiersThatStaySafeOnVeryLongTokensOnAndroid() {
        val pattern = CrumbFailureText::class.java.getDeclaredField("emailPattern")
            .apply { isAccessible = true }
            .get(null) as Regex

        assertFalse(pattern.pattern, usesUnsafeQuantifier(pattern.pattern))
        listOf("[A-Z]++@", "[A-Z]*+@", "[A-Z]{2,}", "(?:[A-Z]+@)*", "(?:[A-Z]@)+").forEach { unsafe ->
            assertTrue(unsafe, usesUnsafeQuantifier(unsafe))
        }
    }

    @Test
    fun emailRuleReturnsTextWithoutAnAtSignUnchanged() {
        val value = "%7B%22id%22%7D plain text, no address"

        assertEquals(value, CrumbFailureText.redactEmails(value))
    }

    private fun usesUnsafeQuantifier(pattern: String): Boolean {
        val withoutClasses = pattern.replace(Regex("""\[[^\]]*\]"""), "C")
        return Regex("""[*+?]\+|\{|\)[*+]""").containsMatchIn(withoutClasses)
    }
}
