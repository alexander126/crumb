package dev.crumb.demo

import androidx.test.ext.junit.runners.AndroidJUnit4
import dev.crumb.core.CrumbFailureText
import dev.crumb.core.CrumbInternalApi
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.Random

/** Android's regex engine differs from the JVM's, so the email rule is also checked on a device. */
@OptIn(CrumbInternalApi::class)
@RunWith(AndroidJUnit4::class)
class CrumbEmailRedactionDeviceTest {
    @Test
    fun redactsAddressesInsideAndAfterVeryLongTokens() {
        for (size in listOf(400_000, 1_200_000)) {
            val letters = "a".repeat(size)
            val encoded = "a.b%".repeat(size / 4)
            listOf(
                letters to letters,
                encoded to encoded,
                "$letters@example.test" to "[REDACTED_EMAIL]",
                "$encoded@example.test" to "[REDACTED_EMAIL]",
                "a@b.$letters" to "[REDACTED_EMAIL]",
                "a@b.${letters}1" to "a@b.${letters}1",
            ).forEach { (token, expected) ->
                // Not assertEquals: a failure would print the whole token.
                assertTrue(
                    "${token.take(8)} $size",
                    CrumbFailureText.redactEmails("$token me@example.test") == "$expected [REDACTED_EMAIL]",
                )
            }
        }
    }

    @Test
    fun redactsExactlyWhatTheBacktrackingRuleRedacted() {
        val backtracking = Regex("(?i)\\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}\\b")
        val random = Random(7)
        listOf("abZ1.@-_%+ /,", "aB.@-", "a.@\u00e9\u0301\u017f\u212a", "co.@-_%+", "co.@").forEach { alphabet ->
            repeat(20_000) {
                val raw = String(CharArray(1 + random.nextInt(24)) { alphabet[random.nextInt(alphabet.length)] })
                assertEquals(raw, raw.replace(backtracking, "[REDACTED_EMAIL]"), CrumbFailureText.redactEmails(raw))
            }
        }
    }
}
