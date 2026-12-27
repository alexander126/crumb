package dev.crumb.core

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.CancellationException

/** One report that keeps failing must not hold back the reports queued behind it. */
class CrumbFailingReportUploadTest {
    private val root = Files.createTempDirectory("crumb-failing-report-").toFile()
    private val settings = CrumbUploadSettings("synthetic-failing-key", "https://ingestion.example.invalid")
    private val queue =
        CrumbReportQueue(root, CrumbQueueOwnerFingerprint.from(settings.projectKey, settings.ingestionUrl))
    private val transport = FailingReportTransport()

    @After
    fun removeFiles() {
        root.deleteRecursively()
    }

    @Test
    fun deliversTheOtherReportsPastOneThatFails() {
        val cases = listOf("init" to 500, "init" to 502, "artifact" to 403, "artifact" to 500, "complete" to 500)
        for ((operation, status) in cases) {
            val reportIds = enqueue(5)
            transport.completed.clear()
            transport.fail(reportIds.take(1), operation) { CrumbUploadHttpResponse(status) }

            val result = worker().runPass()

            assertEquals(CrumbUploadPassResult(4, 1, shouldRetry = true, wasCancelled = false), result)
            assertEquals(reportIds.drop(1), transport.completed)
            queue.reports().single().also { retained ->
                assertEquals(reportIds.first(), retained.reportId)
                assertEquals(CrumbQueuedReportState.FAILED, retained.state)
                assertEquals(1, retained.attemptCount)
                assertEquals("$operation.http_$status", retained.lastError)
            }

            transport.failures.clear()
            assertEquals(
                CrumbUploadPassResult(1, 0, shouldRetry = false, wasCancelled = false),
                worker().runPass(),
            )
        }
    }

    @Test
    fun aConnectionWideFailureEndsThePassAfterOneRequest() {
        val failures = listOf<() -> CrumbUploadHttpResponse>({ throw IOException("offline") }) +
            listOf(408, 425, 429, 503).map { status -> { CrumbUploadHttpResponse(status) } }
        for (failure in failures) {
            val reportIds = enqueue(5)
            transport.initialized.clear()
            transport.fail(reportIds, "init", failure)

            val result = worker().runPass()

            assertTrue(result.shouldRetry)
            assertEquals(5, result.remainingReportCount)
            assertEquals(reportIds.take(1), transport.initialized)
            assertEquals(listOf(1, 0, 0, 0, 0), queue.reports().map { it.attemptCount })
            reportIds.forEach(queue::remove)
        }
    }

    @Test
    fun aServerRejectingEveryReportReceivesAFewRequestsPerPass() {
        val reportIds = enqueue(10)
        transport.fail(reportIds, "init") { CrumbUploadHttpResponse(500) }
        val worker = worker()

        for (pass in 1..4) {
            val result = worker.runPass()
            assertTrue(result.shouldRetry)
            assertEquals(10, result.remainingReportCount)
            assertEquals(pass * 3, transport.initialized.size)
        }
        // Each pass took the reports with the fewest attempts, oldest first.
        assertEquals(reportIds + reportIds.take(2), transport.initialized)
    }

    @Test
    fun moreFailingReportsThanOnePassToleratesCannotBlockTheRest() {
        val reportIds = enqueue(12)
        transport.fail(reportIds.take(7), "init") { CrumbUploadHttpResponse(500) }

        // A new worker each time: the order comes from the durable attempt count.
        val delivered = List(3) { worker().runPass().uploadedReportCount }

        assertEquals(listOf(0, 0, 5), delivered)
        assertEquals(reportIds.drop(7), transport.completed)
        assertEquals(reportIds.take(7), queue.reports().map { it.reportId })
    }

    @Test
    fun aReportThatAlwaysLosesItsConnectionOnlyHoldsBackOnePass() {
        val reportIds = enqueue(4)
        transport.fail(reportIds.take(1), "artifact") { throw IOException("connection lost") }
        val worker = worker()

        assertEquals(0, worker.runPass().uploadedReportCount)

        assertEquals(CrumbUploadPassResult(3, 1, shouldRetry = true, wasCancelled = false), worker.runPass())
    }

    @Test
    fun cancellingAfterASkippedReportKeepsEveryRemainingReport() {
        val reportIds = enqueue(4)
        transport.fail(reportIds.take(1), "init") { CrumbUploadHttpResponse(500) }
        transport.fail(listOf(reportIds[2]), "init") { throw CancellationException() }

        val result = worker().runPass()

        assertTrue(result.wasCancelled)
        assertEquals(1, result.uploadedReportCount)
        assertEquals(3, result.remainingReportCount)
        val retained = queue.reports()
        assertEquals(
            listOf(CrumbQueuedReportState.FAILED, CrumbQueuedReportState.PENDING, CrumbQueuedReportState.PENDING),
            retained.map { it.state },
        )
        assertEquals(listOf(1, 1, 0), retained.map { it.attemptCount })
        assertFalse(retained.any { it.reportId == reportIds[1] })
    }

    private fun worker() = CrumbReportUploadWorker(queue, settings, transport)

    private fun enqueue(count: Int): List<String> = List(count) { index ->
        val reportId = "rpt_Failing" + index.toString().padStart(26, '0')
        val bytes = "synthetic masked screenshot".toByteArray()
        val sha256 = MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }
        val manifest = CrumbArtifactManifest(
            "art_0123456789ABCDEF", "screenshot", "image/png", bytes.size.toLong(), sha256, "masked",
            "upl_0123456789ABCDEF",
        )
        val envelope = """{"schema_version":"1.0","report_id":"$reportId","artifacts":[{"id":"${manifest.id}","kind":"screenshot","mime_type":"image/png","byte_size":${bytes.size},"sha256":"$sha256","redaction_state":"masked","upload_id":"${manifest.uploadId}"}]}"""
        queue.enqueue(
            CrumbSerializedReportEnvelope(reportId, 1_700_000_000_000 + index, envelope),
            listOf(CrumbQueueArtifact(manifest, bytes)),
        )
        reportId
    }

    private class FailingReportTransport : CrumbUploadTransport {
        val failures = HashMap<String, () -> CrumbUploadHttpResponse>()
        val initialized = ArrayList<String>()
        val completed = ArrayList<String>()

        fun fail(reportIds: List<String>, operation: String, failure: () -> CrumbUploadHttpResponse) {
            for (reportId in reportIds) failures["$operation:$reportId"] = failure
        }

        override fun send(request: CrumbUploadHttpRequest): CrumbUploadHttpResponse {
            if (request.method == "PUT") {
                val reportId = request.url.substringAfterLast('/')
                return failures["artifact:$reportId"]?.invoke() ?: CrumbUploadHttpResponse(200)
            }
            // The key is "<report_id>:<operation>".
            val (reportId, operation) = request.headers.getValue("Idempotency-Key").split(':')
            if (operation == "init") initialized.add(reportId)
            failures["$operation:$reportId"]?.let { return it() }
            if (operation == "init") {
                return CrumbUploadHttpResponse(
                    201,
                    """{"report_id":"$reportId","status":"initialized","artifacts":[{"id":"art_0123456789ABCDEF","upload_id":"upl_0123456789ABCDEF","method":"PUT","url":"https://objects.example.invalid/$reportId","headers":{}}]}""".toByteArray(),
                )
            }
            completed.add(reportId)
            return CrumbUploadHttpResponse(200, """{"status":"accepted"}""".toByteArray())
        }
    }
}
