package dev.crumb.core

import android.content.Context

data class CrumbConfiguration(
    val projectKey: String,
    val environment: String,
    val release: CrumbRelease,
    val invocation: Set<CrumbInvocation> = setOf(CrumbInvocation.SHAKE, CrumbInvocation.PROGRAMMATIC),
    val capture: CrumbCaptureOptions = CrumbCaptureOptions(),
    val diagnostics: CrumbDiagnosticsOptions = CrumbDiagnosticsOptions(),
    val privacy: CrumbPrivacyOptions = CrumbPrivacyOptions(),
    val upload: CrumbUploadOptions = CrumbUploadOptions(),
    val reporter: CrumbReporterOptions = CrumbReporterOptions(),
    val evidence: Set<CrumbEvidenceCategory> = CrumbEvidenceCategory.entries.toSet(),
    val application: CrumbApplicationMetadata = CrumbApplicationMetadata(),
    val customContext: CrumbCustomContextOptions = CrumbCustomContextOptions(),
    val workspacePolicy: CrumbWorkspacePolicyOptions = CrumbWorkspacePolicyOptions(),
)

data class CrumbRelease(
    val appVersion: String,
    val nativeBuild: String,
    val bundleVersion: String? = null,
)

enum class CrumbInvocation { SHAKE, PROGRAMMATIC }

data class CrumbCaptureOptions(
    val screenshot: Boolean = true,
    val maximumScreenshotDimension: Int = 2_048,
    val maximumScreenshotBytes: Int = 5_242_880,
)

data class CrumbDiagnosticsOptions(
    /** Optional public Crumb `/health` URL. Null disables API probing. */
    val healthCheckUrl: String? = null,
    val timeoutMillis: Long = 2_000,
    val logs: CrumbLogOptions = CrumbLogOptions(),
    /** Set only by the React Native adapter; native SDKs install no crash hooks. */
    val javascriptCrashCaptureEnabled: Boolean = false,
    val renderingEnabled: Boolean = false,
)

enum class CrumbLogLevel { DEBUG, INFO, NOTICE, WARNING, ERROR, FAULT }

data class CrumbLogEntry(
    val timestampMillis: Long,
    val level: CrumbLogLevel,
    val source: String = "application",
    val category: String,
    val message: String,
)

/** Supplies a prompt in-memory snapshot of application logs when a report is opened. */
fun interface CrumbLogProvider {
    fun recentLogs(): List<CrumbLogEntry>
}

data class CrumbLogOptions(
    val enabled: Boolean = true,
    val lookbackMillis: Long = 60_000,
    val maximumEntries: Int = 200,
    val maximumBytes: Int = 65_536,
    val provider: CrumbLogProvider? = null,
)

enum class CrumbLogCaptureStatus { CAPTURED, EMPTY, UNAVAILABLE, DISABLED, DISABLED_BY_POLICY }

enum class CrumbTheme { SYSTEM, LIGHT, DARK }

enum class CrumbReporterField { CATEGORY, DESCRIPTION }

enum class CrumbEvidenceCategory {
    SCREENSHOT,
    PERFORMANCE,
    NETWORK,
    LOGS,
    THREAD_STACKS,
    HEALTH_CHECK,
    CUSTOM_CONTEXT,
}

data class CrumbReporterOptions(
    val theme: CrumbTheme = CrumbTheme.SYSTEM,
    val visibleFields: Set<CrumbReporterField> = setOf(
        CrumbReporterField.CATEGORY,
        CrumbReporterField.DESCRIPTION,
    ),
    /**
     * Adds a review step that lists the attached evidence before the report
     * is sent. Off by default: the form sends the report directly.
     */
    val reviewBeforeSending: Boolean = false,
)

data class CrumbApplicationMetadata(
    val name: String? = null,
)

data class CrumbCustomContextOptions(
    val values: Map<String, String> = emptyMap(),
    val allowedKeys: Set<String> = emptySet(),
)

data class CrumbWorkspacePolicyOptions(
    val url: String? = null,
    val timeoutMillis: Long = 2_000,
)

data class CrumbLogDiagnostic(
    val status: CrumbLogCaptureStatus,
    val sources: List<String>,
    val entries: List<CrumbLogEntry>,
    val truncated: Boolean,
    val droppedEntryCount: Int,
    val failures: List<String>,
)

/**
 * Screenshot masking. A screenshot is attached in full unless the host asks for masking: by
 * marking a view with `maskInCrumbScreenshots()`, or by turning [maskAllTextInputs] on. A
 * password field (an `EditText` with a password input type or transformation) is masked without
 * the host asking.
 */
data class CrumbPrivacyOptions(
    /**
     * Paints every `EditText` region opaque. Off by default, so text inputs stay visible. Views
     * marked with `maskInCrumbScreenshots()` and password fields are masked either way.
     */
    val maskAllTextInputs: Boolean = false,
    /**
     * Master switch, on by default. `false` attaches the full screenshot with nothing masked: no
     * text input, no password field and no host-marked view, whatever [maskAllTextInputs] says.
     */
    val maskScreenshotsBeforeUpload: Boolean = true,
)

data class CrumbUploadOptions(
    /** Base URL for the Crumb ingestion service. Null keeps network upload disabled. */
    val ingestionUrl: String? = null,
)

data class CrumbThreadDiagnostic(
    val id: Long,
    val name: String,
    val state: String,
    val cpuUsagePercent: Double?,
)

enum class CrumbStackTraceCaptureStatus { CAPTURED, UNAVAILABLE }

data class CrumbThreadStackDiagnostic(
    val id: Long,
    val name: String,
    val state: String,
    val frames: List<String>,
)

data class CrumbStackTraceDiagnostic(
    val status: CrumbStackTraceCaptureStatus,
    val scope: String,
    val threads: List<CrumbThreadStackDiagnostic>,
    val truncated: Boolean,
    val unavailableReason: String?,
)

data class CrumbHealthCheckDiagnostic(
    val host: String,
    val succeeded: Boolean,
    val statusCode: Int?,
    val latencyMilliseconds: Long,
    val failure: String?,
)

data class CrumbNetworkDiagnostic(
    val status: String,
    val transport: String,
    val cellularGeneration: String?,
    val isExpensive: Boolean,
    val isConstrained: Boolean,
    val healthCheck: CrumbHealthCheckDiagnostic?,
)

/**
 * Deliberately not a data class: its generated equals, hashCode, toString, copy
 * and componentN cost about 1.5 KiB in the release AAR, which `crumb-core`
 * does not have, and nothing reads them. Keep it a plain class.
 */
class CrumbDiagnosticsSnapshot(
    val capturedAtMillis: Long,
    val location: String,
    val processName: String,
    val processId: Int,
    val cpuUsagePercent: Double?,
    val residentMemoryBytes: Long?,
    val physicalFootprintBytes: Long?,
    val thermalState: String,
    val threadCount: Int,
    val busiestThreads: List<CrumbThreadDiagnostic>,
    val gpuStatus: String,
    val network: CrumbNetworkDiagnostic,
    val logs: CrumbLogDiagnostic,
    val stackTraces: CrumbStackTraceDiagnostic,
    val rendering: String? = null,
    val screenContext: String? = null,
)

class CrumbReportSettings internal constructor(
    val environment: String,
    val release: CrumbRelease,
    val invocation: Set<CrumbInvocation>,
    val capture: CrumbCaptureOptions,
    val diagnostics: CrumbDiagnosticsOptions,
    val privacy: CrumbPrivacyOptions,
    val reporter: CrumbReporterOptions,
    val evidence: Set<CrumbEvidenceCategory>,
    val application: CrumbApplicationMetadata,
    val customContext: Map<String, String>,
    val policyStatus: CrumbPolicyStatus,
    val workspacePolicyVersion: Int?,
    val screenContext: String? = null,
)

class CrumbUploadSettings internal constructor(
    val projectKey: String,
    val ingestionUrl: String,
)

sealed class CrumbStartException(message: String) : IllegalArgumentException(message) {
    class EmptyProjectKey : CrumbStartException("projectKey must not be empty")
    class InvalidProjectKey :
        CrumbStartException("projectKey must be at most 512 printable characters")
    class EmptyEnvironment : CrumbStartException("environment must not be empty")
    class InvalidEnvironment :
        CrumbStartException("environment must be at most 64 printable characters")
    class InvalidRelease :
        CrumbStartException("release values must be non-empty, printable, and within contract limits")
    class InvalidScreenshotDimension :
        CrumbStartException("maximum screenshot dimension must be between 320 and 4096 pixels")
    class InvalidScreenshotByteLimit :
        CrumbStartException("maximum screenshot bytes must be between 65536 and 26214400")
    class InvalidDiagnosticsTimeout :
        CrumbStartException("diagnostic timeout must be between 250 and 5000 milliseconds")
    class InvalidHealthCheckUrl :
        CrumbStartException("healthCheckUrl must be an absolute HTTP or HTTPS URL without credentials or query values")
    class InvalidLogLookback :
        CrumbStartException("log lookback must be between 1000 and 300000 milliseconds")
    class InvalidLogLimits :
        CrumbStartException("log limits must be 1-500 entries and 1024-262144 bytes")
    class InvalidIngestionUrl :
        CrumbStartException("ingestionUrl must be an absolute HTTP or HTTPS base URL")
    class InvalidReporterFields :
        CrumbStartException("reporter.visibleFields must include description")
    class InvalidEvidence :
        CrumbStartException("evidence contains an unsupported category")
    class InvalidApplicationMetadata :
        CrumbStartException("application.name must be printable and at most 256 characters")
    class InvalidCustomContext :
        CrumbStartException("custom context must contain bounded, allowlisted string values")
    class InvalidWorkspacePolicyTimeout :
        CrumbStartException("workspace policy timeout must be between 250 and 5000 milliseconds")
    class InvalidWorkspacePolicyUrl :
        CrumbStartException("workspace policy url must be an absolute HTTP or HTTPS URL without credentials or query values")
    class AlreadyStarted : CrumbStartException("Crumb is already started with another configuration")
}

object Crumb {
    private class EvaluatedPolicy(
        val status: CrumbPolicyStatus,
        val policyIsValid: Boolean,
        val settings: CrumbEffectivePolicy,
    )

    private val lock = Any()

    /** Test seam: policy expiry is read from this clock on every call. */
    @get:JvmSynthetic
    @set:JvmSynthetic
    internal var clock: () -> Long = System::currentTimeMillis

    /**
     * Evaluating a policy sanitizes the whole custom context, and callers ask
     * for the settings on every frame and every log entry. The result depends
     * on the configuration, on the policy, on the status and on whether the
     * policy is valid at this moment. Assigning one of the first two drops the
     * result in its setter, so no assignment can leave a stale one;
     * [effectiveSettings] checks the rest.
     */
    private var evaluatedPolicy: EvaluatedPolicy? = null
    private var configuration: CrumbConfiguration? = null
        set(value) {
            field = value
            evaluatedPolicy = null
        }
    private var screenContext: String? = null

    /** Adapter bridge; malformed input clears the current static screen. */
    fun setScreenContext(json: String) = synchronized(lock) {
        screenContext = CrumbScreenContext.validate(json)
    }
    private var workspacePolicy: CrumbWorkspacePolicy? = null
        set(value) {
            field = value
            evaluatedPolicy = null
        }
    private val highestWorkspacePolicyVersionByScope = mutableMapOf<String, Int>()
    private var policyStatus: CrumbPolicyStatus = CrumbPolicyStatus.NOT_FETCHED

    @JvmStatic
    fun start(configuration: CrumbConfiguration) = synchronized(lock) {
        val owned = owned(configuration)
        validate(owned)
        val existing = this.configuration
        if (existing != null && existing != owned) throw CrumbStartException.AlreadyStarted()
        if (existing == null) this.configuration = owned
    }

    /**
     * Copies the caller's collections. Kotlin's Set and Map are read-only but
     * not immutable, so a caller passing mutable instances could otherwise keep
     * changing invocation, evidence or the allowed custom-context keys of an
     * already validated, already started SDK - and could corrupt the
     * already-started comparison, which reads the same mutating instance.
     * The log provider stays the caller's object: it exists to be called.
     */
    private fun owned(configuration: CrumbConfiguration) = configuration.copy(
        invocation = configuration.invocation.toSet(),
        evidence = configuration.evidence.toSet(),
        reporter = configuration.reporter.copy(
            visibleFields = configuration.reporter.visibleFields.toSet(),
        ),
        customContext = configuration.customContext.copy(
            values = configuration.customContext.values.toMap(),
            allowedKeys = configuration.customContext.allowedKeys.toSet(),
        ),
    )

    /** The same for a policy: its evaluation is remembered, so its sets must not change. */
    private fun owned(policy: CrumbWorkspacePolicy) = policy.copy(
        disabledEvidence = policy.disabledEvidence.toSet(),
        hiddenReporterFields = policy.hiddenReporterFields.toSet(),
        allowedContextKeys = policy.allowedContextKeys.toSet(),
    )

    @JvmStatic
    fun canCollectLogs(): Boolean = synchronized(lock) {
        val activeConfiguration = configuration ?: return@synchronized false
        activeConfiguration.diagnostics.logs.enabled && effectiveSettings(activeConfiguration).evidence.contains(CrumbEvidenceCategory.LOGS)
    }

    /**
     * Builds and commits a recovered report in one step, for the React Native
     * JavaScript crash handoff in `crumb-react-native`.
     *
     * It exists so the envelope builder stays internal to this module: the
     * handoff supplies a build input and never touches serialization. Returns
     * false when the SDK is not started or the commit fails.
     */
    @CrumbInternalApi
    @JvmSynthetic
    fun enqueueRecoveredReport(context: Context, input: CrumbReportBuildInput): Boolean {
        val settings = runCatching { reportSettings() }.getOrNull() ?: return false
        return runCatching {
            CrumbReportQueue.from(context).enqueue(
                CrumbReportEnvelopeBuilder.build(settings, input),
                emptyList(),
            )
        }.isSuccess
    }

    /**
     * Report settings for the JavaScript crash handoff, or null when the SDK is
     * not started or JavaScript crash capture is off.
     */
    @CrumbInternalApi
    @JvmSynthetic
    fun javaScriptCrashSettings(): CrumbReportSettings? = synchronized(lock) {
        val activeConfiguration = configuration ?: return@synchronized null
        if (!activeConfiguration.diagnostics.javascriptCrashCaptureEnabled) return@synchronized null
        reportSettings()
    }

    /**
     * Internal bridge for the native UI module; not part of the intended public SDK interface.
     *
     * The caller gets its own copies of the evaluated collections. Kotlin's Set
     * and Map can be cast to mutable ones, and a change made there must not
     * reach the remembered evaluation that later calls read.
     */
    @JvmSynthetic
    fun reportSettings(screenContextJSON: String? = null): CrumbReportSettings = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        val effective = effectiveSettings(activeConfiguration)
        CrumbReportSettings(
            environment = activeConfiguration.environment,
            release = activeConfiguration.release,
            invocation = activeConfiguration.invocation,
            capture = activeConfiguration.capture,
            diagnostics = activeConfiguration.diagnostics,
            privacy = activeConfiguration.privacy,
            reporter = activeConfiguration.reporter.copy(
                visibleFields = effective.reporterFields.toSet(),
            ),
            evidence = effective.evidence.toSet(),
            application = activeConfiguration.application,
            customContext = effective.customContext.toMap(),
            policyStatus = effective.status,
            workspacePolicyVersion = effective.workspacePolicyVersion,
            screenContext = if (CrumbEvidenceCategory.CUSTOM_CONTEXT in effective.evidence) {
                if (screenContextJSON == null) screenContext else CrumbScreenContext.validate(screenContextJSON)
            } else null,
        )
    }

    /** Internal bridge for the native UI policy coordinator. */
    @JvmSynthetic
    fun workspacePolicyFetchSettings(): CrumbPolicyFetchSettings? = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        activeConfiguration.workspacePolicy.url?.let {
            CrumbPolicyFetchSettings(
                projectKey = activeConfiguration.projectKey,
                url = it,
                timeoutMillis = activeConfiguration.workspacePolicy.timeoutMillis,
            )
        }
    }

    @JvmSynthetic
    fun workspacePolicyCacheKey(): String = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        val scope = CrumbPolicy.scopeKey(
            projectKey = activeConfiguration.projectKey,
            environment = activeConfiguration.environment,
            url = activeConfiguration.workspacePolicy.url,
        )
        "crumb.workspace-policy.${CrumbPolicy.sha256(scope)}"
    }

    @JvmSynthetic
    fun beginWorkspacePolicyFetch() = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        if (activeConfiguration.workspacePolicy.url != null) {
            policyStatus = if (workspacePolicy?.isValidAt(clock()) == true) {
                CrumbPolicyStatus.CACHED
            } else {
                CrumbPolicyStatus.FETCHING
            }
        }
    }

    @JvmSynthetic
    fun applyWorkspacePolicy(policy: CrumbWorkspacePolicy, source: CrumbPolicySource): Boolean = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        val now = clock()
        val owned = owned(policy)
        val scope = CrumbPolicy.scopeKey(
            projectKey = activeConfiguration.projectKey,
            environment = activeConfiguration.environment,
            url = activeConfiguration.workspacePolicy.url,
        )
        if (activeConfiguration.workspacePolicy.url == null ||
            !owned.isValidAt(now) ||
            (highestWorkspacePolicyVersionByScope[scope]?.let { policy.version < it } == true)
        ) {
            return@synchronized false
        }
        workspacePolicy = owned
        highestWorkspacePolicyVersionByScope[scope] = maxOf(
            highestWorkspacePolicyVersionByScope[scope] ?: 0,
            policy.version,
        )
        policyStatus = when (source) {
            CrumbPolicySource.FRESH -> CrumbPolicyStatus.FRESH
            CrumbPolicySource.CACHED -> CrumbPolicyStatus.CACHED
        }
        CrumbRenderingEvidence.snapshot(reportSettings())
        true
    }

    @JvmSynthetic
    fun markWorkspacePolicyUnavailable() = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        if (activeConfiguration.workspacePolicy.url != null &&
            workspacePolicy?.isValidAt(clock()) != true
        ) {
            workspacePolicy = null
            policyStatus = CrumbPolicyStatus.UNAVAILABLE
        }
    }

    /** Ownership is resolved only inside Core, including when upload is disabled. */
    internal fun queueOwner(): String = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        CrumbQueueOwnerFingerprint.from(activeConfiguration.projectKey, activeConfiguration.upload.ingestionUrl)
    }

    /** Internal transport settings; the project write key never enters report UI or envelopes. */
    @JvmSynthetic
    fun uploadSettings(): CrumbUploadSettings? = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        activeConfiguration.upload.ingestionUrl?.let {
            CrumbUploadSettings(activeConfiguration.projectKey, it)
        }
    }

    /** Internal bridge for report creation; storage and transport consume the serialized result. */
    @JvmSynthetic
    fun buildReport(input: CrumbReportBuildInput): CrumbSerializedReportEnvelope = synchronized(lock) {
        val activeConfiguration = configuration ?: error("Crumb.start must be called first")
        val effective = effectiveSettings(activeConfiguration)
        CrumbReportEnvelopeBuilder.build(
            settings = CrumbReportSettings(
                environment = activeConfiguration.environment,
                release = activeConfiguration.release,
                invocation = activeConfiguration.invocation,
                capture = activeConfiguration.capture,
                diagnostics = activeConfiguration.diagnostics,
                privacy = activeConfiguration.privacy,
                reporter = activeConfiguration.reporter.copy(visibleFields = effective.reporterFields),
                evidence = effective.evidence,
                application = activeConfiguration.application,
                customContext = effective.customContext,
                policyStatus = effective.status,
                workspacePolicyVersion = effective.workspacePolicyVersion,
            ),
            input = input,
        )
    }

    @JvmSynthetic
    fun newReportId(): String = CrumbReportEnvelopeBuilder.makeReportId()

    @CrumbInternalApi
    @JvmSynthetic
    fun resetForTesting() = synchronized(lock) {
        configuration = null
        screenContext = null
        workspacePolicy = null
        highestWorkspacePolicyVersionByScope.clear()
        policyStatus = CrumbPolicyStatus.NOT_FETCHED
        clock = System::currentTimeMillis
    }

    private fun validate(configuration: CrumbConfiguration) {
        if (configuration.projectKey.isBlank()) throw CrumbStartException.EmptyProjectKey()
        if (!configuration.projectKey.hasPrintableLength(512)) {
            throw CrumbStartException.InvalidProjectKey()
        }
        if (configuration.environment.isBlank()) throw CrumbStartException.EmptyEnvironment()
        if (!configuration.environment.hasPrintableLength(64)) {
            throw CrumbStartException.InvalidEnvironment()
        }
        if (
            !configuration.release.appVersion.hasPrintableLength(64) ||
            !configuration.release.nativeBuild.hasPrintableLength(64) ||
            configuration.release.bundleVersion?.hasPrintableLength(128) == false
        ) {
            throw CrumbStartException.InvalidRelease()
        }
        if (configuration.capture.maximumScreenshotDimension !in 320..4_096) {
            throw CrumbStartException.InvalidScreenshotDimension()
        }
        if (configuration.capture.maximumScreenshotBytes !in 65_536..26_214_400) {
            throw CrumbStartException.InvalidScreenshotByteLimit()
        }
        if (configuration.diagnostics.timeoutMillis !in 250..5_000) {
            throw CrumbStartException.InvalidDiagnosticsTimeout()
        }
        configuration.diagnostics.healthCheckUrl?.let { value ->
            if (!validHttpUrl(value)) throw CrumbStartException.InvalidHealthCheckUrl()
        }
        if (configuration.diagnostics.logs.lookbackMillis !in 1_000..300_000) {
            throw CrumbStartException.InvalidLogLookback()
        }
        if (
            configuration.diagnostics.logs.maximumEntries !in 1..500 ||
            configuration.diagnostics.logs.maximumBytes !in 1_024..262_144
        ) {
            throw CrumbStartException.InvalidLogLimits()
        }
        if (CrumbReporterField.DESCRIPTION !in configuration.reporter.visibleFields) {
            throw CrumbStartException.InvalidReporterFields()
        }
        if (configuration.evidence.size > CrumbEvidenceCategory.entries.size) {
            throw CrumbStartException.InvalidEvidence()
        }
        configuration.application.name?.let {
            if (!it.hasPrintableLength(256)) throw CrumbStartException.InvalidApplicationMetadata()
        }
        if (
            configuration.customContext.values.size > CrumbCustomContextSanitizer.maximumKeys ||
            configuration.customContext.allowedKeys.size > CrumbCustomContextSanitizer.maximumKeys ||
            configuration.customContext.values.keys.any { !CrumbCustomContextSanitizer.isValidKey(it) } ||
            configuration.customContext.allowedKeys.any { !CrumbCustomContextSanitizer.isValidKey(it) }
        ) {
            throw CrumbStartException.InvalidCustomContext()
        }
        if (configuration.workspacePolicy.timeoutMillis !in 250..5_000) {
            throw CrumbStartException.InvalidWorkspacePolicyTimeout()
        }
        configuration.workspacePolicy.url?.let { value ->
            if (!validHttpUrl(value)) throw CrumbStartException.InvalidWorkspacePolicyUrl()
        }
        configuration.upload.ingestionUrl?.let { value ->
            if (!validHttpUrl(value)) {
                throw CrumbStartException.InvalidIngestionUrl()
            }
        }
    }

    private fun validHttpUrl(value: String): Boolean {
        val uri = runCatching { java.net.URI(value) }.getOrNull()
        return uri != null && uri.isAbsolute && !uri.host.isNullOrBlank() &&
            uri.scheme?.lowercase() in setOf("http", "https") &&
            uri.userInfo == null && uri.query == null && uri.fragment == null
    }

    private fun String.hasPrintableLength(maximum: Int): Boolean =
        isNotBlank() && length <= maximum && none { it.isISOControl() }

    /**
     * Called with the lock held. The status follows the clock on every call;
     * only the evaluation of that status is remembered.
     */
    private fun effectiveSettings(configuration: CrumbConfiguration): CrumbEffectivePolicy {
        val now = clock()
        val policyIsValid = workspacePolicy?.isValidAt(now) == true
        val status = when {
            configuration.workspacePolicy.url == null -> CrumbPolicyStatus.NOT_CONFIGURED
            policyIsValid -> policyStatus
            workspacePolicy != null -> CrumbPolicyStatus.EXPIRED
            else -> policyStatus
        }
        evaluatedPolicy?.let {
            if (it.status == status && it.policyIsValid == policyIsValid) return it.settings
        }
        val settings = CrumbPolicyEvaluator.effective(
            configuration = configuration,
            workspacePolicy = workspacePolicy?.takeIf { policyIsValid },
            status = status,
            nowMillis = now,
        )
        evaluatedPolicy = EvaluatedPolicy(status, policyIsValid, settings)
        return settings
    }
}
