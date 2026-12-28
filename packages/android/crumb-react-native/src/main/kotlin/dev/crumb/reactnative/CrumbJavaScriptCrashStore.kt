package dev.crumb.reactnative

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.util.Locale
import java.util.UUID
import dev.crumb.core.CrumbArtifactManifest
import dev.crumb.core.CrumbCustomContextOptions
import dev.crumb.core.CrumbCustomContextSanitizer
import dev.crumb.core.CrumbDiagnosticsSnapshot
import dev.crumb.core.CrumbEvidenceCategory
import dev.crumb.core.CrumbFailureStacks
import dev.crumb.core.CrumbFailureText
import dev.crumb.core.CrumbInvocation
import dev.crumb.core.CrumbJavaScriptBreadcrumb
import dev.crumb.core.CrumbJavaScriptCrash
import dev.crumb.core.CrumbJavaScriptCrashRelease
import dev.crumb.core.CrumbJavaScriptFailureContext
import dev.crumb.core.CrumbLogCaptureStatus
import dev.crumb.core.CrumbLogDiagnostic
import dev.crumb.core.CrumbNetworkDiagnostic
import dev.crumb.core.CrumbRelease
import dev.crumb.core.CrumbRenderingEvidence
import dev.crumb.core.CrumbReportBuildInput
import dev.crumb.core.CrumbReportRuntime
import dev.crumb.core.CrumbReportSettings
import dev.crumb.core.CrumbScreenContext
import dev.crumb.core.CrumbScreenshotCaptureState
import dev.crumb.core.CrumbScreenshotMaskingState
import dev.crumb.core.CrumbStackTraceCaptureStatus
import dev.crumb.core.CrumbStackTraceDiagnostic

data class CrumbJavaScriptCrashStoreLimits(
    val maximumRecords: Int = 50,
    val maximumTotalBytes: Long = 2_097_152,
    val maximumRecordBytes: Int = 32_768,
    val maximumBreadcrumbs: Int = 32,
    val maximumBreadcrumbBytes: Int = 16_384,
)

/** Small synchronous persistence for the React Native JavaScript handoff. */
class CrumbJavaScriptCrashStore internal constructor(
    private val root: File,
    private val limits: CrumbJavaScriptCrashStoreLimits = CrumbJavaScriptCrashStoreLimits(),
) {
    fun record(recordJson: String): Boolean = record(recordJson, null)

    internal fun record(recordJson: String, failureContext: CrumbJavaScriptFailureContext?, includeBreadcrumbs: Boolean = true, release: CrumbRelease? = null): Boolean = synchronized(STORAGE_LOCK) {
        if (!validLimits()) return false
        val bytes = recordJson.toByteArray(StandardCharsets.UTF_8)
        if (bytes.size > limits.maximumRecordBytes) return false
        val parsed = parse(recordJson) ?: return false
        // Freeze native defaults at failure time, before a later app update can change them.
        val incoming = parsed.copy(
            breadcrumbs = if (includeBreadcrumbs) parsed.breadcrumbs else emptyList(),
            release = CrumbJavaScriptCrashRelease(
                appVersion = parsed.release.appVersion ?: release?.appVersion,
                nativeBuild = parsed.release.nativeBuild ?: release?.nativeBuild,
                bundleVersion = parsed.release.bundleVersion ?: release?.bundleVersion,
            ),
        )
        // Never accept native context supplied by the JS payload.
        incoming.failureContext = failureContext
        if (encode(incoming).toByteArray(StandardCharsets.UTF_8).size > limits.maximumRecordBytes) {
            incoming.failureContext = incoming.failureContext?.copy(stacks = null)
            if (encode(incoming).toByteArray(StandardCharsets.UTF_8).size > limits.maximumRecordBytes) incoming.failureContext = incoming.failureContext?.copy(rendering = null)
            if (encode(incoming).toByteArray(StandardCharsets.UTF_8).size > limits.maximumRecordBytes) incoming.failureContext = incoming.failureContext?.copy(screenContext = null)
            if (encode(incoming).toByteArray(StandardCharsets.UTF_8).size > limits.maximumRecordBytes) incoming.failureContext = null
        }
        return runCatching {
            if (!root.exists() && !root.mkdirs() && !root.isDirectory) return false
            // Sanitizing a pending record is slow, so only one this failure merges into is loaded.
            val existing = readAll { json ->
                val pending = validate(json)
                PendingRecord(if (pending.fingerprint == incoming.fingerprint) load(pending) else null)
            }
            val match = existing.firstOrNull { it.value.match != null }
            val matched = match?.value?.match
            if (match != null && matched != null) {
                val merged = merge(matched, incoming)
                val otherBytes = existing.filter { it.file != match.file }.sumOf { it.file.length() }
                val mergedBytes = encodeFitting(merged, limits.maximumTotalBytes - otherBytes) ?: return false
                write(File(root, "${matched.recordId}.json"), mergedBytes)
                true
            } else {
                val total = existing.sumOf { it.file.length() }
                val encoded = encodeFitting(incoming, limits.maximumTotalBytes - total)
                if (existing.size >= limits.maximumRecords || encoded == null) {
                    false
                } else {
                    write(File(root, "${incoming.recordId}.json"), encoded)
                    true
                }
            }
        }.getOrDefault(false)
    }

    private fun encodeFitting(record: CrumbJavaScriptCrash, remainingBytes: Long): ByteArray? {
        val budget = minOf(limits.maximumRecordBytes.toLong(), remainingBytes)
        val full = encode(record).toByteArray(StandardCharsets.UTF_8)
        if (full.size <= budget) return full
        val core = record.copy() // Optional native context is outside the primary constructor.
        core.failureContext = record.failureContext?.copy(stacks = null)
        val metrics = encode(core).toByteArray(StandardCharsets.UTF_8)
        if (metrics.size <= budget) return metrics
        core.failureContext = core.failureContext?.copy(rendering = null)
        val withoutRendering = encode(core).toByteArray(StandardCharsets.UTF_8)
        if (withoutRendering.size <= budget) return withoutRendering
        core.failureContext = core.failureContext?.copy(screenContext = null)
        val withoutScreen = encode(core).toByteArray(StandardCharsets.UTF_8)
        if (withoutScreen.size <= budget) return withoutScreen
        core.failureContext = null
        val fallback = encode(core).toByteArray(StandardCharsets.UTF_8)
        return fallback.takeIf { it.size <= budget }
    }

    fun records(): List<CrumbJavaScriptCrash> = synchronized(STORAGE_LOCK) {
        if (!validLimits()) return emptyList()
        if (!root.exists() && !root.mkdirs() && !root.isDirectory) return emptyList()
        val byFingerprint = linkedMapOf<String, Pair<File, CrumbJavaScriptCrash>>()
        readAll { load(validate(it)) }.forEach { entry ->
            val previous = byFingerprint[entry.value.fingerprint]
            if (previous == null) {
                byFingerprint[entry.value.fingerprint] = entry.file to entry.value
            } else {
                val merged = merge(previous.second, entry.value)
                runCatching { write(previous.first, encode(merged).toByteArray(StandardCharsets.UTF_8)) }
                entry.file.delete()
                byFingerprint[entry.value.fingerprint] = previous.first to merged
            }
        }
        return byFingerprint.values
            .map { it.second }
            .sortedWith { left, right -> left.occurredAt.compareTo(right.occurredAt) }
    }

    /** IDs from file names only. No record is opened, so a listed one can still turn out to be corrupt. */
    internal fun pendingRecordIds(): List<String> = synchronized(STORAGE_LOCK) {
        root.list().orEmpty()
            .filter { it.endsWith(".json") }
            .map { it.removeSuffix(".json") }
            .filter(RECORD_ID_PATTERN::matches)
    }

    fun remove(recordId: String): Boolean = synchronized(STORAGE_LOCK) {
        if (!recordId.matches(RECORD_ID_PATTERN)) return false
        return File(root, "$recordId.json").takeIf(File::isFile)?.delete() == true
    }

    /** Deletes every file that [read] throws on, so a corrupt record never keeps a slot. */
    private fun <T : Any> readAll(read: (JSONObject) -> T): List<Entry<T>> = root.listFiles()
        ?.filter { it.isFile && it.extension == "json" }
        ?.mapNotNull { file ->
            if (!file.nameWithoutExtension.matches(RECORD_ID_PATTERN)) {
                if (file.name.startsWith(".tmp-")) file.delete()
                return@mapNotNull null
            }
            val parsed = runCatching { read(JSONObject(file.readText())) }.getOrNull()
            if (parsed == null) {
                file.delete()
                null
            } else {
                Entry(file, parsed)
            }
        }
        .orEmpty()

    private fun parse(json: String): CrumbJavaScriptCrash? =
        runCatching { load(validate(JSONObject(json))) }.getOrNull()

    /** Every check that decides whether a record is corrupt, without the cost of sanitizing it. */
    private fun validate(objectValue: JSONObject): ValidRecord {
        require(objectValue.optString("schema_version") == "1.0")
        val recordId = objectValue.optString("record_id")
        val fingerprint = objectValue.optString("fingerprint").lowercase(Locale.ROOT)
        val source = objectValue.optString("source")
        val kind = objectValue.optString("kind")
        require(recordId.matches(RECORD_ID_PATTERN))
        require(fingerprint.matches(FINGERPRINT_PATTERN))
        require(source in setOf("javascript", "native_termination_wrapper"))
        require(kind in setOf("exception", "unhandled_rejection", "native_termination_wrapper"))
        require(hasText(objectValue.optString("type")) && hasText(objectValue.optString("message")))
        val occurredAt = Instant.parse(objectValue.optString("occurred_at"))
        val releaseObject = objectValue.optJSONObject("release")
        val release = CrumbJavaScriptCrashRelease(
            appVersion = releaseObject.optionalString("app_version")?.bounded(64),
            nativeBuild = releaseObject.optionalString("native_build")?.bounded(64),
            bundleVersion = releaseObject.optionalString("bundle_version")?.bounded(128),
        )
        return ValidRecord(objectValue, recordId, fingerprint, source, kind, occurredAt, release)
    }

    private fun load(valid: ValidRecord): CrumbJavaScriptCrash {
        val objectValue = valid.json
        val type = sanitizeText(objectValue.optString("type")).trim().bounded(128)
        val message = sanitizeText(objectValue.optString("message")).trim().bounded(4_000)
        require(type.isNotEmpty() && message.isNotEmpty())
        val stack = if (objectValue.has("stack") && !objectValue.isNull("stack")) {
            sanitizeText(objectValue.optString("stack"), preserveNewlines = true)
                .trim()
                .bounded(16_384)
                .takeIf(String::isNotEmpty)
        } else {
            null
        }
        val breadcrumbs = boundedBreadcrumbs(objectValue.optJSONArray("breadcrumbs"))
        val rawContext = linkedMapOf<String, String>()
        objectValue.optJSONObject("context")?.let { contextObject ->
            val keys = contextObject.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                if (!contextObject.isNull(key) && contextObject.get(key) is String) {
                    rawContext[key] = contextObject.getString(key)
                }
            }
        }
        val context = CrumbCustomContextSanitizer.sanitize(
            CrumbCustomContextOptions(values = rawContext, allowedKeys = rawContext.keys),
        )
        return CrumbJavaScriptCrash(
            recordId = valid.recordId,
            fingerprint = valid.fingerprint,
            source = valid.source,
            kind = valid.kind,
            type = type,
            message = message,
            stack = stack,
            occurredAt = valid.occurredAt,
            release = valid.release,
            breadcrumbs = breadcrumbs,
            context = context,
            isFatal = objectValue.optBoolean("is_fatal", false) || valid.source == "native_termination_wrapper",
            nativeTerminationWrapperObserved = objectValue.optBoolean(
                "native_termination_wrapper_observed",
                false,
            ) || valid.source == "native_termination_wrapper",
        ).also { it.failureContext = CrumbJavaScriptFailureContext.decode(objectValue.optJSONObject("failure_context")) }
    }

    /** False exactly when sanitizing and trimming [value] would leave nothing. */
    private fun hasText(value: String): Boolean = value.any { !it.isWhitespace() && !it.isISOControl() }

    private fun boundedBreadcrumbs(array: JSONArray?): List<CrumbJavaScriptBreadcrumb> {
        if (array == null || limits.maximumBreadcrumbs == 0) return emptyList()
        val values = buildList {
            for (index in 0 until array.length()) {
                val objectValue = array.optJSONObject(index) ?: continue
                val breadcrumb = runCatching {
                    CrumbJavaScriptBreadcrumb(
                        timestamp = Instant.parse(objectValue.optString("timestamp")),
                        source = sanitizeText(objectValue.optString("source")).bounded(64),
                        category = sanitizeText(objectValue.optString("category")).bounded(256),
                        message = sanitizeText(objectValue.optString("message")).bounded(2_048),
                    )
                }.getOrNull() ?: continue
                if (breadcrumb.source.isNotEmpty() && breadcrumb.category.isNotEmpty() && breadcrumb.message.isNotEmpty()) {
                    add(breadcrumb)
                }
            }
        }
        var bytes = 0
        return values.takeLast(limits.maximumBreadcrumbs).filter { breadcrumb ->
            val size = encodeBreadcrumb(breadcrumb).toByteArray(StandardCharsets.UTF_8).size
            if (bytes + size > limits.maximumBreadcrumbBytes) false else {
                bytes += size
                true
            }
        }
    }

    private fun merge(
        existing: CrumbJavaScriptCrash,
        incoming: CrumbJavaScriptCrash,
    ): CrumbJavaScriptCrash {
        val preferred = if (incoming.source == "javascript" && existing.source != "javascript") incoming else existing
        val fallback = if (preferred.recordId == incoming.recordId) existing else incoming
        return preferred.copy(
            stack = preferred.stack ?: fallback.stack,
            occurredAt = minOf(existing.occurredAt, incoming.occurredAt),
            release = CrumbJavaScriptCrashRelease(
                appVersion = preferred.release.appVersion ?: fallback.release.appVersion,
                nativeBuild = preferred.release.nativeBuild ?: fallback.release.nativeBuild,
                bundleVersion = preferred.release.bundleVersion ?: fallback.release.bundleVersion,
            ),
            breadcrumbs = preferred.breadcrumbs.ifEmpty { fallback.breadcrumbs },
            context = preferred.context.ifEmpty { fallback.context },
            isFatal = existing.isFatal || incoming.isFatal,
            nativeTerminationWrapperObserved = existing.nativeTerminationWrapperObserved ||
                incoming.nativeTerminationWrapperObserved,
        ).also { it.failureContext = preferred.failureContext }
    }

    private fun encode(record: CrumbJavaScriptCrash): String = JSONObject().apply {
        record.failureContext?.let { put("failure_context", it.encode()) }
        put("schema_version", "1.0")
        put("record_id", record.recordId)
        put("fingerprint", record.fingerprint)
        put("source", record.source)
        put("kind", record.kind)
        put("type", record.type)
        put("message", record.message)
        record.stack?.let { put("stack", it) }
        put("occurred_at", record.occurredAt.toString())
        put("release", JSONObject().apply {
            record.release.appVersion?.let { put("app_version", it) }
            record.release.nativeBuild?.let { put("native_build", it) }
            record.release.bundleVersion?.let { put("bundle_version", it) }
        })
        put("breadcrumbs", JSONArray().apply {
            record.breadcrumbs.forEach { breadcrumb ->
                put(JSONObject().apply {
                    put("timestamp", breadcrumb.timestamp.toString())
                    put("source", breadcrumb.source)
                    put("category", breadcrumb.category)
                    put("message", breadcrumb.message)
                })
            }
        })
        put("context", JSONObject().apply {
            record.context.forEach { (key, value) -> put(key, value) }
        })
        put("is_fatal", record.isFatal)
        put("native_termination_wrapper_observed", record.nativeTerminationWrapperObserved)
    }.toString()

    private fun encodeBreadcrumb(breadcrumb: CrumbJavaScriptBreadcrumb): String =
        JSONObject().apply {
            put("timestamp", breadcrumb.timestamp.toString())
            put("source", breadcrumb.source)
            put("category", breadcrumb.category)
            put("message", breadcrumb.message)
        }.toString()

    private fun write(target: File, bytes: ByteArray) {
        if (!root.exists()) root.mkdirs()
        val temporary = File(root, ".tmp-${UUID.randomUUID()}.json")
        FileOutputStream(temporary).use { output ->
            output.write(bytes)
            output.fd.sync()
        }
        try {
            Files.move(
                temporary.toPath(),
                target.toPath(),
                StandardCopyOption.ATOMIC_MOVE,
                StandardCopyOption.REPLACE_EXISTING,
            )
        } catch (_: Exception) {
            Files.move(
                temporary.toPath(),
                target.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
            )
        } finally {
            temporary.delete()
        }
    }

    private fun validLimits(): Boolean =
        limits.maximumRecords > 0 &&
            limits.maximumTotalBytes > 0 &&
            limits.maximumRecordBytes > 0 &&
            limits.maximumRecordBytes.toLong() <= limits.maximumTotalBytes &&
            limits.maximumBreadcrumbs >= 0 &&
            limits.maximumBreadcrumbBytes > 0

    private fun String.bounded(maximumBytes: Int): String {
        if (toByteArray(StandardCharsets.UTF_8).size <= maximumBytes) return this
        var result = this
        while (result.isNotEmpty() && result.toByteArray(StandardCharsets.UTF_8).size > maximumBytes) {
            result = result.dropLast(1)
        }
        return result
    }

    private fun sanitizeText(value: String, preserveNewlines: Boolean = false): String =
        CrumbFailureText.sanitize(value, preserveNewlines)

    private class Entry<T>(val file: File, val value: T)

    /** A valid stored record; [match] is loaded only when the incoming failure merges into it. */
    private class PendingRecord(val match: CrumbJavaScriptCrash?)

    private class ValidRecord(
        val json: JSONObject,
        val recordId: String,
        val fingerprint: String,
        val source: String,
        val kind: String,
        val occurredAt: Instant,
        val release: CrumbJavaScriptCrashRelease,
    )

    private companion object {
        val STORAGE_LOCK = Any()
        val RECORD_ID_PATTERN = Regex("^jsc_[A-Za-z0-9_-]{16,80}$")
        val FINGERPRINT_PATTERN = Regex("^[a-f0-9]{16}$")

        private fun JSONObject?.optionalString(name: String): String? =
            if (this != null && has(name) && !isNull(name)) getString(name) else null
    }
}
