import CryptoKit
import Foundation
import Testing
@testable import CrumbCore

/// One report that keeps failing must not hold back the reports queued behind it.
struct CrumbFailingReportUploadTests {
    @Test(arguments: [
        ("init", 500), ("init", 502), ("artifact", 403), ("artifact", 500), ("complete", 500)
    ])
    func deliversTheOtherReportsPastOneThatFails(operation: String, status: Int) async throws {
        let rig = try await Rig(reportCount: 5)
        defer { rig.removeFiles() }
        let failing = rig.reportIDs[0]
        await rig.transport.fail([failing], operation: operation, with: .status(status))

        let result = await rig.worker().runPass()

        #expect(result.uploadedReportCount == 4)
        #expect(result.remainingReportCount == 1)
        #expect(result.shouldRetry)
        #expect(!result.wasCancelled)
        #expect(await rig.transport.completed == Array(rig.reportIDs.dropFirst()))
        let retained = try #require(try await rig.queue.reports().first)
        #expect(retained.reportID == failing)
        #expect(retained.state == .failed)
        #expect(retained.attemptCount == 1)
        #expect(retained.lastError == "\(operation).http_\(status)")

        await rig.transport.recover()
        let recovered = await rig.worker().runPass()
        #expect(recovered.uploadedReportCount == 1)
        #expect(recovered.remainingReportCount == 0)
        #expect(!recovered.shouldRetry)
    }

    @Test(arguments: [
        FailingReportTransport.Failure.offline, .status(408), .status(425), .status(429), .status(503)
    ])
    func aConnectionWideFailureEndsThePassAfterOneRequest(failure: FailingReportTransport.Failure) async throws {
        let rig = try await Rig(reportCount: 5)
        defer { rig.removeFiles() }
        await rig.transport.fail(rig.reportIDs, operation: "init", with: failure)

        let result = await rig.worker().runPass()

        #expect(result.shouldRetry)
        #expect(result.remainingReportCount == 5)
        #expect(await rig.transport.initialized == [rig.reportIDs[0]])
        #expect(try await rig.queue.reports().map(\.attemptCount) == [1, 0, 0, 0, 0])
    }

    @Test
    func aServerRejectingEveryReportReceivesAFewRequestsPerPass() async throws {
        let rig = try await Rig(reportCount: 10)
        defer { rig.removeFiles() }
        await rig.transport.fail(rig.reportIDs, operation: "init", with: .status(500))
        let worker = rig.worker()

        for pass in 1...4 {
            let result = await worker.runPass()
            #expect(result.shouldRetry)
            #expect(result.remainingReportCount == 10)
            #expect(await rig.transport.initialized.count == pass * 3)
        }
        // Each pass took the reports with the fewest attempts, oldest first.
        #expect(await rig.transport.initialized == rig.reportIDs + rig.reportIDs.prefix(2))
    }

    @Test
    func moreFailingReportsThanOnePassToleratesCannotBlockTheRest() async throws {
        let rig = try await Rig(reportCount: 12)
        defer { rig.removeFiles() }
        let failing = Array(rig.reportIDs.prefix(7))
        await rig.transport.fail(failing, operation: "init", with: .status(500))

        // A new worker each time: the order comes from the durable attempt count.
        var delivered: [Int] = []
        for _ in 0..<3 { delivered.append(await rig.worker().runPass().uploadedReportCount) }

        #expect(delivered == [0, 0, 5])
        #expect(await rig.transport.completed == Array(rig.reportIDs.dropFirst(7)))
        #expect(try await rig.queue.reports().map(\.reportID) == failing)
    }

    @Test
    func aReportThatAlwaysLosesItsConnectionOnlyHoldsBackOnePass() async throws {
        let rig = try await Rig(reportCount: 4)
        defer { rig.removeFiles() }
        await rig.transport.fail([rig.reportIDs[0]], operation: "artifact", with: .offline)
        let worker = rig.worker()

        #expect(await worker.runPass().uploadedReportCount == 0)
        let second = await worker.runPass()

        #expect(second.uploadedReportCount == 3)
        #expect(second.remainingReportCount == 1)
        #expect(second.shouldRetry)
    }

    @Test
    func cancellingAfterASkippedReportKeepsEveryRemainingReport() async throws {
        let rig = try await Rig(reportCount: 4)
        defer { rig.removeFiles() }
        await rig.transport.fail([rig.reportIDs[0]], operation: "init", with: .status(500))
        await rig.transport.fail([rig.reportIDs[2]], operation: "init", with: .cancelled)

        let result = await rig.worker().runPass()

        #expect(result.wasCancelled)
        #expect(result.uploadedReportCount == 1)
        #expect(result.remainingReportCount == 3)
        let retained = try await rig.queue.reports()
        #expect(retained.map(\.state) == [.failed, .pending, .pending])
        #expect(retained.map(\.attemptCount) == [1, 1, 0])
    }

    private struct Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crumb-failing-report-\(UUID().uuidString)", isDirectory: true)
        let settings: CrumbUploadSettings
        let queue: CrumbReportQueue
        let transport = FailingReportTransport()
        let reportIDs: [String]

        init(reportCount: Int) async throws {
            settings = CrumbUploadSettings(
                projectKey: "synthetic-failing-key",
                ingestionURL: try #require(URL(string: "https://ingestion.example.invalid"))
            )
            queue = CrumbReportQueue(rootURL: root, ownerFingerprint: CrumbQueueOwnerFingerprint.make(
                projectKey: settings.projectKey, ingestionURL: settings.ingestionURL
            ))
            reportIDs = (0..<reportCount).map { "rpt_Failing" + String(format: "%026d", $0) }
            for (index, reportID) in reportIDs.enumerated() {
                let (envelope, artifact) = try Self.fixture(reportID, offset: TimeInterval(index))
                try await queue.enqueue(envelope: envelope, artifacts: [artifact])
            }
        }

        func worker() -> CrumbReportUploadWorker {
            CrumbReportUploadWorker(queue: queue, settings: settings, transport: transport)
        }

        func removeFiles() { try? FileManager.default.removeItem(at: root) }

        private static func fixture(
            _ reportID: String,
            offset: TimeInterval
        ) throws -> (CrumbSerializedReportEnvelope, CrumbQueueArtifact) {
            let data = Data("synthetic masked screenshot".utf8)
            let manifest = CrumbArtifactManifest(
                id: "art_0123456789ABCDEF", kind: "screenshot", mimeType: "image/png", byteSize: data.count,
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                redactionState: "masked", uploadID: "upl_0123456789ABCDEF"
            )
            let envelope = try JSONSerialization.data(withJSONObject: [
                "schema_version": "1.0", "report_id": reportID, "artifacts": [[
                    "id": manifest.id, "kind": manifest.kind, "mime_type": manifest.mimeType,
                    "byte_size": manifest.byteSize, "sha256": manifest.sha256,
                    "redaction_state": manifest.redactionState, "upload_id": manifest.uploadID
                ]]
            ], options: [.sortedKeys])
            let submittedAt = Date(timeIntervalSince1970: 1_700_000_000 + offset)
            return (
                .init(reportID: reportID, submittedAt: submittedAt, data: envelope),
                .init(manifest: manifest, data: data)
            )
        }
    }
}

actor FailingReportTransport: CrumbUploadTransport {
    enum Failure: Equatable, Sendable {
        case status(Int)
        case offline
        case cancelled
    }

    private var failures: [String: Failure] = [:]
    private(set) var initialized: [String] = []
    private(set) var completed: [String] = []

    func fail(_ reportIDs: [String], operation: String, with failure: Failure) {
        for reportID in reportIDs { failures["\(operation):\(reportID)"] = failure }
    }

    func recover() { failures.removeAll() }

    func send(_ request: URLRequest) async throws -> CrumbUploadHTTPResponse {
        let url = try #require(request.url)
        if request.httpMethod == "PUT" {
            return try respond("artifact", url.lastPathComponent) ?? .init(statusCode: 200)
        }
        // The key is "<report_id>:<operation>".
        let key = try #require(request.value(forHTTPHeaderField: "Idempotency-Key")).split(separator: ":")
        let reportID = String(key[0])
        if key[1] == "init" {
            initialized.append(reportID)
            return try respond("init", reportID) ?? .init(
                statusCode: 201,
                data: JSONSerialization.data(withJSONObject: [
                    "report_id": reportID, "status": "initialized", "artifacts": [[
                        "id": "art_0123456789ABCDEF", "upload_id": "upl_0123456789ABCDEF", "method": "PUT",
                        "url": "https://objects.example.invalid/\(reportID)", "headers": [String: String]()
                    ]]
                ])
            )
        }
        if let failure = try respond("complete", reportID) { return failure }
        completed.append(reportID)
        return .init(statusCode: 200, data: Data(#"{"status":"accepted"}"#.utf8))
    }

    private func respond(_ operation: String, _ reportID: String) throws -> CrumbUploadHTTPResponse? {
        switch failures["\(operation):\(reportID)"] {
        case .status(let code): return .init(statusCode: code)
        case .offline: throw URLError(.networkConnectionLost)
        case .cancelled: throw CancellationError()
        case nil: return nil
        }
    }
}
