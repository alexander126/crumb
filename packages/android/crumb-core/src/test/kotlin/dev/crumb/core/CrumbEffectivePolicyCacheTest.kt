package dev.crumb.core

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlin.random.Random

/**
 * [Crumb] remembers the evaluated policy. Every test here reads the settings
 * before the event it is about, so a remembered result exists and a stale one
 * would be returned.
 */
class CrumbEffectivePolicyCacheTest {
    private val start = 2_000_000_000_000L
    private val policyUrl = "https://policy.example.invalid/sdk/v1/policy"

    @Volatile
    private var now = start

    @Before
    fun setUp() = reset()

    @After
    fun tearDown() = Crumb.resetForTesting()

    private fun reset() {
        Crumb.resetForTesting()
        Crumb.clock = { now }
    }

    @Test
    fun readingSettingsDoesNotEvaluateTheContextAgain() {
        val values = (0 until 16).associate { "key_$it" to "checkout flow variant ".repeat(22) }
        val configuration = configuration(url = null, context = CrumbCustomContextOptions(values, values.keys))
        Crumb.start(configuration)
        assertEquals(16, Crumb.reportSettings().customContext.size)

        fun evaluate() = repeat(100) {
            CrumbPolicyEvaluator.effective(configuration, null, CrumbPolicyStatus.NOT_CONFIGURED)
        }
        evaluate()
        val evaluations = System.nanoTime().let { evaluate(); System.nanoTime() - it }
        // Evaluating on every read costs about 25 times the reference.
        val reads = System.nanoTime().let {
            repeat(2_500) { Crumb.reportSettings() }
            System.nanoTime() - it
        }
        assertTrue("$reads ns for 2500 reads, $evaluations ns for 100 evaluations", reads < evaluations)
    }

    @Test
    fun expiryTakesEffectOnTheNextReadInBothClockDirections() {
        Crumb.start(configuration())
        assertTrue(Crumb.applyWorkspacePolicy(policy(1, expiresIn = 60_000), CrumbPolicySource.FRESH))
        assertOpen(CrumbPolicyStatus.FRESH)

        now = start + 59_999
        assertOpen(CrumbPolicyStatus.FRESH)
        now = start + 60_000
        assertClosed(CrumbPolicyStatus.EXPIRED)
        now = start + 59_000
        assertOpen(CrumbPolicyStatus.FRESH)
        now = start + 3_600_000
        assertClosed(CrumbPolicyStatus.EXPIRED)
        // A policy carries no lower bound, so an earlier clock keeps it valid.
        now = start - 3_600_000
        assertOpen(CrumbPolicyStatus.FRESH)
    }

    @Test
    fun aStricterPolicyTakesEffectOnTheNextRead() {
        Crumb.start(configuration())
        assertTrue(Crumb.applyWorkspacePolicy(policy(1), CrumbPolicySource.FRESH))
        assertOpen(CrumbPolicyStatus.FRESH)

        // Same version and status: only the policy itself differs.
        val stricter = policy(1, disabled = setOf(CrumbEvidenceCategory.LOGS, CrumbEvidenceCategory.CUSTOM_CONTEXT))
        assertTrue(Crumb.applyWorkspacePolicy(stricter, CrumbPolicySource.FRESH))
        assertFalse(Crumb.canCollectLogs())
        assertFalse(CrumbEvidenceCategory.LOGS in Crumb.reportSettings().evidence)
        assertTrue(Crumb.reportSettings().customContext.isEmpty())

        assertTrue(Crumb.applyWorkspacePolicy(policy(2, allowed = setOf("plan")), CrumbPolicySource.CACHED))
        assertEquals(mapOf("plan" to "trial"), Crumb.reportSettings().customContext)
        assertEquals(CrumbPolicyStatus.CACHED, Crumb.reportSettings().policyStatus)

        // A refused policy changes nothing.
        assertFalse(Crumb.applyWorkspacePolicy(policy(1), CrumbPolicySource.FRESH))
        assertEquals(mapOf("plan" to "trial"), Crumb.reportSettings().customContext)
    }

    @Test
    fun fetchStartAndUnavailabilityTakeEffectOnTheNextRead() {
        Crumb.start(configuration())
        assertClosed(CrumbPolicyStatus.NOT_FETCHED)
        Crumb.beginWorkspacePolicyFetch()
        assertClosed(CrumbPolicyStatus.FETCHING)
        Crumb.markWorkspacePolicyUnavailable()
        assertClosed(CrumbPolicyStatus.UNAVAILABLE)

        assertTrue(Crumb.applyWorkspacePolicy(policy(1, expiresIn = 60_000), CrumbPolicySource.FRESH))
        assertOpen(CrumbPolicyStatus.FRESH)
        Crumb.beginWorkspacePolicyFetch()
        assertOpen(CrumbPolicyStatus.CACHED)
        // A policy that is still valid survives a failed fetch.
        Crumb.markWorkspacePolicyUnavailable()
        assertOpen(CrumbPolicyStatus.CACHED)

        now = start + 61_000
        assertClosed(CrumbPolicyStatus.EXPIRED)
        Crumb.markWorkspacePolicyUnavailable()
        assertClosed(CrumbPolicyStatus.UNAVAILABLE)
        // The policy was dropped, so a clock set back does not revive it.
        now = start
        assertClosed(CrumbPolicyStatus.UNAVAILABLE)
    }

    @Test
    fun aRestartDoesNotSeeTheEarlierEvaluation() {
        Crumb.start(configuration())
        assertTrue(Crumb.applyWorkspacePolicy(policy(1), CrumbPolicySource.FRESH))
        assertOpen(CrumbPolicyStatus.FRESH)

        reset()
        assertThrows(IllegalStateException::class.java) { Crumb.reportSettings() }
        Crumb.start(configuration())
        assertClosed(CrumbPolicyStatus.NOT_FETCHED)

        for (category in listOf(CrumbEvidenceCategory.LOGS, CrumbEvidenceCategory.PERFORMANCE)) {
            reset()
            Crumb.start(configuration(url = null, evidence = setOf(category)))
            assertEquals(setOf(category), Crumb.reportSettings().evidence)
        }
    }

    /** The returned collections are read-only types over instances that may be mutable. */
    @Test
    fun changingReturnedCollectionsDoesNotReachLaterReads() {
        Crumb.start(configuration())
        val restricted = policy(1, disabled = setOf(CrumbEvidenceCategory.LOGS), allowed = setOf("plan"))
        assertTrue(Crumb.applyWorkspacePolicy(restricted, CrumbPolicySource.FRESH))
        val settings = Crumb.reportSettings()

        @Suppress("UNCHECKED_CAST")
        runCatching { (settings.evidence as MutableSet<CrumbEvidenceCategory>).add(CrumbEvidenceCategory.LOGS) }
        @Suppress("UNCHECKED_CAST")
        runCatching { (settings.customContext as MutableMap<String, String>)["session"] = "unsanitized" }
        @Suppress("UNCHECKED_CAST")
        runCatching { (settings.reporter.visibleFields as MutableSet<CrumbReporterField>).clear() }

        assertFalse(Crumb.canCollectLogs())
        assertFalse(CrumbEvidenceCategory.LOGS in Crumb.reportSettings().evidence)
        assertEquals(mapOf("plan" to "trial"), Crumb.reportSettings().customContext)
        assertTrue(CrumbReporterField.DESCRIPTION in Crumb.reportSettings().reporter.visibleFields)
    }

    @Test
    fun changingTheSuppliedPolicySetsDoesNotWidenTheAppliedPolicy() {
        val disabled = mutableSetOf(CrumbEvidenceCategory.LOGS)
        val allowed = mutableSetOf("plan")
        Crumb.start(configuration())
        assertTrue(Crumb.applyWorkspacePolicy(policy(1, disabled = disabled, allowed = allowed), CrumbPolicySource.FRESH))

        disabled.clear()
        allowed.add("tier")
        // Forces a new evaluation of the same policy.
        Crumb.beginWorkspacePolicyFetch()

        assertFalse(Crumb.canCollectLogs())
        assertEquals(mapOf("plan" to "trial"), Crumb.reportSettings().customContext)
    }

    /**
     * Compares each read with an evaluation that remembers nothing, over random
     * policy events and clock movements.
     */
    @Test
    fun randomEventsMatchAFreshEvaluation() {
        for (seed in 0 until 40) {
            val random = Random(seed)
            now = start
            reset()
            var configuration = randomConfiguration(random)
            Crumb.start(configuration)
            var current: CrumbWorkspacePolicy? = null
            var status = CrumbPolicyStatus.NOT_FETCHED
            var highest = 0

            repeat(300) { step ->
                val remote = configuration.workspacePolicy.url != null
                when (random.nextInt(12)) {
                    in 0..3 -> now += random.nextLong(-90_000, 90_001)
                    // Exactly at, just before or just after the expiry.
                    4 -> current?.let { now = it.expiresAtMillis + random.nextLong(-1, 2) }
                    in 5..7 -> {
                        val next = CrumbWorkspacePolicy(
                            version = maxOf(1, highest + random.nextInt(-1, 2)),
                            expiresAtMillis = now + random.nextLong(-10_000, 120_000),
                            disabledEvidence = randomSubset(CrumbEvidenceCategory.entries, random),
                            hiddenReporterFields =
                                if (random.nextBoolean()) setOf(CrumbReporterField.CATEGORY) else emptySet(),
                            allowedContextKeys = randomSubset(listOf("plan", "tier", "email", "other"), random),
                        )
                        val fresh = random.nextBoolean()
                        val accepted = remote && next.expiresAtMillis > now && next.version >= highest
                        assertEquals(
                            accepted,
                            Crumb.applyWorkspacePolicy(
                                next,
                                if (fresh) CrumbPolicySource.FRESH else CrumbPolicySource.CACHED,
                            ),
                        )
                        if (accepted) {
                            current = next
                            highest = next.version
                            status = if (fresh) CrumbPolicyStatus.FRESH else CrumbPolicyStatus.CACHED
                        }
                    }
                    8 -> {
                        Crumb.beginWorkspacePolicyFetch()
                        if (remote) {
                            status = if (current?.let { it.expiresAtMillis > now } == true) {
                                CrumbPolicyStatus.CACHED
                            } else {
                                CrumbPolicyStatus.FETCHING
                            }
                        }
                    }
                    9 -> {
                        Crumb.markWorkspacePolicyUnavailable()
                        if (remote && current?.let { it.expiresAtMillis > now } != true) {
                            current = null
                            status = CrumbPolicyStatus.UNAVAILABLE
                        }
                    }
                    10 -> if (random.nextInt(4) == 0) {
                        reset()
                        configuration = randomConfiguration(random)
                        Crumb.start(configuration)
                        current = null
                        status = CrumbPolicyStatus.NOT_FETCHED
                        highest = 0
                    }
                }

                val expired = current?.let { it.expiresAtMillis <= now } == true
                val expected = CrumbPolicyEvaluator.effective(
                    configuration = configuration,
                    workspacePolicy = current,
                    status = if (expired) CrumbPolicyStatus.EXPIRED else status,
                    nowMillis = now,
                )
                val settings = Crumb.reportSettings()
                val message = "seed $seed step $step"
                assertEquals(message, expected.evidence, settings.evidence)
                assertEquals(message, expected.reporterFields, settings.reporter.visibleFields)
                assertEquals(message, expected.customContext, settings.customContext)
                assertEquals(message, expected.status, settings.policyStatus)
                assertEquals(message, expected.workspacePolicyVersion, settings.workspacePolicyVersion)
                assertEquals(message, CrumbEvidenceCategory.LOGS in expected.evidence, Crumb.canCollectLogs())
            }
        }
    }

    /**
     * Odd versions disable logs, so a read that mixes two policies, or one that
     * returns an older policy than an earlier read did, is visible.
     */
    @Test
    fun concurrentReadsNeverSeeAnEarlierPolicy() {
        Crumb.start(configuration())
        Crumb.applyWorkspacePolicy(policy(1, disabled = setOf(CrumbEvidenceCategory.LOGS)), CrumbPolicySource.FRESH)
        val failures = AtomicInteger()
        List(5) { worker ->
            thread {
                var last = 0
                for (step in 2..2_000) {
                    if (worker == 0) {
                        val disabled = if (step % 2 == 1) setOf(CrumbEvidenceCategory.LOGS) else emptySet()
                        Crumb.applyWorkspacePolicy(policy(step, disabled = disabled), CrumbPolicySource.FRESH)
                        last = step
                    }
                    val settings = Crumb.reportSettings()
                    val version = settings.workspacePolicyVersion ?: -1
                    val logs = CrumbEvidenceCategory.LOGS in settings.evidence
                    if (version < last || logs != (version % 2 == 0)) failures.incrementAndGet()
                    last = version
                }
            }
        }.forEach(Thread::join)
        assertEquals(0, failures.get())
    }

    private fun assertOpen(status: CrumbPolicyStatus) {
        val settings = Crumb.reportSettings()
        assertEquals(status, settings.policyStatus)
        assertTrue(CrumbEvidenceCategory.LOGS in settings.evidence)
        assertTrue(Crumb.canCollectLogs())
        assertEquals(mapOf("plan" to "trial", "tier" to "gold"), settings.customContext)
    }

    private fun assertClosed(status: CrumbPolicyStatus) {
        val settings = Crumb.reportSettings()
        assertEquals(status, settings.policyStatus)
        assertTrue(settings.evidence.isEmpty())
        assertFalse(Crumb.canCollectLogs())
        assertTrue(settings.customContext.isEmpty())
        assertEquals(setOf(CrumbReporterField.DESCRIPTION), settings.reporter.visibleFields)
        assertNull(settings.workspacePolicyVersion)
    }

    private fun policy(
        version: Int,
        expiresIn: Long = 3_600_000,
        disabled: Set<CrumbEvidenceCategory> = emptySet(),
        allowed: Set<String> = setOf("plan", "tier"),
    ) = CrumbWorkspacePolicy(
        version = version,
        expiresAtMillis = start + expiresIn,
        disabledEvidence = disabled,
        allowedContextKeys = allowed,
    )

    private fun configuration(
        url: String? = policyUrl,
        evidence: Set<CrumbEvidenceCategory> = CrumbEvidenceCategory.entries.toSet(),
        visibleFields: Set<CrumbReporterField> = CrumbReporterField.entries.toSet(),
        context: CrumbCustomContextOptions = CrumbCustomContextOptions(
            values = mapOf("plan" to "trial", "tier" to "gold"),
            allowedKeys = setOf("plan", "tier"),
        ),
    ) = CrumbConfiguration(
        projectKey = "synthetic_policy_cache_key",
        environment = "test",
        release = CrumbRelease(appVersion = "1.0.0", nativeBuild = "1"),
        reporter = CrumbReporterOptions(visibleFields = visibleFields),
        evidence = evidence,
        customContext = context,
        workspacePolicy = CrumbWorkspacePolicyOptions(url),
    )

    private fun randomConfiguration(random: Random): CrumbConfiguration {
        val values = mapOf("plan" to "trial", "tier" to "user@example.invalid", "email" to "hidden", "other" to "x")
        return configuration(
            url = if (random.nextInt(4) == 0) null else policyUrl,
            evidence = randomSubset(CrumbEvidenceCategory.entries, random) + CrumbEvidenceCategory.LOGS,
            visibleFields = if (random.nextBoolean()) {
                CrumbReporterField.entries.toSet()
            } else {
                setOf(CrumbReporterField.DESCRIPTION)
            },
            context = CrumbCustomContextOptions(values, randomSubset(values.keys.toList(), random)),
        )
    }

    private fun <T> randomSubset(values: List<T>, random: Random): Set<T> =
        values.filter { random.nextInt(3) > 0 }.toSet()
}
