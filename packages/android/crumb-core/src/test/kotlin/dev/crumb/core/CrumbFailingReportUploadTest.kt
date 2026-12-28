package dev.crumb.core

import org.junit.After
import org.junit.Assert.assertEquals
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
            transport.requests.clear()
            transport.fail(reportIds.take(1), operation) { CrumbUploadHttpResponse(status) }

            assertEquals(0, worker().runPass().uploadedReportCount)
            assertEquals(reportIds.take(1), transport.sent("init"))
            // A new worker, as after an app restart: the order comes from the stored record.
            val second = worker().runPass()

            assertEquals(CrumbUploadPassResult(4, 1, shouldRetry = true, wasCancelled = false), second)
            assertEquals(reportIds.drop(1), transport.sent("complete") - reportIds.take(1).toSet())
            queue.reports().single().also { retained ->
                assertEquals(reportIds.first(), retained.reportId)
                assertEquals(CrumbQueuedReportState.FAILED, retained.state)
                assertEquals(2, retained.attemptCount)
                assertEquals("$operation.http_$status", retained.lastError)
            }

            transport.failures.clear()
            assertEquals(
                CrumbUploadPassResult(1, 0, shouldRetry = false, wasCancelled = false),
                worker().runPass(),
            )
        }
    }

    /**
     * Exact request sequence of a queue in which the server rejected no
     * particular report: strictly oldest first, whatever the attempt counts.
     */
    @Test
    fun staysOldestFirstWhenNoReportWasRejected() {
        val interruptions = listOf<(() -> CrumbUploadHttpResponse)?>(
            null,
            { throw CancellationException() },
            { throw IOException("offline") },
        ) + listOf(408, 425, 429, 503).map { status -> { CrumbUploadHttpResponse(status) } }
        for (interruption in interruptions) {
            val reportIds = enqueue(5)
            transport.requests.clear()
            val expected = ArrayList<String>()
            if (interruption != null) {
                transport.fail(reportIds, "init", interruption)
                repeat(2) {
                    assertEquals(0, worker().runPass().uploadedReportCount)
                    expected.add("init:${reportIds.first()}")
                }
                assertEquals(listOf(2, 0, 0, 0, 0), queue.reports().map { it.attemptCount })
                transport.failures.clear()
            }

            assertEquals(5, worker().runPass().uploadedReportCount)

            reportIds.flatMapTo(expected) { listOf("init:$it", "artifact:$it", "complete:$it") }
            assertEquals(expected, transport.requests)
        }
    }

    @Test
    fun aServerRejectingEveryReportReceivesOneRequestPerPass() {
        val reportIds = enqueue(3)
        transport.fail(reportIds, "init") { CrumbUploadHttpResponse(500) }
        val worker = worker()

        for (pass in 1..6) {
            val result = worker.runPass()
            assertTrue(result.shouldRetry)
            assertEquals(3, result.remainingReportCount)
            assertEquals(pass, transport.requests.size)
        }
        // Every report keeps being retried in turn.
        assertEquals(reportIds + reportIds, transport.sent("init"))
    }

    @Test
    fun severalFailingReportsAtTheHeadCannotBlockTheRest() {
        val reportIds = enqueue(8)
        transport.fail(reportIds.take(4), "init") { CrumbUploadHttpResponse(500) }

        val delivered = List(5) { worker().runPass().uploadedReportCount }

        assertEquals(listOf(0, 0, 0, 0, 4), delivered)
        assertEquals(reportIds.drop(4), transport.sent("complete"))
        assertEquals(reportIds.take(4), queue.reports().map { it.reportId })
    }

    @Test
    fun aRestartInTheMiddleOfARetryKeepsTwoFailingReportsFromBlocking() {
        val reportIds = enqueue(5)
        val failing = reportIds.take(2)
        transport.fail(failing, "init") { CrumbUploadHttpResponse(500) }
        repeat(2) { assertEquals(0, worker().runPass().uploadedReportCount) }
        // The process ends while the first report is being sent again.
        queue.markUploading(failing.first())

        val delivered = List(2) { worker().runPass().uploadedReportCount }

        // The interrupted report is pending again, so it goes first once more.
        assertEquals(listOf(0, 3), delivered)
        assertEquals(reportIds.drop(2), transport.sent("complete"))
        assertEquals(failing, queue.reports().map { it.reportId })
        transport.failures.clear()
        assertEquals(CrumbUploadPassResult(2, 0, shouldRetry = false, wasCancelled = false), worker().runPass())
    }

    @Test
    fun aPassSkipsAFailureOnlyRightAfterADelivery() {
        val ids = enqueue(7)
        transport.fail(listOf(ids[1], ids[3], ids[4]), "init") { CrumbUploadHttpResponse(500) }

        val result = worker().runPass()

        assertEquals(2, result.uploadedReportCount)
        assertTrue(result.shouldRetry)
        assertEquals(ids.take(5), transport.sent("init"))
        assertEquals(2, worker().runPass().uploadedReportCount)
        assertEquals(listOf(ids[0], ids[2], ids[5], ids[6]), transport.sent("complete"))
    }

    @Test
    fun aRejectedReportIsRetriedEvenWhenAnotherAlwaysLosesItsConnection() {
        val reportIds = enqueue(2)
        transport.fail(reportIds.take(1), "init") { CrumbUploadHttpResponse(500) }
        transport.fail(reportIds.drop(1), "artifact") { throw IOException("connection lost") }
        assertEquals(0, worker().runPass().uploadedReportCount)
        transport.failures.remove("init:${reportIds.first()}")

        val delivered = List(2) { worker().runPass().uploadedReportCount }

        assertEquals(listOf(0, 1), delivered)
        assertEquals(reportIds.take(1), transport.sent("complete"))
    }

    @Test
    fun cancellingAfterASkippedReportKeepsEveryRemainingReport() {
        val reportIds = enqueue(4)
        transport.fail(listOf(reportIds[1]), "init") { CrumbUploadHttpResponse(500) }
        transport.fail(listOf(reportIds[2]), "init") { throw CancellationException() }

        val result = worker().runPass()

        assertEquals(CrumbUploadPassResult(1, 3, shouldRetry = true, wasCancelled = true), result)
        val retained = queue.reports()
        assertEquals(
            listOf(CrumbQueuedReportState.FAILED, CrumbQueuedReportState.PENDING, CrumbQueuedReportState.PENDING),
            retained.map { it.state },
        )
        assertEquals(listOf(1, 1, 0), retained.map { it.attemptCount })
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
        val requests = ArrayList<String>()

        fun sent(operation: String): List<String> =
            requests.filter { it.startsWith("$operation:") }.map { it.substringAfter(':') }

        fun fail(reportIds: List<String>, operation: String, failure: () -> CrumbUploadHttpResponse) {
            for (reportId in reportIds) failures["$operation:$reportId"] = failure
        }

        override fun send(request: CrumbUploadHttpRequest): CrumbUploadHttpResponse {
            if (request.method == "PUT") {
                val reportId = request.url.substringAfterLast('/')
                requests.add("artifact:$reportId")
                return failures["artifact:$reportId"]?.invoke() ?: CrumbUploadHttpResponse(200)
            }
            // The key is "<report_id>:<operation>".
            val (reportId, operation) = request.headers.getValue("Idempotency-Key").split(':')
            requests.add("$operation:$reportId")
            failures["$operation:$reportId"]?.let { return it() }
            if (operation == "init") {
                return CrumbUploadHttpResponse(
                    201,
                    """{"report_id":"$reportId","status":"initialized","artifacts":[{"id":"art_0123456789ABCDEF","upload_id":"upl_0123456789ABCDEF","method":"PUT","url":"https://objects.example.invalid/$reportId","headers":{}}]}""".toByteArray(),
                )
            }
            return CrumbUploadHttpResponse(200, """{"status":"accepted"}""".toByteArray())
        }
    }
}
