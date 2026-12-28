import Foundation
import Testing
@testable import CrumbCore

/// Recovery against real stores and queues on temporary roots.
@Suite(.serialized)
struct CrumbJavaScriptCrashRecoveryTests {
    private static let owner = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    @Test
    func aFullQueueLeavesPendingFailuresUnreadUntilThereIsRoom() async throws {
        let (root, store, queue) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await fill(queue)
        #expect(store.record(crashJSON(1)))
        #expect(store.record(crashJSON(2)))
        // Reading the store deletes a corrupt record, so one that survives shows that nothing was read.
        let corrupt = root.appendingPathComponent("crashes/jsc_corruptcorruptcorrupt.json")
        try Data("not-json".utf8).write(to: corrupt)
        let pending = store.pendingRecordIDs().sorted()

        #expect(await !CrumbJavaScriptCrashRecovery.recover(settings: settings, store: store, queue: queue))
        #expect(store.pendingRecordIDs().sorted() == pending)
        #expect(FileManager.default.fileExists(atPath: corrupt.path))
        #expect(try await queue.reports().map(\.reportID).sorted() == [Self.queuedID(1), Self.queuedID(2)])

        try await queue.remove(reportID: Self.queuedID(1))
        #expect(await CrumbJavaScriptCrashRecovery.recover(settings: settings, store: store, queue: queue))
        #expect(store.records().map(\.recordID) == [Self.crashID(2)])
        #expect(try await queue.reports().map(\.reportID).sorted() == [Self.reportID(1), Self.queuedID(2)].sorted())
        #expect(!FileManager.default.fileExists(atPath: corrupt.path))

        try await queue.remove(reportID: Self.queuedID(2))
        #expect(await CrumbJavaScriptCrashRecovery.recover(settings: settings, store: store, queue: queue))
        #expect(store.records().isEmpty)
        #expect(try await queue.reports().map(\.reportID).sorted() == [Self.reportID(1), Self.reportID(2)])
    }

    @Test
    func aFullQueueStillReleasesAFailureThatIsAlreadyQueued() async throws {
        let (root, store, queue) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(store.record(crashJSON(1)))
        #expect(await CrumbJavaScriptCrashRecovery.recover(settings: settings, store: store, queue: queue))
        try await queue.enqueue(envelope: envelope(Self.queuedID(1)), artifacts: [])
        // The process stopped after the report was queued and before the failure left the store.
        #expect(store.record(crashJSON(1)))
        #expect(store.record(crashJSON(2)))

        #expect(await CrumbJavaScriptCrashRecovery.recover(settings: settings, store: store, queue: queue))
        #expect(store.records().map(\.recordID) == [Self.crashID(2)])
        #expect(try await queue.reports().count == 2)
    }

    private static func crashID(_ number: Int) -> String { "jsc_Pending" + String(format: "%017d", number) }
    private static func reportID(_ number: Int) -> String { "rpt_Pending" + String(format: "%017d", number) }
    private static func queuedID(_ number: Int) -> String { "rpt_Queued" + String(format: "%018d", number) }

    private func fixture() throws -> (URL, CrumbJavaScriptCrashStore, CrumbReportQueue) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crumb-js-recovery-tests-\(UUID().uuidString)", isDirectory: true)
        return (
            root,
            CrumbJavaScriptCrashStore(rootURL: root.appendingPathComponent("crashes", isDirectory: true)),
            CrumbReportQueue(
                rootURL: root.appendingPathComponent("queue", isDirectory: true),
                limits: .init(maximumReports: 2),
                ownerFingerprint: Self.owner
            )
        )
    }

    private func fill(_ queue: CrumbReportQueue) async throws {
        for number in 1...2 { try await queue.enqueue(envelope: envelope(Self.queuedID(number)), artifacts: []) }
    }

    private func envelope(_ reportID: String) -> CrumbSerializedReportEnvelope {
        .init(reportID: reportID, submittedAt: Date(timeIntervalSince1970: 1_788_350_400),
              data: Data(#"{"schema_version":"1.0","report_id":"\#(reportID)","artifacts":[]}"#.utf8))
    }

    private var settings: CrumbReportSettings {
        CrumbReportSettings(
            environment: "test", release: .init(appVersion: "1.0.0", nativeBuild: "1"), invocation: [.programmatic],
            capture: .init(screenshot: false), diagnostics: .init(javascriptCrashCaptureEnabled: true), privacy: .init(),
            reporter: .init(), evidence: [], application: .init(), customContext: [:],
            policyStatus: .notConfigured, workspacePolicyVersion: nil
        )
    }

    private func crashJSON(_ number: Int) -> String {
        """
        {"schema_version":"1.0","record_id":"\(Self.crashID(number))","fingerprint":"\(String(format: "%016x", number))",
        "source":"javascript","kind":"exception","type":"Error","message":"Synthetic failure \(number)",
        "occurred_at":"2026-09-02T12:00:0\(number)Z","release":{},"breadcrumbs":[],"context":{},
        "is_fatal":true,"native_termination_wrapper_observed":false}
        """
    }
}
