package dev.crumb.ui

import android.app.Activity
import android.app.Application
import android.os.Looper
import dev.crumb.core.Crumb
import dev.crumb.core.CrumbArtifactManifest
import dev.crumb.core.CrumbConfiguration
import dev.crumb.core.CrumbInvocation
import dev.crumb.core.CrumbQueueArtifact
import dev.crumb.core.CrumbQueuedReportState
import dev.crumb.core.CrumbRelease
import dev.crumb.core.CrumbReportQueue
import dev.crumb.core.CrumbReportUploadWorker
import dev.crumb.core.CrumbSerializedReportEnvelope
import dev.crumb.core.CrumbUploadHttpRequest
import dev.crumb.core.CrumbUploadHttpResponse
import dev.crumb.core.CrumbUploadOptions
import dev.crumb.core.CrumbUploadSettings
import dev.crumb.core.CrumbUploadTransport
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Requests made while the application moves between Activities, against a transport that counts them. */
@RunWith(RobolectricTestRunner::class)
class CrumbActivityChangeUploadTest {
    private lateinit var application: Application
    private lateinit var queue: CrumbReportQueue
    private lateinit var transport: CountingTransport
    private val reportId = "rpt_ActivityChangeAAAAAAAAAAAAAAAAAAA"
    private val rejectedId = "rpt_RejectedBBBBBBBBBBBBBBBBBBBBBBBBB"

    @Before
    fun installCountingWorker() {
        resetRuntime()
        application = RuntimeEnvironment.getApplication()
        Crumb.start(CrumbConfiguration(
            projectKey = "synthetic-activity-change-key", environment = "test",
            release = CrumbRelease(appVersion = "1", nativeBuild = "1"),
            invocation = setOf(CrumbInvocation.PROGRAMMATIC), evidence = emptySet(),
            upload = CrumbUploadOptions(ingestionUrl = "https://ingestion.example.invalid"),
        ))
        queue = CrumbReportQueue.from(application)
        queue.reports().forEach { queue.remove(it.reportId) }
        transport = CountingTransport()
        setCoordinatorField("application", application)
        setCoordinatorField("worker", CrumbReportUploadWorker::class.java.getDeclaredConstructor(
            CrumbReportQueue::class.java, CrumbUploadSettings::class.java, CrumbUploadTransport::class.java,
        ).newInstance(queue, checkNotNull(Crumb.uploadSettings()), transport))
    }

    @After
    fun stopDelivery() {
        CrumbUploadCoordinator.pause()
        awaitCondition { !running() }
        queue.reports().forEach { queue.remove(it.reportId) }
        resetRuntime()
    }

    @Test
    fun openingAnotherActivityDuringAnUploadSendsTheArtifactOnce() {
        enqueueWithArtifact()
        val first = launch()
        install(first)
        awaitPut(1)

        open(first)

        assertDeliveredByTheFirstUpload()
    }

    @Test
    fun anActivityChangeMoreOftenThanAnUploadTakesStillDelivers() {
        enqueueWithArtifact()
        var current = launch()
        install(current)
        // The upload needs three changes to pass before the server has it all.
        repeat(3) { change ->
            awaitCondition { transport.uploading || transport.puts.get() > change + 1 }
            current = open(current)
        }

        assertDeliveredByTheFirstUpload()
    }

    @Test
    fun returningFromAFinishedActivityKeepsTheUpload() {
        enqueueWithArtifact()
        val first = launch()
        install(first)
        awaitPut(1)
        val second = open(first)

        second.get().finish()
        second.pause()
        first.restart().start().resume()
        second.stop().destroy()

        assertDeliveredByTheFirstUpload()
    }

    @Test
    fun anActivityThatOnlyPausesTheOneBehindKeepsTheUpload() {
        enqueueWithArtifact()
        val behind = launch()
        install(behind)
        awaitPut(1)

        // A permission prompt belongs to another application: this one only pauses.
        behind.pause()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, transport.cancellations.get())
        behind.resume()

        assertDeliveredByTheFirstUpload()
    }

    @Test
    fun anActivityFinishedBeforeItStartsKeepsTheUpload() {
        enqueueWithArtifact()
        val first = launch()
        install(first)
        awaitPut(1)

        first.pause()
        Robolectric.buildActivity(Activity::class.java).create().destroy()
        first.resume()

        assertDeliveredByTheFirstUpload()
    }

    @Test
    fun recreationForAConfigurationChangeKeepsTheUpload() {
        enqueueWithArtifact()
        val host = launch()
        install(host)
        awaitPut(1)

        host.recreate()

        assertDeliveredByTheFirstUpload()
    }

    @Test
    fun leavingDuringAConfigurationChangeCancelsTheUpload() {
        enqueueWithArtifact()
        val host = launch()
        install(host)
        awaitPut(1)

        // Android stops the old instance for the change, but no replacement starts.
        markChangingConfigurations(host.get())
        host.pause().stop().destroy()

        assertCancelledAndPending()
    }

    @Test
    fun leavingRightAfterAConfigurationChangeCancelsTheUpload() {
        enqueueWithArtifact()
        val host = launch()
        install(host)
        awaitPut(1)

        host.recreate()
        host.pause().stop()

        assertCancelledAndPending()
    }

    @Test
    fun stoppingTheLastActivityCancelsAndReturningDelivers() {
        enqueueWithArtifact()
        val host = launch()
        install(host)
        awaitPut(1)

        host.pause().stop()
        assertCancelledAndPending()

        transport.finishUpload = true
        host.restart().start().resume()
        awaitCondition { queue.reports().isEmpty() }
        assertEquals(2, transport.puts.get())
        assertEquals(1, transport.completions.get())
    }

    @Test
    fun installingWithoutTheResumedActivityStillStopsWithIt() {
        enqueueWithArtifact()
        val host = launch()
        assertTrue(CrumbReporter.install(application))
        // Robolectric's process state is not foreground, so start delivery as install would.
        CrumbUploadCoordinator.resume(application)
        awaitPut(1)

        host.pause().stop()

        assertCancelledAndPending()
    }

    @Test
    fun destroyingTheLastActivityWithoutAStopCancelsTheUpload() {
        enqueueWithArtifact()
        val host = launch()
        install(host)
        awaitPut(1)

        host.pause().destroy()

        assertCancelledAndPending()
    }

    @Test
    fun oneOfTwoVisibleActivitiesStoppingKeepsTheUpload() {
        enqueueWithArtifact()
        val first = launch()
        install(first)
        val second = launch()
        awaitPut(1)

        second.pause().stop()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(0, transport.cancellations.get())

        first.pause().stop()
        assertCancelledAndPending()
    }

    @Test
    fun rejectedReportsAreResentAfterTheBackgroundButNotAfterAnActivityChange() {
        enqueue(rejectedId, null)
        var current = launch()
        install(current)
        awaitCondition { !running() && transport.rejections.get() == 1 }

        repeat(5) {
            current = open(current)
            awaitCondition { !running() }
        }
        assertEquals("an Activity change must not resend a rejected report", 1, transport.rejections.get())

        current.pause().stop()
        awaitCondition { !running() }
        current.restart().start().resume()
        awaitCondition { !running() && transport.rejections.get() > 1 }
        assertEquals(2, transport.rejections.get())
    }

    private fun launch(): ActivityController<Activity> =
        Robolectric.buildActivity(Activity::class.java).setup()

    /** Android's order: the old Activity pauses, the new one resumes, and only then the old one stops. */
    private fun open(from: ActivityController<Activity>): ActivityController<Activity> {
        from.pause()
        val next = launch()
        from.stop()
        shadowOf(Looper.getMainLooper()).idle()
        return next
    }

    private fun install(host: ActivityController<Activity>) =
        assertTrue(CrumbReporter.install(application, host.get()))

    private fun awaitPut(count: Int) = awaitCondition { transport.uploading && transport.puts.get() == count }

    private fun assertDeliveredByTheFirstUpload() {
        shadowOf(Looper.getMainLooper()).idle()
        transport.finishUpload = true
        awaitCondition { queue.reports().isEmpty() && !running() }
        assertEquals("the upload must not be cancelled", 0, transport.cancellations.get())
        assertEquals("the artifact must be sent once", 1, transport.puts.get())
        assertEquals(1, transport.completions.get())
    }

    private fun assertCancelledAndPending() {
        awaitCondition { !running() }
        assertEquals("the upload must be cancelled once", 1, transport.cancellations.get())
        assertEquals(1, transport.puts.get())
        assertEquals(0, transport.completions.get())
        assertEquals(CrumbQueuedReportState.PENDING, queue.reports().single().state)
    }

    private fun enqueueWithArtifact() {
        val bytes = ByteArray(2_048) { it.toByte() }
        enqueue(reportId, CrumbQueueArtifact(CrumbArtifactManifest(
            id = "art_ActivityChange01", kind = "screenshot", mimeType = "image/png",
            byteSize = bytes.size.toLong(),
            sha256 = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) },
            redactionState = "masked", uploadId = "upl_ActivityChange01",
        ), bytes))
    }

    private fun enqueue(id: String, artifact: CrumbQueueArtifact?) {
        val manifest = artifact?.manifest?.let {
            """{"id":"${it.id}","kind":"${it.kind}","mime_type":"${it.mimeType}","byte_size":${it.byteSize},""" +
                """"sha256":"${it.sha256}","redaction_state":"masked","upload_id":"${it.uploadId}"}"""
        }.orEmpty()
        queue.enqueue(CrumbSerializedReportEnvelope(id, 1_700_000_000_000,
            """{"schema_version":"1.0","report_id":"$id","artifacts":[$manifest]}"""), listOfNotNull(artifact))
    }

    /** What the framework sets on an Activity it is about to recreate. */
    private fun markChangingConfigurations(activity: Activity) =
        Activity::class.java.getDeclaredField("mChangingConfigurations").apply {
            isAccessible = true
        }.setBoolean(activity, true)

    private fun running() = CrumbUploadCoordinator::class.java.getDeclaredField("running").apply {
        isAccessible = true
    }.getBoolean(CrumbUploadCoordinator)

    private fun setCoordinatorField(name: String, value: Any?) =
        CrumbUploadCoordinator::class.java.getDeclaredField(name).apply {
            isAccessible = true
        }.set(CrumbUploadCoordinator, value)

    private fun resetRuntime() {
        CrumbReporter.resetForTesting()
        Crumb::class.java.declaredMethods.single { it.name.startsWith("resetForTesting") }.apply {
            isAccessible = true
        }.invoke(Crumb)
    }

    private fun awaitCondition(condition: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (!condition() && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(5)
        }
        assertTrue("Timed out: $transport", condition())
    }

    /** An artifact upload lasts until the test finishes it or the coordinator cancels it. */
    private inner class CountingTransport : CrumbUploadTransport {
        val puts = AtomicInteger()
        val completions = AtomicInteger()
        val cancellations = AtomicInteger()
        val rejections = AtomicInteger()
        @Volatile var finishUpload = false
        @Volatile var uploading = false

        override fun send(request: CrumbUploadHttpRequest): CrumbUploadHttpResponse = when {
            request.method == "PUT" -> upload()
            request.url.endsWith("/init") -> initialize(request)
            else -> {
                completions.incrementAndGet()
                CrumbUploadHttpResponse(200, """{"status":"accepted"}""".toByteArray())
            }
        }

        override fun cancel() {
            uploading = false
        }

        private fun upload(): CrumbUploadHttpResponse {
            uploading = true
            puts.incrementAndGet()
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
            while (uploading && !finishUpload && System.nanoTime() < deadline) Thread.sleep(2)
            if (!uploading) {
                cancellations.incrementAndGet()
                throw IOException("synthetic upload cancelled")
            }
            uploading = false
            return CrumbUploadHttpResponse(200)
        }

        private fun initialize(request: CrumbUploadHttpRequest): CrumbUploadHttpResponse {
            val envelope = JSONObject(String(checkNotNull(request.body))).getJSONObject("envelope")
            val id = envelope.getString("report_id")
            if (id == rejectedId) {
                rejections.incrementAndGet()
                return CrumbUploadHttpResponse(422)
            }
            val artifact = envelope.getJSONArray("artifacts").getJSONObject(0)
            return CrumbUploadHttpResponse(200, (
                """{"report_id":"$id","status":"initialized","artifacts":[{"id":"${artifact.getString("id")}",""" +
                    """"upload_id":"${artifact.getString("upload_id")}","method":"PUT",""" +
                    """"url":"https://storage.example.invalid/artifact","headers":{"content-type":"image/png"},""" +
                    """"expires_at":"2030-01-01T00:00:00.000Z"}]}"""
                ).toByteArray())
        }

        override fun toString() =
            "puts=$puts completions=$completions cancellations=$cancellations rejections=$rejections"
    }
}
