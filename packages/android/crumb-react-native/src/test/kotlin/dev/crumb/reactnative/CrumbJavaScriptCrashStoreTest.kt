package dev.crumb.reactnative

import dev.crumb.core.*

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class CrumbJavaScriptCrashStoreTest {
    @Test
    fun freezesNativeDefaultsWhenJavaScriptOnlyProvidesBundleIdentity() {
        val root = temporaryRoot()
        try {
            val payload = JSONObject(recordJson(source = "javascript", kind = "exception"))
                .put("release", JSONObject().put("bundle_version", "embedded-build"))
            assertTrue(CrumbJavaScriptCrashStore(root).record(payload.toString(), null, true, CrumbRelease("1.2.3", "42", "native-fallback")))
            val record = CrumbJavaScriptCrashStore(root).records().single()
            assertEquals("1.2.3", record.release.appVersion)
            assertEquals("42", record.release.nativeBuild)
            assertEquals("embedded-build", record.release.bundleVersion)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun deduplicatesNativeTerminationWrapperWithoutLosingJavaScriptCause() {
        val root = temporaryRoot()
        try {
            val store = CrumbJavaScriptCrashStore(root)

            assertTrue(store.record(recordJson(source = "javascript", kind = "exception")))
            assertTrue(
                store.record(
                    recordJson(
                        source = "native_termination_wrapper",
                        kind = "native_termination_wrapper",
                    ),
                ),
            )

            val record = store.records().single()
            assertEquals("javascript", record.source)
            assertEquals("exception", record.kind)
            assertEquals("TypeError", record.type)
            assertEquals("JS exploded", record.message)
            assertTrue(record.stack?.contains("bundle.js") == true)
            assertTrue(record.isFatal)
            assertTrue(record.nativeTerminationWrapperObserved)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun sanitizesCrashFieldsAndNeverStoresUnallowlistedContext() {
        val root = temporaryRoot()
        try {
            val store = CrumbJavaScriptCrashStore(root)
            assertTrue(
                store.record(
                    recordJson(
                        kind = "unhandled_rejection",
                        message = "Bearer secret-value user@example.invalid",
                    ),
                ),
            )

            val record = store.records().single()
            assertTrue(record.message.contains("[REDACTED]"))
            assertTrue(record.message.contains("[REDACTED_EMAIL]"))
            assertEquals(mapOf("account_tier" to "trial"), record.context)
            assertEquals(1, record.breadcrumbs.size)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun rejectsNewRecordsAtTheBoundWithoutEvictingExistingOccurrences() {
        val root = temporaryRoot()
        try {
            val store = CrumbJavaScriptCrashStore(
                root,
                CrumbJavaScriptCrashStoreLimits(
                    maximumRecords = 1,
                    maximumTotalBytes = 65_536,
                    maximumRecordBytes = 65_536,
                    maximumBreadcrumbs = 8,
                    maximumBreadcrumbBytes = 4_096,
                ),
            )
            assertTrue(store.record(recordJson(recordId = "jsc_AAAAAAAAAAAAAAAA", fingerprint = "aaaaaaaaaaaaaaaa")))
            assertFalse(store.record(recordJson(recordId = "jsc_BBBBBBBBBBBBBBBB", fingerprint = "bbbbbbbbbbbbbbbb")))
            assertEquals(listOf("jsc_AAAAAAAAAAAAAAAA"), store.records().map { it.recordId })
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun skipsCorruptFilesAndRecoversValidOccurrences() {
        val root = temporaryRoot()
        try {
            File(root, "jsc_corruptcorruptcorrupt.json").writeText("not-json")
            val store = CrumbJavaScriptCrashStore(root)
            assertTrue(store.record(recordJson()))

            assertEquals(1, store.records().size)
            assertFalse(File(root, "jsc_corruptcorruptcorrupt.json").exists())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun persistsFailureContextAndKeepsTheOriginalProcessWhenDeduplicating() {
        val root = temporaryRoot()
        try {
            val context = failureContext()
            assertTrue(CrumbJavaScriptCrashStore(root).record(recordJson(), context))
            val reopened = CrumbJavaScriptCrashStore(root)
            assertTrue(reopened.record(recordJson(source = "native_termination_wrapper", kind = "native_termination_wrapper")))
            val crash = reopened.records().single()
            assertEquals(context.encode().toString(), crash.failureContext?.encode()?.toString())
            val diagnostics = requireNotNull(crash.failureContext).diagnostics()
            assertEquals(777, diagnostics.processId)
            assertEquals(context.capturedAtMillis, diagnostics.capturedAtMillis)
            assertEquals(12_000_000L, diagnostics.residentMemoryBytes)
            assertEquals("react_native_javascript_failure", diagnostics.location)
            assertEquals("wifi", diagnostics.network.transport)
        } finally { root.deleteRecursively() }
    }

    @Test
    fun optionalContextCannotDisplaceTheCrashAndMalformedContextDoesNotDeleteIt() {
        val root = temporaryRoot()
        try {
            val json = recordJson()
            val store = CrumbJavaScriptCrashStore(root, CrumbJavaScriptCrashStoreLimits(maximumRecordBytes = json.toByteArray().size))
            assertTrue(store.record(json, failureContext()))
            assertEquals(1, store.records().size)
            assertTrue(requireNotNull(root.listFiles()).single().length() <= json.toByteArray().size)
            val file = requireNotNull(root.listFiles()).single()
            val value = org.json.JSONObject(file.readText()).put("failure_context", org.json.JSONObject().put("process_id", "invalid"))
            file.writeText(value.toString())
            assertEquals(1, store.records().size)
            assertEquals(null, store.records().single().failureContext)
        } finally { root.deleteRecursively() }
    }

    @Test
    fun ignoresJavaScriptInjectedContextAndDropsDisabledBreadcrumbsBeforePersistence() {
        val root = temporaryRoot()
        try {
            val store = CrumbJavaScriptCrashStore(root)
            assertTrue(store.record(recordJson(), failureContext()))
            val saved = requireNotNull(root.listFiles()).single().readText()
            assertTrue(store.remove(store.records().single().recordId))
            assertTrue(store.record(saved, null, includeBreadcrumbs = false))
            assertEquals(null, store.records().single().failureContext)
            assertTrue(store.records().single().breadcrumbs.isEmpty())
        } finally { root.deleteRecursively() }
    }

    @Test
    fun totalStoreBudgetDropsOnlyTheIncomingOptionalSnapshot() {
        val root = temporaryRoot()
        try {
            assertTrue(CrumbJavaScriptCrashStore(root).record(recordJson(), failureContext()))
            val existingBytes = requireNotNull(root.listFiles()).single().length()
            val json = recordJson(recordId = "jsc_AAAAAAAAAAAAAAAA", fingerprint = "aaaaaaaaaaaaaaaa")
            val budget = existingBytes + json.toByteArray().size
            val store = CrumbJavaScriptCrashStore(root, CrumbJavaScriptCrashStoreLimits(
                maximumTotalBytes = budget, maximumRecordBytes = budget.toInt()))
            assertTrue(store.record(json, failureContext()))
            assertEquals(2, store.records().size)
            assertTrue(store.records().single { it.recordId == "jsc_0123456789ABCDEF" }.failureContext != null)
            assertEquals(null, store.records().single { it.recordId == "jsc_AAAAAAAAAAAAAAAA" }.failureContext)
        } finally { root.deleteRecursively() }
    }

    @Test fun stacksSurviveRestartAndAreDroppedBeforeMetricsAtTheRecordLimit() {
        val root = kotlin.io.path.createTempDirectory("crumb-stacks").toFile()
        try {
            val store = CrumbJavaScriptCrashStore(root)
            assertTrue(store.record(recordJson(), failureContext()))
            val metricsBytes = root.listFiles()!!.single().length().toInt()
            assertTrue(store.remove("jsc_0123456789ABCDEF"))
            val stacks = CrumbStackTraceDiagnostic(CrumbStackTraceCaptureStatus.CAPTURED, "managed_threads",
                listOf(CrumbThreadStackDiagnostic(1, "main", "waiting", listOf("Synthetic.run(File.kt:1)"))), false, null)
            val rendering = """{"source":"android_frame_metrics","sample_count":100,"slow_frame_count":2,"mean_frame_ms":17,"max_frame_ms":60,"gpu_sample_count":0,"last_frame_age_ms":20}"""
            val context = failureContext().copy(stacks = stacks, rendering = rendering)
            assertTrue(store.record(recordJson(), context))
            assertEquals(stacks, CrumbJavaScriptCrashStore(root).records().single().failureContext?.stacks)
            assertEquals(100, JSONObject(requireNotNull(CrumbJavaScriptCrashStore(root).records().single().failureContext?.rendering)).getInt("sample_count"))
            assertTrue(store.remove("jsc_0123456789ABCDEF"))
            val limited = CrumbJavaScriptCrashStore(root, CrumbJavaScriptCrashStoreLimits(maximumRecordBytes = metricsBytes))
            assertTrue(limited.record(recordJson(), context))
            assertEquals(null, limited.records().single().failureContext?.stacks)
            assertEquals(777, limited.records().single().failureContext?.processId)
            assertTrue(limited.records().single().stack != null)
        } finally { root.deleteRecursively() }
    }

    /**
     * `record` runs on the JavaScript thread, so it must not pay to sanitize every pending failure
     * the way `records()` does. The bound is relative: both run on the same store and machine.
     */
    @Test
    fun recordingDoesNotReloadEveryPendingFailure() {
        val root = temporaryRoot()
        try {
            val store = CrumbJavaScriptCrashStore(root)
            val message = "GET /v1/orders?page=3 status 200 token=abc123 ".repeat(80)
            repeat(49) { assertTrue(store.record(pendingJson(it, message = message))) }

            fun fastest(body: () -> Unit): Long = (0 until 5).minOf {
                val start = System.nanoTime()
                body()
                System.nanoTime() - start
            }
            val loadingAll = fastest { assertEquals(49, store.records().size) }
            val recording = fastest {
                assertTrue(store.record(pendingJson(49, message = message)))
                assertTrue(store.remove(pendingId(49)))
            }
            assertTrue("record took $recording ns, loading every record $loadingAll ns", recording < loadingAll / 3)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun recordingRemovesEveryKindOfCorruptFileSoNoneKeepsASlot() {
        val valid = pendingJson(1)
        val corrupt = mapOf(
            "truncated" to valid.take(valid.length / 2),
            "empty" to "",
            "schema" to valid.replace("\"1.0\"", "\"2.0\""),
            "record ID" to valid.replace(pendingId(1), "short"),
            "fingerprint" to valid.replace(pendingFingerprint(1), "not-hex"),
            "source" to valid.replace("\"source\": \"javascript\"", "\"source\": \"other\""),
            "kind" to valid.replace("\"exception\"", "\"other\""),
            "date" to valid.replace("2026-09-02T12:00:00Z", "yesterday"),
            "blank type" to valid.replace("\"TypeError\"", "\" \""),
            "blank message" to valid.replace("\"JS exploded\"", "\"\""),
            "control-only message" to valid.replace("\"JS exploded\"", "\" \\u0007\\u007f\\n\""),
        )
        corrupt.forEach { (name, contents) ->
            assertTrue(name, contents != valid)
            val root = temporaryRoot()
            try {
                val file = File(root, "${pendingId(1)}.json").apply { writeText(contents) }
                // The only slot is free again as soon as the corrupt file is gone.
                val store = CrumbJavaScriptCrashStore(root, CrumbJavaScriptCrashStoreLimits(maximumRecords = 1))
                assertTrue(name, store.record(pendingJson(2)))
                assertFalse(name, file.exists())
                assertEquals(name, listOf(pendingId(2)), store.records().map { it.recordId })
            } finally {
                root.deleteRecursively()
            }
        }
    }

    @Test
    fun mergesIntoOnlyTheMatchingRecordAmongManyAndSeesEditsFromAnotherStore() {
        val root = temporaryRoot()
        try {
            val store = CrumbJavaScriptCrashStore(root)
            val other = CrumbJavaScriptCrashStore(root)
            repeat(6) { assertTrue((if (it % 2 == 0) store else other).record(pendingJson(it))) }
            fun contents() = requireNotNull(root.listFiles()).associate { it.name to it.readText() }
            val before = contents()
            assertTrue(store.record(recordJson(
                recordId = "jsc_AAAAAAAAAAAAAAAA", fingerprint = pendingFingerprint(3).uppercase(),
                source = "native_termination_wrapper", kind = "native_termination_wrapper",
            )))
            val after = contents()
            assertEquals(before.keys, after.keys)
            assertEquals(setOf("${pendingId(3)}.json"), before.keys.filter { before[it] != after[it] }.toSet())
            assertTrue(store.records().single { it.recordId == pendingId(3) }.nativeTerminationWrapperObserved)

            // Nothing is remembered between calls: a record removed elsewhere is recorded anew.
            assertTrue(other.remove(pendingId(4)))
            assertTrue(store.record(pendingJson(7, fingerprint = pendingFingerprint(4))))
            assertTrue(store.records().any { it.recordId == pendingId(7) })
            assertEquals(6, store.records().size)
        } finally {
            root.deleteRecursively()
        }
    }

    private fun pendingId(index: Int) = "jsc_%032d".format(index)
    private fun pendingFingerprint(index: Int) = "%015xf".format(index)
    private fun pendingJson(
        index: Int,
        fingerprint: String = pendingFingerprint(index),
        message: String = "JS exploded",
    ) = recordJson(recordId = pendingId(index), fingerprint = fingerprint, message = message)

    private fun failureContext() = CrumbJavaScriptFailureContext(
        1_788_350_400_000, "SyntheticApp", 777, 0.0, 12_000_000, 12, "nominal", "reachable", "wifi", false, false,
        screenContext = """{"name":"Checkout","route":["Shop","Checkout"],"source":"react_navigation"}""",
    )

    private fun temporaryRoot(): File = Files.createTempDirectory("crumb-js-crash-tests-").toFile()

    private fun recordJson(
        recordId: String = "jsc_0123456789ABCDEF",
        fingerprint: String = "0123456789abcdef",
        source: String = "javascript",
        kind: String = "exception",
        message: String = "JS exploded",
    ): String = """
        {
          "schema_version": "1.0",
          "record_id": "$recordId",
          "fingerprint": "$fingerprint",
          "source": "$source",
          "kind": "$kind",
          "type": "TypeError",
          "message": "$message",
          "stack": "TypeError: JS exploded\\n    at screen (bundle.js:10:4)",
          "occurred_at": "2026-09-02T12:00:00Z",
          "release": {
            "app_version": "1.2.3",
            "native_build": "42",
            "bundle_version": "ota-17"
          },
          "breadcrumbs": [
            {
              "timestamp": "2026-09-02T11:59:59Z",
              "source": "react-native",
              "category": "javascript",
              "message": "checkout started"
            }
          ],
          "context": {
            "account_tier": "trial",
            "token": "should not persist"
          },
          "is_fatal": true,
          "native_termination_wrapper_observed": false
        }
    """.trimIndent()
}
