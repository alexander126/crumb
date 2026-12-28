import Foundation
import Testing
@testable import CrumbCore

@Suite(.serialized)
struct CrumbJavaScriptCrashStoreTests {
    @Test
    func freezesNativeDefaultsWhenJavaScriptOnlyProvidesBundleIdentity() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        var payload = try #require(JSONSerialization.jsonObject(with: Data(recordJSON(source: "javascript", kind: "exception").utf8)) as? [String: Any])
        payload["release"] = ["bundle_version": "embedded-build"]
        let json = try #require(String(data: JSONSerialization.data(withJSONObject: payload), encoding: .utf8))
        #expect(store.record(json, release: CrumbRelease(appVersion: "1.2.3", nativeBuild: "42", bundleVersion: "native-fallback")))
        let reopened = CrumbJavaScriptCrashStore(rootURL: root)
        let record = try #require(reopened.records().first)
        #expect(record.release.appVersion == "1.2.3")
        #expect(record.release.nativeBuild == "42")
        #expect(record.release.bundleVersion == "embedded-build")
    }

    @Test
    func deduplicatesNativeTerminationWrapperWithoutLosingJavaScriptCause() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)

        #expect(store.record(recordJSON(source: "javascript", kind: "exception")))
        #expect(store.record(recordJSON(source: "native_termination_wrapper", kind: "native_termination_wrapper")))

        let records = store.records()
        let record = try #require(records.first)
        #expect(records.count == 1)
        #expect(record.source == "javascript")
        #expect(record.kind == "exception")
        #expect(record.type == "TypeError")
        #expect(record.message == "JS exploded")
        #expect(record.stack?.contains("bundle.js") == true)
        #expect(record.isFatal)
        #expect(record.nativeTerminationWrapperObserved)
    }

    @Test
    func sanitizesCrashFieldsAndNeverStoresUnallowlistedContext() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)

        #expect(store.record(recordJSON(
            source: "javascript",
            kind: "unhandled_rejection",
            message: "Bearer secret-value user@example.invalid"
        )))

        let record = try #require(store.records().first)
        #expect(record.message.contains("[REDACTED]"))
        #expect(record.message.contains("[REDACTED_EMAIL]"))
        #expect(record.context == ["account_tier": "trial"])
        #expect(record.breadcrumbs.count == 1)
    }

    @Test
    func rejectsNewRecordsAtTheBoundWithoutEvictingExistingOccurrences() {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(
            rootURL: root,
            limits: CrumbJavaScriptCrashStoreLimits(
                maximumRecords: 1,
                maximumTotalBytes: 65_536,
                maximumRecordBytes: 65_536,
                maximumBreadcrumbs: 8,
                maximumBreadcrumbBytes: 4_096
            )
        )

        #expect(store.record(recordJSON(recordID: "jsc_AAAAAAAAAAAAAAAA", fingerprint: "aaaaaaaaaaaaaaaa")))
        #expect(!store.record(recordJSON(recordID: "jsc_BBBBBBBBBBBBBBBB", fingerprint: "bbbbbbbbbbbbbbbb")))
        #expect(store.records().map(\.recordID) == ["jsc_AAAAAAAAAAAAAAAA"])
    }

    @Test
    func skipsCorruptFilesAndRecoversValidOccurrences() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(
            to: root.appendingPathComponent("jsc_corruptcorruptcorrupt.json")
        )
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        #expect(store.record(recordJSON()))

        let records = store.records()
        #expect(records.count == 1)
        #expect(!FileManager.default.fileExists(
            atPath: root.appendingPathComponent("jsc_corruptcorruptcorrupt.json").path
        ))
    }

    @Test
    func preservesOriginalFailureContextAcrossRestartAndDeduplication() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = failureContext()
        #expect(CrumbJavaScriptCrashStore(rootURL: root).record(recordJSON(), failureContext: context))
        let reopened = CrumbJavaScriptCrashStore(rootURL: root)
        #expect(reopened.record(recordJSON(source: "native_termination_wrapper", kind: "native_termination_wrapper")))
        let record = try #require(reopened.records().first)
        #expect(record.failureContext == context)
        let diagnostics = try #require(record.failureContext?.diagnostics())
        #expect(diagnostics.processID == 777)
        #expect(diagnostics.capturedAt == context.capturedAt)
        #expect(diagnostics.residentMemoryBytes == 12_000_000)
        #expect(diagnostics.location == "react_native_javascript_failure")
        #expect(diagnostics.network.transport == "wifi")
        #expect(diagnostics.stackTraces.status == .unavailable)
    }

    @Test
    func optionalContextNeverDisplacesTheCoreCrashAtTheSizeLimit() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let json = recordJSON()
        let store = CrumbJavaScriptCrashStore(rootURL: root, limits: .init(maximumRecordBytes: json.utf8.count))
        #expect(store.record(json, failureContext: failureContext()))
        #expect(store.records().count == 1)
        let stored = try Data(contentsOf: root.appendingPathComponent("jsc_0123456789ABCDEF.json"))
        #expect(stored.count <= json.utf8.count)
        #expect(store.records().first?.stack != nil)
    }

    @Test
    func dropsMalformedOptionalContextWithoutDeletingTheFailure() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        #expect(store.record(recordJSON(), failureContext: failureContext()))
        let url = root.appendingPathComponent("jsc_0123456789ABCDEF.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["failure_context"] = ["processID": "invalid"]
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        #expect(store.records().count == 1)
        #expect(store.records().first?.failureContext == nil)
    }

    @Test
    func nativeContextCannotBeInjectedByJavaScriptAndDisabledLogsAreNotPersisted() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        #expect(store.record(recordJSON(), failureContext: failureContext()))
        let persisted = try String(contentsOf: root.appendingPathComponent("jsc_0123456789ABCDEF.json"), encoding: .utf8)
        #expect(store.remove(recordID: "jsc_0123456789ABCDEF"))
        #expect(store.record(persisted, includeBreadcrumbs: false))
        let crash = try #require(store.records().first)
        #expect(crash.failureContext == nil)
        #expect(crash.breadcrumbs.isEmpty)
    }

    @Test
    func totalStoreBudgetDropsOnlyTheIncomingOptionalSnapshot() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = CrumbJavaScriptCrashStore(rootURL: root)
        #expect(seed.record(recordJSON(), failureContext: failureContext()))
        let existingBytes = try Data(contentsOf: root.appendingPathComponent("jsc_0123456789ABCDEF.json")).count
        let json = recordJSON(recordID: "jsc_AAAAAAAAAAAAAAAA", fingerprint: "aaaaaaaaaaaaaaaa")
        let budget = existingBytes + json.utf8.count
        let constrained = CrumbJavaScriptCrashStore(rootURL: root, limits: .init(
            maximumRecords: 50, maximumTotalBytes: budget, maximumRecordBytes: budget,
            maximumBreadcrumbs: 32, maximumBreadcrumbBytes: 16_384))
        #expect(constrained.record(json, failureContext: failureContext()))
        let records = constrained.records()
        #expect(records.count == 2)
        #expect(records.first(where: { $0.recordID == "jsc_0123456789ABCDEF" })?.failureContext != nil)
        #expect(records.first(where: { $0.recordID == "jsc_AAAAAAAAAAAAAAAA" })?.failureContext == nil)
    }

    @Test
    func stacksSurviveRestartAndAreDroppedBeforeMetricsAtTheRecordLimit() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        #expect(store.record(recordJSON(), failureContext: failureContext()))
        let metricsBytes = try Data(contentsOf: root.appendingPathComponent("jsc_0123456789ABCDEF.json")).count
        #expect(store.remove(recordID: "jsc_0123456789ABCDEF"))
        var context = failureContext()
        context.screenContext = CrumbScreenContext(name: "Checkout", route: ["Shop", "Checkout"], source: "react_navigation")
        context.rendering = CrumbRenderingSnapshot(source: "ios_display_link", sampleCount: 100, slowFrameCount: 2, meanFrameMs: 17, maxFrameMs: 60, lastFrameAgeMs: 20)
        context.stacks = CrumbFailureStacks(threads: [.init(index: 0, name: "Thread 0", state: "capture_thread", frames: ["SyntheticApp + 0x1234"])], truncated: false)
        #expect(store.record(recordJSON(), failureContext: context))
        #expect(CrumbJavaScriptCrashStore(rootURL: root).records().first?.failureContext?.screenContext == context.screenContext)
        #expect(CrumbJavaScriptCrashStore(rootURL: root).records().first?.failureContext?.stacks == context.stacks)
        #expect(CrumbJavaScriptCrashStore(rootURL: root).records().first?.failureContext?.rendering == context.rendering)
        #expect(store.remove(recordID: "jsc_0123456789ABCDEF"))
        let limited = CrumbJavaScriptCrashStore(rootURL: root, limits: .init(maximumRecordBytes: metricsBytes))
        #expect(limited.record(recordJSON(), failureContext: context))
        #expect(limited.records().first?.failureContext?.rendering == nil)
        #expect(limited.records().first?.failureContext?.stacks == nil)
        #expect(limited.records().first?.failureContext?.processID == 777)
        #expect(limited.records().first?.stack != nil)
    }

    /// `record` runs on the JavaScript thread, so it must not pay to sanitize every pending failure
    /// the way `records()` does. The bound is relative: both run on the same store and machine.
    @Test
    func recordingDoesNotReloadEveryPendingFailure() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        let message = String(repeating: "GET /v1/orders?page=3 status 200 token=abc123 ", count: 80)
        for index in 0..<49 { #expect(store.record(pendingJSON(index, message: message))) }

        func fastest(_ body: () -> Void) -> UInt64 {
            (0..<3).map { _ in
                let start = DispatchTime.now().uptimeNanoseconds
                body()
                return DispatchTime.now().uptimeNanoseconds - start
            }.min()!
        }
        let loadingAll = fastest { #expect(store.records().count == 49) }
        let recording = fastest {
            #expect(store.record(pendingJSON(49, message: message)))
            #expect(store.remove(recordID: pendingID(49)))
        }
        #expect(recording < loadingAll / 3, "record took \(recording) ns, loading every record \(loadingAll) ns")
    }

    @Test
    func recordingRemovesEveryKindOfCorruptFileSoNoneKeepsASlot() throws {
        let valid = pendingJSON(1)
        let corrupt: [(String, String)] = [
            ("truncated", String(valid.prefix(valid.count / 2))),
            ("empty", ""),
            ("oversized", valid + String(repeating: " ", count: 32_768)),
            ("schema", valid.replacingOccurrences(of: "\"1.0\"", with: "\"2.0\"")),
            ("record ID", valid.replacingOccurrences(of: pendingID(1), with: "short")),
            ("fingerprint", valid.replacingOccurrences(of: pendingFingerprint(1), with: "not-hex")),
            ("source", valid.replacingOccurrences(of: "\"javascript\",\n  \"kind\"", with: "\"other\",\n  \"kind\"")),
            ("kind", valid.replacingOccurrences(of: "\"exception\"", with: "\"other\"")),
            ("date", valid.replacingOccurrences(of: "2026-09-02T12:00:00Z", with: "yesterday")),
            ("blank type", valid.replacingOccurrences(of: "\"TypeError\"", with: "\" \"")),
            ("blank message", valid.replacingOccurrences(of: "JS exploded\"", with: "\"")),
            ("control-only message", valid.replacingOccurrences(of: "\"JS exploded\"", with: "\" \\u0007\\u007f\\n\"")),
            ("wrong type", valid.replacingOccurrences(of: "\"ota-17\"", with: "17")),
        ]
        for (name, contents) in corrupt {
            #expect(contents != valid, "\(name)")
            let root = temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("\(pendingID(1)).json")
            try Data(contents.utf8).write(to: file)
            // The only slot is free again as soon as the corrupt file is gone.
            let store = CrumbJavaScriptCrashStore(rootURL: root, limits: .init(maximumRecords: 1))
            #expect(store.record(pendingJSON(2)), "\(name)")
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(name)")
            #expect(store.records().map(\.recordID) == [pendingID(2)], "\(name)")
        }
    }

    @Test
    func mergesIntoOnlyTheMatchingRecordAmongManyAndSeesEditsFromAnotherStore() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CrumbJavaScriptCrashStore(rootURL: root)
        let other = CrumbJavaScriptCrashStore(rootURL: root)
        for index in 0..<6 { #expect((index % 2 == 0 ? store : other).record(pendingJSON(index))) }
        func contents() throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: root.path).map {
                ($0, try Data(contentsOf: root.appendingPathComponent($0)))
            })
        }
        var before = try contents()
        #expect(store.record(recordJSON(
            recordID: "jsc_AAAAAAAAAAAAAAAA", fingerprint: pendingFingerprint(3).uppercased(),
            source: "native_termination_wrapper", kind: "native_termination_wrapper"
        )))
        var after = try contents()
        let merged = "\(pendingID(3)).json"
        #expect(before.removeValue(forKey: merged) != after.removeValue(forKey: merged))
        #expect(before == after)
        #expect(store.records().first { $0.recordID == pendingID(3) }?.nativeTerminationWrapperObserved == true)

        // Nothing is remembered between calls: a record removed elsewhere is recorded anew.
        #expect(other.remove(recordID: pendingID(4)))
        #expect(store.record(pendingJSON(7, fingerprint: pendingFingerprint(4))))
        #expect(store.records().contains { $0.recordID == pendingID(7) })
        #expect(store.records().count == 6)
    }

    private func pendingID(_ index: Int) -> String { "jsc_" + String(format: "%032d", index) }
    private func pendingFingerprint(_ index: Int) -> String { String(format: "%015xf", index) }
    private func pendingJSON(_ index: Int, fingerprint: String? = nil, message: String = "JS exploded") -> String {
        recordJSON(recordID: pendingID(index), fingerprint: fingerprint ?? pendingFingerprint(index), message: message)
    }

    private func failureContext() -> CrumbJavaScriptFailureContext {
        .init(capturedAt: Date(timeIntervalSince1970: 1_788_350_400), processName: "SyntheticApp", processID: 777,
              cpuUsagePercent: 0, residentMemoryBytes: 12_000_000, physicalFootprintBytes: 15_000_000,
              threadCount: 12, thermalState: "nominal", networkStatus: "reachable", networkTransport: "wifi",
              networkExpensive: false, networkConstrained: false)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("crumb-js-crash-tests-\(UUID().uuidString)", isDirectory: true)
    }

    private func recordJSON(
        recordID: String = "jsc_0123456789ABCDEF",
        fingerprint: String = "0123456789abcdef",
        source: String = "javascript",
        kind: String = "exception",
        message: String = "JS exploded"
    ) -> String {
        """
        {
          "schema_version": "1.0",
          "record_id": "\(recordID)",
          "fingerprint": "\(fingerprint)",
          "source": "\(source)",
          "kind": "\(kind)",
          "type": "TypeError",
          "message": "\(message)",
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
        """
    }
}
