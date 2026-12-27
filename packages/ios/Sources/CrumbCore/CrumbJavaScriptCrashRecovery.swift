import Foundation

package enum CrumbJavaScriptCrashRecovery {
    package static func recover(settings: CrumbReportSettings) async -> Bool {
        await recover(settings: settings, store: .shared, queue: .shared)
    }

    package static func recover(
        settings: CrumbReportSettings,
        store: CrumbJavaScriptCrashStore,
        queue: CrumbReportQueue
    ) async -> Bool {
        // A full queue refuses every new report, so reading and sanitizing the pending failures would
        // change nothing: they stay pending for a later launch. One that is already queued still has to
        // leave the store, which the full pass below does.
        let pendingIDs = store.pendingRecordIDs()
        if !pendingIDs.isEmpty, (try? await queue.isAtReportLimit()) == true, let queued = try? await queue.reports() {
            let queuedIDs = Set(queued.map(\.reportID))
            guard pendingIDs.contains(where: { queuedIDs.contains(recoveryReportID(for: $0)) }) else { return false }
        }
        let pending = store.records()
        guard !pending.isEmpty else { return false }

        var recovered = false
        for crash in pending {
            let reportID = recoveryReportID(for: crash.recordID)
            if let queued = try? await queue.reports(),
               queued.contains(where: { $0.reportID == reportID }) {
                recovered = store.remove(recordID: crash.recordID) || recovered
                continue
            }
            let input = recoveryInput(crash: crash, settings: settings)

            do {
                let envelope = try CrumbReportEnvelopeBuilder.build(settings: settings, input: input)
                _ = try await queue.enqueue(envelope: envelope, artifacts: [])
                if store.remove(recordID: crash.recordID) {
                    recovered = true
                }
            } catch {
                // Queue-full, corruption, or storage errors leave the crash
                // occurrence pending for a later launch.
            }
        }
        return recovered
    }

    package static func recoveryInput(crash: CrumbJavaScriptCrash, settings: CrumbReportSettings) -> CrumbReportBuildInput {
        let release = CrumbRelease(
            appVersion: crash.release.appVersion ?? settings.release.appVersion,
            nativeBuild: crash.release.nativeBuild ?? settings.release.nativeBuild,
            bundleVersion: crash.release.bundleVersion ?? settings.release.bundleVersion
        )
        let reportCrash = CrumbJavaScriptCrash(
            recordID: crash.recordID,
            fingerprint: crash.fingerprint,
            source: crash.source,
            kind: crash.kind,
            type: crash.type,
            message: crash.message,
            stack: crash.stack,
            occurredAt: crash.occurredAt,
            release: CrumbJavaScriptCrashRelease(
                appVersion: release.appVersion,
                nativeBuild: release.nativeBuild,
                bundleVersion: release.bundleVersion
            ),
            breadcrumbs: settings.diagnostics.logs.enabled && settings.evidence.contains(.logs) ? crash.breadcrumbs : [],
            context: settings.evidence.contains(.customContext)
                ? crash.context.filter { settings.customContext[$0.key] != nil }
                : [:],
            isFatal: crash.isFatal,
            nativeTerminationWrapperObserved: crash.nativeTerminationWrapperObserved
        )
        let occurredAt = crash.occurredAt
        let description = "JavaScript \(crash.kind): \(crash.message)"
        return CrumbReportBuildInput(
            reportID: recoveryReportID(for: crash.recordID),
            trigger: .programmatic,
            triggeredAt: occurredAt,
            submittedAt: Date(),
            runtime: recoveryRuntime(),
            category: "Bug",
            description: String(description.prefix(4_000)),
            diagnostics: crash.failureContext?.diagnostics() ?? recoveryDiagnostics(),
            screenshotCapture: .disabledByConfiguration,
            screenshotMasking: .notApplicable,
            customContext: settings.customContext,
            policyStatus: settings.policyStatus,
            workspacePolicyVersion: settings.workspacePolicyVersion,
            javascriptCrash: reportCrash
        )
    }

    private static func recoveryReportID(for recordID: String) -> String {
        "rpt_" + String(recordID.dropFirst(4))
    }

    private static func recoveryRuntime() -> CrumbReportRuntime {
        #if os(iOS)
        let deviceFamily = "iOS"
        #else
        let deviceFamily = "Apple"
        #endif
        return CrumbReportRuntime(
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString.prefix(64).description,
            deviceFamily: deviceFamily,
            locale: Locale.current.identifier.prefix(64).description,
            timezone: TimeZone.current.identifier.prefix(128).description
        )
    }

    private static func recoveryDiagnostics() -> CrumbDiagnosticsSnapshot {
        CrumbDiagnosticsSnapshot(
            capturedAt: Date(),
            location: "react_native_recovery",
            processName: "react-native",
            processID: ProcessInfo.processInfo.processIdentifier,
            cpuUsagePercent: nil,
            residentMemoryBytes: nil,
            physicalFootprintBytes: nil,
            thermalState: "unavailable",
            threadCount: 0,
            busiestThreads: [],
            gpuStatus: "unavailable",
            network: CrumbNetworkDiagnostic(
                status: "unknown",
                transport: "unknown",
                cellularGeneration: nil,
                isExpensive: false,
                isConstrained: false,
                healthCheck: nil
            ),
            logs: CrumbLogDiagnostic(
                status: .unavailable,
                sources: [],
                entries: [],
                truncated: false,
                droppedEntryCount: 0,
                failures: []
            ),
            stackTraces: CrumbStackTraceDiagnostic(
                status: .unavailable,
                scope: "none",
                threads: [],
                truncated: false,
                unavailableReason: "unavailable_during_recovery"
            )
        )
    }
}
