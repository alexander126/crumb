import Foundation
import Testing
@testable import CrumbCore

@Suite(.serialized)
struct CrumbCoreTests {
    @Test
    func productionQueueCreatedBeforeStartBindsEachCommitToValidatedConfiguration() async throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crumb-configured-queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let earlyQueue = CrumbReportQueue.configured(rootURL: root)
        let envelope = CrumbSerializedReportEnvelope(
            reportID: "rpt_PreStartAAAAAAAAAAAAAAAAAAAAAAAA",
            submittedAt: Date(),
            data: Data()
        )
        await #expect(throws: CrumbRuntimeError.notStarted) {
            try await earlyQueue.enqueue(envelope: envelope, artifacts: [])
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        let localConfiguration = makeConfiguration()
        try Crumb.start(localConfiguration)
        let localOwner = try CrumbRuntime.shared.queueOwnerFingerprint()
        #expect(localOwner == CrumbQueueOwnerFingerprint.make(
            projectKey: localConfiguration.projectKey, ingestionURL: nil
        ))
        let built = try Crumb.buildReport(makeReportInput())
        var document = try #require(JSONSerialization.jsonObject(with: built.data) as? [String: Any])
        document["artifacts"] = []
        let artifactFreeEnvelope = CrumbSerializedReportEnvelope(
            reportID: built.reportID, submittedAt: built.submittedAt,
            data: try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        )
        try await earlyQueue.enqueue(envelope: artifactFreeEnvelope, artifacts: [])
        try await earlyQueue.markUploading(reportID: built.reportID)
        let recordURL = root.appendingPathComponent(built.reportID).appendingPathComponent("record.json")
        let beforeRecord = try Data(contentsOf: recordURL)
        let metadata = try #require(JSONSerialization.jsonObject(with: beforeRecord) as? [String: Any])
        #expect(metadata["ownerFingerprint"] as? String == localOwner)
        Crumb.resetForTesting()
        let destination = try #require(URL(string: "https://synthetic-destination.example.invalid"))
        try Crumb.start(makeConfiguration(upload: CrumbUploadOptions(ingestionURL: destination)))
        #expect(try CrumbRuntime.shared.queueOwnerFingerprint() != localOwner)
        try await earlyQueue.recoverInterruptedUploads()
        #expect(try Data(contentsOf: recordURL) == beforeRecord)
    }

    @Test
    func screenIsFrozenBeforeCaptureAndSurvivesRestart() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let screen = #"{"name":"Checkout","route":["Shop","Checkout"],"source":"react_navigation"}"#
        Crumb.setScreenContext(screen) // Integration may mount before start.
        try Crumb.start(makeConfiguration())
        let settings = try Crumb.reportSettings()
        Crumb.setScreenContext(#"{"name":"Home","route":["Home"],"source":"manual"}"#)
        let context = CrumbJavaScriptFailureContext.capture(settings: settings)
        #expect(context.screenContext?.name == "Checkout")
        let saved = try JSONEncoder().encode(context)
        Crumb.resetForTesting()
        try Crumb.start(makeConfiguration())
        Crumb.setScreenContext(#"{"name":"Home","route":["Home"],"source":"manual"}"#)
        let restored = try JSONDecoder().decode(CrumbJavaScriptFailureContext.self, from: saved)
        let input = makeReportInput(diagnosticsOverride: restored.diagnostics())
        let envelope = try Crumb.buildReport(input)
        let json = try #require(JSONSerialization.jsonObject(with: envelope.data) as? [String: Any])
        #expect(json["schema_version"] as? String == "1.2")
        #expect(((json["diagnostics"] as? [String: Any])?["screen_context"] as? [String: Any])?["name"] as? String == "Checkout")
        #expect(restored.validated()?.diagnostics().screenContext?.route == ["Shop", "Checkout"])
        #expect(try Crumb.reportSettings().screenContext?.name == "Home")
        Crumb.setScreenContext("null")
        #expect(try Crumb.reportSettings().screenContext == nil)
        Crumb.setScreenContext(#"{"name":"/orders?id=123","route":["Orders"],"source":"manual"}"#)
        #expect(try Crumb.reportSettings().screenContext == nil)
    }

    @Test
    func defaultsArePrivateAndOnDemand() {
        let privacy = CrumbPrivacyOptions()
        let capture = CrumbCaptureOptions()
        let diagnostics = CrumbDiagnosticsOptions()
        let upload = CrumbUploadOptions()

        // Screenshots are full unless the host asks for masking; host marks stay honored.
        #expect(!privacy.maskAllTextInputs)
        #expect(privacy.maskScreenshotsBeforeUpload)
        #expect(capture.screenshot)
        #expect(capture.maximumScreenshotDimension == 2_048)
        #expect(capture.maximumScreenshotBytes == 5_242_880)
        #expect(diagnostics.healthCheckURL == nil)
        #expect(diagnostics.timeout == 2)
        #expect(diagnostics.logs.enabled)
        #expect(diagnostics.logs.lookback == 60)
        #expect(diagnostics.logs.maximumEntries == 200)
        #expect(diagnostics.logs.maximumBytes == 65_536)
        #expect(diagnostics.logs.provider == nil)
        #expect(upload.ingestionURL == nil)
    }

    @Test
    func rejectsOversizedOrHeaderUnsafeConfigurationMetadata() {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }

        #expect(throws: CrumbStartError.invalidProjectKey) {
            try Crumb.start(makeConfiguration(projectKey: String(repeating: "k", count: 513)))
        }
        #expect(throws: CrumbStartError.invalidProjectKey) {
            try Crumb.start(makeConfiguration(projectKey: "key\r\nInjected: value"))
        }
        #expect(throws: CrumbStartError.invalidEnvironment) {
            try Crumb.start(makeConfiguration(environment: String(repeating: "e", count: 65)))
        }
        #expect(throws: CrumbStartError.invalidRelease) {
            try Crumb.start(makeConfiguration(
                release: CrumbRelease(appVersion: String(repeating: "v", count: 65), nativeBuild: "1")
            ))
        }
        #expect(throws: CrumbStartError.invalidRelease) {
            try Crumb.start(makeConfiguration(
                release: CrumbRelease(
                    appVersion: "1.0",
                    nativeBuild: "1",
                    bundleVersion: String(repeating: "j", count: 129)
                )
            ))
        }
    }

    @Test
    func rejectsInvalidScreenshotLimits() {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }

        #expect(throws: CrumbStartError.invalidScreenshotDimension) {
            try Crumb.start(makeConfiguration(
                capture: CrumbCaptureOptions(maximumScreenshotDimension: 319)
            ))
        }
        #expect(throws: CrumbStartError.invalidScreenshotByteLimit) {
            try Crumb.start(makeConfiguration(
                capture: CrumbCaptureOptions(maximumScreenshotBytes: 65_535)
            ))
        }
    }

    @Test
    func rejectsInvalidDiagnosticsTimeout() {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let configuration = makeConfiguration(
            diagnostics: CrumbDiagnosticsOptions(timeout: 0.1)
        )

        #expect(throws: CrumbStartError.invalidDiagnosticsTimeout) {
            try Crumb.start(configuration)
        }
    }

    @Test
    func rejectsInvalidHealthCheckURLs() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let unsupported = try #require(URL(string: "ftp://ingestion.crumb.dev/health"))
        let queried = try #require(URL(string: "https://ingestion.crumb.dev/health?token=value"))

        #expect(throws: CrumbStartError.invalidHealthCheckURL) {
            try Crumb.start(makeConfiguration(
                diagnostics: CrumbDiagnosticsOptions(healthCheckURL: unsupported)
            ))
        }
        #expect(throws: CrumbStartError.invalidHealthCheckURL) {
            try Crumb.start(makeConfiguration(
                diagnostics: CrumbDiagnosticsOptions(healthCheckURL: queried)
            ))
        }
    }

    @Test
    func acceptsRepeatedEquivalentStart() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let configuration = makeConfiguration()

        try Crumb.start(configuration)
        try Crumb.start(configuration)
    }

    @Test
    func workspacePolicyCacheKeyIncludesPolicyScope() throws {
        let policyURL = try #require(URL(string: "https://policy.example.invalid/sdk/v1/policy"))
        let otherPolicyURL = try #require(URL(string: "https://policy.example.invalid/sdk/v2/policy"))

        func cacheKey(environment: String, url: URL) throws -> String {
            Crumb.resetForTesting()
            try Crumb.start(makeConfiguration(
                environment: environment,
                workspacePolicy: CrumbWorkspacePolicyOptions(url: url)
            ))
            return try Crumb.workspacePolicyCacheKey()
        }

        let first = try cacheKey(environment: "test", url: policyURL)
        let otherEnvironment = try cacheKey(environment: "production", url: policyURL)
        let otherEndpoint = try cacheKey(environment: "test", url: otherPolicyURL)
        Crumb.resetForTesting()

        #expect(first != otherEnvironment)
        #expect(first != otherEndpoint)
        #expect(otherEnvironment != otherEndpoint)
    }

    @Test
    func rejectsInvalidLogLimits() {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let configuration = makeConfiguration(
            diagnostics: CrumbDiagnosticsOptions(
                logs: CrumbLogOptions(maximumEntries: 0)
            )
        )

        #expect(throws: CrumbStartError.invalidLogLimits) {
            try Crumb.start(configuration)
        }
    }

    @Test
    func validatesAndIsolatesUploadConfiguration() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let ingestionURL = try #require(URL(string: "https://ingestion.crumb.dev"))
        try Crumb.start(makeConfiguration(upload: CrumbUploadOptions(ingestionURL: ingestionURL)))

        let settings = try #require(try Crumb.uploadSettings())
        #expect(settings.projectKey == "project_write_key")
        #expect(settings.ingestionURL == ingestionURL)

        Crumb.resetForTesting()
        let invalidURL = try #require(URL(string: "ftp://ingestion.crumb.dev"))
        #expect(throws: CrumbStartError.invalidIngestionURL) {
            try Crumb.start(makeConfiguration(upload: CrumbUploadOptions(ingestionURL: invalidURL)))
        }
    }

    @Test
    func sanitizesSensitiveLogValues() {
        let raw = "email=user@example.com Authorization: Bearer abc.def token=hunter2 "
            + "https://admin:password@example.com?a=1&b=2\nforged-line"
        let sanitized = CrumbLogSanitizer.sanitize(raw)

        #expect(!sanitized.contains("user@example.com"))
        #expect(!sanitized.contains("abc.def"))
        #expect(!sanitized.contains("hunter2"))
        #expect(!sanitized.contains("a=1"))
        #expect(!sanitized.contains("admin:password"))
        #expect(!sanitized.contains("\n"))
        #expect(sanitized.contains("[REDACTED_EMAIL]"))
    }

    @Test
    func exposesOnlyReportTimeSettingsToTheUI() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let url = try #require(URL(string: "https://health.crumb.dev/ping"))
        let configuration = makeConfiguration(
            invocation: [.programmatic],
            capture: CrumbCaptureOptions(screenshot: false),
            diagnostics: CrumbDiagnosticsOptions(healthCheckURL: url, timeout: 1.25),
            privacy: CrumbPrivacyOptions(maskAllTextInputs: true)
        )

        try Crumb.start(configuration)
        let settings = try Crumb.reportSettings()

        #expect(!settings.capture.screenshot)
        #expect(settings.diagnostics.healthCheckURL == url)
        #expect(settings.diagnostics.timeout == 1.25)
        #expect(settings.privacy.maskAllTextInputs)
        #expect(settings.invocation == [.programmatic])
    }

    @Test
    func configuredWorkspacePolicyFailsClosedUntilValidPolicyIsAvailable() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let policyURL = try #require(URL(string: "https://policy.example.invalid/sdk/v1/policy"))
        let healthURL = try #require(URL(string: "https://api.example.invalid/health"))
        let configuration = makeConfiguration(
            diagnostics: CrumbDiagnosticsOptions(healthCheckURL: healthURL),
            reporter: CrumbReporterOptions(
                visibleFields: [.category, .description],
                reviewBeforeSending: true
            ),
            evidence: Set(CrumbEvidenceCategory.allCases),
            customContext: CrumbCustomContextOptions(
                values: ["account_tier": "trial", "email": "user@example.invalid"],
                allowedKeys: ["account_tier", "email"]
            ),
            workspacePolicy: CrumbWorkspacePolicyOptions(url: policyURL)
        )

        try Crumb.start(configuration)
        let beforeFetch = try Crumb.reportSettings()
        #expect(beforeFetch.evidence.isEmpty)
        #expect(beforeFetch.reporter.visibleFields == [.description])
        #expect(beforeFetch.reporter.reviewBeforeSending)
        #expect(!CrumbReporterOptions().reviewBeforeSending)
        #expect(beforeFetch.customContext.isEmpty)
        #expect(beforeFetch.policyStatus == .notFetched)

        let policy = CrumbWorkspacePolicy(
            version: 7,
            expiresAt: Date(timeIntervalSince1970: 4_000_000_000),
            disabledEvidence: [.network],
            hiddenReporterFields: [.category],
            allowedContextKeys: ["account_tier"]
        )
        Crumb.applyWorkspacePolicy(policy, source: .fresh)
        let afterFetch = try Crumb.reportSettings()
        #expect(afterFetch.evidence == Set(CrumbEvidenceCategory.allCases).subtracting([.network]))
        #expect(afterFetch.reporter.visibleFields == [.description])
        #expect(afterFetch.customContext == ["account_tier": "trial"])
        #expect(afterFetch.policyStatus == .fresh)
        #expect(afterFetch.workspacePolicyVersion == 7)
    }

    @Test
    func logCollectionFollowsEffectiveWorkspacePolicy() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let policyURL = try #require(URL(string: "https://policy.example.invalid/sdk/v1/policy"))
        try Crumb.start(makeConfiguration(
            evidence: [.logs],
            workspacePolicy: CrumbWorkspacePolicyOptions(url: policyURL)
        ))

        #expect(!Crumb.canCollectLogs())
        Crumb.applyWorkspacePolicy(
            CrumbWorkspacePolicy(
                version: 1,
                expiresAt: Date(timeIntervalSince1970: 4_000_000_000)
            ),
            source: .fresh
        )
        #expect(Crumb.canCollectLogs())
    }

    @Test
    func malformedAndExpiredWorkspacePoliciesDoNotBecomeEffective() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let valid = Data(#"{"schema_version":"1.0","version":7,"expires_at":"2030-01-01T00:00:00Z","disabled_evidence":["network"],"hidden_reporter_fields":["category"],"allowed_context_keys":["account_tier"]}"#.utf8)
        let decoded = try CrumbWorkspacePolicy.decode(valid, now: now)
        #expect(decoded.version == 7)
        #expect(decoded.disabledEvidence == [.network])
        #expect(decoded.hiddenReporterFields == [.category])
        #expect(decoded.allowedContextKeys == ["account_tier"])
        #expect(throws: CrumbWorkspacePolicyError.invalid) {
            try CrumbWorkspacePolicy.decode(Data(#"{"schema_version":"1.0"}"#.utf8), now: now)
        }
        let expired = Data(#"{"schema_version":"1.0","version":1,"expires_at":"2030-01-01T00:00:00Z","disabled_evidence":[],"hidden_reporter_fields":[],"allowed_context_keys":[]}"#.utf8)
        #expect(CrumbPolicyCache.load(data: expired, now: Date(timeIntervalSince1970: 4_000_000_000)) == nil)
    }

    @Test
    func workspacePolicyCannotEnableLocallyDisabledEvidence() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let policyURL = try #require(URL(string: "https://policy.example.invalid/sdk/v1/policy"))
        try Crumb.start(makeConfiguration(
            evidence: [.logs],
            workspacePolicy: CrumbWorkspacePolicyOptions(url: policyURL)
        ))
        Crumb.applyWorkspacePolicy(
            CrumbWorkspacePolicy(
                version: 1,
                expiresAt: Date(timeIntervalSince1970: 4_000_000_000)
            ),
            source: .fresh
        )
        #expect(try Crumb.reportSettings().evidence == [.logs])
    }

    @Test
    func customContextFollowsItsEvidenceCategory() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let policyURL = try #require(URL(string: "https://policy.example.invalid/sdk/v1/policy"))
        try Crumb.start(makeConfiguration(
            evidence: [.customContext],
            customContext: CrumbCustomContextOptions(
                values: ["account_tier": "trial"],
                allowedKeys: ["account_tier"]
            ),
            workspacePolicy: CrumbWorkspacePolicyOptions(url: policyURL)
        ))
        Crumb.applyWorkspacePolicy(
            CrumbWorkspacePolicy(
                version: 1,
                expiresAt: Date(timeIntervalSince1970: 4_000_000_000),
                disabledEvidence: [.customContext],
                allowedContextKeys: ["account_tier"]
            ),
            source: .fresh
        )

        let settings = try Crumb.reportSettings()
        #expect(settings.evidence.isEmpty)
        #expect(settings.customContext.isEmpty)
    }

    @Test
    func sanitizesCustomContextValuesBeforePersistence() {
        let sanitized = CrumbCustomContextSanitizer.sanitize(
            CrumbCustomContextOptions(
                values: ["account_tier": "Authorization: Bearer secret email=user@example.com\nnext"],
                allowedKeys: ["account_tier"]
            )
        )

        #expect(!sanitized["account_tier", default: ""].contains("secret"))
        #expect(!sanitized["account_tier", default: ""].contains("user@example.com"))
        #expect(!sanitized["account_tier", default: ""].contains("\n"))
    }

    @Test
    func buildsContractReadyReportEnvelope() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let healthURL = try #require(URL(string: "https://health.example.invalid/ping"))
        try Crumb.start(makeConfiguration(
            diagnostics: CrumbDiagnosticsOptions(healthCheckURL: healthURL)
        ))
        let input = makeReportInput()

        let envelope = try Crumb.buildReport(input)
        let root = try #require(
            JSONSerialization.jsonObject(with: envelope.data) as? [String: Any]
        )
        let release = try #require(root["release"] as? [String: Any])
        let sdk = try #require(root["sdk"] as? [String: Any])
        let diagnostics = try #require(root["diagnostics"] as? [String: Any])
        let network = try #require(diagnostics["network"] as? [String: Any])
        let logs = try #require(diagnostics["logs"] as? [String: Any])
        let stacks = try #require(diagnostics["stack_traces"] as? [String: Any])
        let privacy = try #require(root["privacy"] as? [String: Any])
        let artifacts = try #require(root["artifacts"] as? [[String: Any]])

        #expect(envelope.reportID == "rpt_0123456789ABCDEF0123456789ABCDEF")
        #expect(root["schema_version"] as? String == "1.0")
        #expect(root["report_id"] as? String == envelope.reportID)
        #expect(root["trigger"] as? String == "shake")
        #expect(release["platform"] as? String == "ios")
        #expect(release["app_version"] as? String == "1.0.0")
        #expect(release["environment"] as? String == "test")
        #expect(sdk["name"] as? String == "crumb-ios")
        #expect(sdk["version"] as? String == CrumbSDKVersion.current)
        #expect(network["cellular_generation"] as? String == "4g_lte")
        #expect((network["health_check"] as? [String: Any])?["latency_ms"] as? Int == 42)
        #expect((logs["entries"] as? [[String: Any]])?.count == 1)
        #expect((stacks["threads"] as? [[String: Any]])?.count == 1)
        #expect(privacy["diagnostics_capture"] as? String == "on_demand")
        #expect(privacy["log_capture"] as? String == "enabled")
        #expect(artifacts.first?["upload_id"] as? String == "upl_0123456789AB")
        #expect(root["reportID"] == nil)
    }

    @Test
    func recoveryReappliesDisabledEvidenceToPreviouslyCapturedContext() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        try Crumb.start(makeConfiguration(evidence: []))
        let settings = try Crumb.reportSettings()
        let context = CrumbJavaScriptFailureContext(screenContext: CrumbScreenContext(name: "Checkout", route: ["Checkout"], source: "manual"), rendering: CrumbRenderingSnapshot(source: "ios_display_link", sampleCount: 100, slowFrameCount: 2, meanFrameMs: 17, maxFrameMs: 60, lastFrameAgeMs: 20), stacks: CrumbFailureStacks(threads: [.init(index: 0, name: "Thread 0", state: "capture_thread", frames: ["SyntheticApp + 0x1234"])], truncated: false), capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            processName: "SyntheticApp", processID: 777, cpuUsagePercent: 12,
            residentMemoryBytes: 12_000_000, physicalFootprintBytes: 10_000_000,
            threadCount: 12, thermalState: "nominal", networkStatus: "reachable",
            networkTransport: "wifi", networkExpensive: false, networkConstrained: false)
        var crash = CrumbJavaScriptCrash(recordID: "jsc_0123456789ABCDEF", fingerprint: "0123456789abcdef",
            source: "javascript", kind: "exception", type: "Error", message: "Synthetic failure", stack: nil,
            occurredAt: context.capturedAt, release: .init(appVersion: "1", nativeBuild: "1", bundleVersion: nil),
            breadcrumbs: [.init(timestamp: context.capturedAt, source: "crumb", category: "test", message: "previously allowed")],
            context: [:], isFatal: true, nativeTerminationWrapperObserved: false)
        crash.failureContext = context
        let input = CrumbJavaScriptCrashRecovery.recoveryInput(crash: crash, settings: settings)
        #expect(input.diagnostics.processID == 777)
        #expect(input.diagnostics.capturedAt == context.capturedAt)
        let envelope = try CrumbReportEnvelopeBuilder.build(settings: settings, input: input)
        let root = try #require(JSONSerialization.jsonObject(with: envelope.data) as? [String: Any])
        let diagnostics = try #require(root["diagnostics"] as? [String: Any])
        let recovered = try #require(root["javascript_crash"] as? [String: Any])
        #expect((recovered["breadcrumbs"] as? [Any])?.isEmpty == true)
        #expect(diagnostics["cpu_usage_percent"] == nil)
        #expect(diagnostics["memory"] == nil)
        #expect((diagnostics["network"] as? [String: Any])?["status"] as? String == "unknown")
        let disabledSnapshot = CrumbJavaScriptFailureContext.capture(settings: settings)
        #expect(disabledSnapshot.cpuUsagePercent == nil)
        #expect(disabledSnapshot.residentMemoryBytes == nil)
        #expect(disabledSnapshot.rendering == nil)
        #expect(diagnostics["rendering"] == nil)
        #expect(diagnostics["screen_context"] == nil)
        #expect(disabledSnapshot.screenContext == nil)
        #expect(disabledSnapshot.stacks == nil)
        #expect((diagnostics["stack_traces"] as? [String: Any])?["threads"] as? [String] == [])
        #expect(root["schema_version"] as? String == "1.0")
        #expect(disabledSnapshot.threadCount == nil)
        #expect(disabledSnapshot.networkStatus == "unknown")
    }

    @Test
    func buildsRecoveredJavaScriptCrashAsOneStructuredOccurrence() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        try Crumb.start(makeConfiguration(
            diagnostics: CrumbDiagnosticsOptions(javascriptCrashCaptureEnabled: true)
        ))
        let crash = CrumbJavaScriptCrash(
            recordID: "jsc_0123456789ABCDEF",
            fingerprint: "0123456789abcdef",
            source: "javascript",
            kind: "exception",
            type: "TypeError",
            message: "JS exploded",
            stack: "TypeError: JS exploded\n    at screen (bundle.js:10:4)",
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000),
            release: CrumbJavaScriptCrashRelease(
                appVersion: "1.2.3",
                nativeBuild: "42",
                bundleVersion: "ota-17"
            ),
            breadcrumbs: [],
            context: ["account_tier": "trial"],
            isFatal: true,
            nativeTerminationWrapperObserved: true
        )

        let envelope = try Crumb.buildReport(
            CrumbReportBuildInput(
                reportID: Crumb.newReportID(),
                trigger: .programmatic,
                triggeredAt: crash.occurredAt,
                submittedAt: crash.occurredAt.addingTimeInterval(2),
                runtime: CrumbReportRuntime(
                    osVersion: "18.0",
                    deviceFamily: "iPhone",
                    locale: "en-US",
                    timezone: "Europe/Athens"
                ),
                category: "Bug",
                description: "Recovered JavaScript failure",
                diagnostics: makeDiagnostics(at: crash.occurredAt, healthCheckSucceeded: true),
                screenshotCapture: .disabledByConfiguration,
                screenshotMasking: .notApplicable,
                javascriptCrash: crash
            )
        )
        let root = try #require(JSONSerialization.jsonObject(with: envelope.data) as? [String: Any])
        let recovered = try #require(root["javascript_crash"] as? [String: Any])
        #expect(root["trigger"] as? String == "javascript_crash")
        #expect(recovered["source"] as? String == "javascript")
        #expect(recovered["message"] as? String == "JS exploded")
        #expect(recovered["native_termination_wrapper_observed"] as? Bool == true)
    }

    @Test
    func preservesDeviceConnectivityWhenTheCrumbAPIIsUnavailable() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        let healthURL = try #require(URL(string: "https://health.example.invalid/ping"))
        try Crumb.start(makeConfiguration(
            diagnostics: CrumbDiagnosticsOptions(healthCheckURL: healthURL)
        ))

        let envelope = try Crumb.buildReport(makeReportInput(healthCheckSucceeded: false))
        let root = try #require(
            JSONSerialization.jsonObject(with: envelope.data) as? [String: Any]
        )
        let diagnostics = try #require(root["diagnostics"] as? [String: Any])
        let network = try #require(diagnostics["network"] as? [String: Any])
        let health = try #require(network["health_check"] as? [String: Any])

        #expect(network["status"] as? String == "reachable")
        #expect(health["succeeded"] as? Bool == false)
        #expect(health["status_code"] == nil)
        #expect(health["failure"] as? String == "timeout")
    }

    @Test
    func rejectsReportWithReversedTimestamps() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        try Crumb.start(makeConfiguration())
        let input = makeReportInput(
            triggeredAt: Date(timeIntervalSince1970: 1_700_000_002),
            submittedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        #expect(throws: CrumbReportEnvelopeError.invalidTimestampOrder) {
            try Crumb.buildReport(input)
        }
    }

    @Test
    func rejectsReportWithInvalidArtifactManifest() throws {
        Crumb.resetForTesting()
        defer { Crumb.resetForTesting() }
        try Crumb.start(makeConfiguration())

        #expect(throws: CrumbReportEnvelopeError.invalidArtifact) {
            try Crumb.buildReport(makeReportInput(artifactKind: "video"))
        }
    }

    private func makeReportInput(
        triggeredAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        submittedAt: Date = Date(timeIntervalSince1970: 1_700_000_002),
        artifactKind: String = "screenshot",
        healthCheckSucceeded: Bool = true,
        javascriptCrash: CrumbJavaScriptCrash? = nil,
        diagnosticsOverride: CrumbDiagnosticsSnapshot? = nil
    ) -> CrumbReportBuildInput {
        let reportID = CrumbReportEnvelopeBuilder.makeReportID(
            uuid: UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        )
        return CrumbReportBuildInput(
            reportID: reportID,
            trigger: .shake,
            triggeredAt: triggeredAt,
            submittedAt: submittedAt,
            runtime: CrumbReportRuntime(
                osVersion: "18.0",
                deviceFamily: "iPhone",
                locale: "en-US",
                timezone: "Europe/Athens"
            ),
            category: "Bug",
            description: "Checkout froze after tapping Pay",
            diagnostics: diagnosticsOverride ?? makeDiagnostics(
                at: triggeredAt.addingTimeInterval(1),
                healthCheckSucceeded: healthCheckSucceeded
            ),
            screenshotCapture: .enabled,
            screenshotMasking: .applied,
            artifacts: [
                CrumbArtifactManifest(
                    id: "art_0123456789AB",
                    kind: artifactKind,
                    mimeType: "image/png",
                    byteSize: 128,
                    sha256: String(repeating: "a", count: 64),
                    redactionState: "masked",
                    uploadID: "upl_0123456789AB"
                )
            ],
            javascriptCrash: javascriptCrash
        )
    }

    private func makeDiagnostics(
        at capturedAt: Date,
        healthCheckSucceeded: Bool
    ) -> CrumbDiagnosticsSnapshot {
        CrumbDiagnosticsSnapshot(
            capturedAt: capturedAt,
            location: "CheckoutViewController",
            processName: "CrumbDemo",
            processID: 42,
            cpuUsagePercent: 17.5,
            residentMemoryBytes: 50_000_000,
            physicalFootprintBytes: 70_000_000,
            thermalState: "nominal",
            threadCount: 4,
            busiestThreads: [
                CrumbThreadDiagnostic(id: 7, name: "main", state: "running", cpuUsagePercent: 12.5)
            ],
            gpuStatus: "unavailable_on_demand",
            network: CrumbNetworkDiagnostic(
                status: "reachable",
                transport: "cellular",
                cellularGeneration: "4G/LTE",
                isExpensive: true,
                isConstrained: false,
                healthCheck: CrumbHealthCheckDiagnostic(
                    host: "api.crumb.dev",
                    succeeded: healthCheckSucceeded,
                    statusCode: healthCheckSucceeded ? 204 : nil,
                    latencyMilliseconds: healthCheckSucceeded ? 42 : 1_250,
                    failure: healthCheckSucceeded ? nil : "timeout"
                )
            ),
            logs: CrumbLogDiagnostic(
                status: .captured,
                sources: ["application"],
                entries: [
                    CrumbLogEntry(
                        timestamp: capturedAt,
                        level: .error,
                        category: "checkout",
                        message: "Payment request timed out"
                    )
                ],
                truncated: false,
                droppedEntryCount: 0,
                failures: []
            ),
            stackTraces: CrumbStackTraceDiagnostic(
                status: .captured,
                scope: "managed_threads",
                threads: [
                    CrumbThreadStackDiagnostic(
                        id: 7,
                        name: "main",
                        state: "running",
                        frames: ["CheckoutViewController.pay()"]
                    )
                ],
                truncated: false,
                unavailableReason: nil
            )
        )
    }

    private func makeConfiguration(
        projectKey: String = "project_write_key",
        environment: String = "test",
        release: CrumbRelease = CrumbRelease(appVersion: "1.0.0", nativeBuild: "1"),
        invocation: Set<CrumbInvocation> = [.shake, .programmatic],
        capture: CrumbCaptureOptions = .init(),
        diagnostics: CrumbDiagnosticsOptions = .init(),
        privacy: CrumbPrivacyOptions = .init(),
        upload: CrumbUploadOptions = .init(),
        reporter: CrumbReporterOptions = .init(),
        evidence: Set<CrumbEvidenceCategory> = Set(CrumbEvidenceCategory.allCases),
        application: CrumbApplicationMetadata = .init(),
        customContext: CrumbCustomContextOptions = .init(),
        workspacePolicy: CrumbWorkspacePolicyOptions = .init()
    ) -> CrumbConfiguration {
        CrumbConfiguration(
            projectKey: projectKey,
            environment: environment,
            release: release,
            invocation: invocation,
            capture: capture,
            diagnostics: diagnostics,
            privacy: privacy,
            upload: upload,
            reporter: reporter,
            evidence: evidence,
            application: application,
            customContext: customContext,
            workspacePolicy: workspacePolicy
        )
    }
}
