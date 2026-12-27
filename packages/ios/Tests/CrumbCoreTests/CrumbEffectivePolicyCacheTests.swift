import Foundation
import Testing
@testable import CrumbCore

/// The runtime remembers the evaluated policy. Every test here reads the
/// settings before the event it is about, so a remembered result exists and a
/// stale one would be returned.
struct CrumbEffectivePolicyCacheTests {
    private let start = Date(timeIntervalSince1970: 2_000_000_000)

    @Test
    func readingSettingsDoesNotEvaluateTheContextAgain() throws {
        let values = Dictionary(uniqueKeysWithValues: (0..<16).map {
            ("key_\($0)", String(repeating: "checkout flow variant ", count: 22))
        })
        let configuration = configuration(
            policyURL: nil,
            customContext: .init(values: values, allowedKeys: Set(values.keys))
        )
        let runtime = CrumbRuntime()
        try runtime.start(configuration)
        #expect(try runtime.reportSettings().customContext.count == 16)

        func elapsed(_ body: () throws -> Void) rethrows -> UInt64 {
            let begin = DispatchTime.now().uptimeNanoseconds
            try body()
            return DispatchTime.now().uptimeNanoseconds - begin
        }
        let evaluations = elapsed {
            for _ in 0..<20 {
                _ = CrumbPolicyEvaluator.effective(
                    for: configuration, workspacePolicy: nil, status: .notConfigured
                )
            }
        }
        // Evaluating on every read costs about 25 times the reference.
        let reads = try elapsed {
            for _ in 0..<500 { _ = try runtime.reportSettings() }
        }
        #expect(reads < evaluations)
    }

    @Test
    func expiryTakesEffectOnTheNextReadInBothClockDirections() throws {
        let clock = TestClock(start)
        let runtime = try startedRuntime(clock)
        #expect(runtime.applyWorkspacePolicy(policy(version: 1, expiresIn: 60), source: .fresh))
        try expectOpen(runtime, .fresh)

        clock.now = start.addingTimeInterval(59.999)
        try expectOpen(runtime, .fresh)
        clock.now = start.addingTimeInterval(60)
        try expectClosed(runtime, .expired)
        clock.now = start.addingTimeInterval(59)
        try expectOpen(runtime, .fresh)
        clock.now = start.addingTimeInterval(3_600)
        try expectClosed(runtime, .expired)
        // A policy carries no lower bound, so an earlier clock keeps it valid.
        clock.now = start.addingTimeInterval(-3_600)
        try expectOpen(runtime, .fresh)
    }

    @Test
    func aStricterPolicyTakesEffectOnTheNextRead() throws {
        let runtime = try startedRuntime(TestClock(start))
        #expect(runtime.applyWorkspacePolicy(policy(version: 1), source: .fresh))
        try expectOpen(runtime, .fresh)
        runtime.setScreenContext(#"{"name":"Details","route":["Root","Details"],"source":"react_navigation"}"#)
        #expect(try runtime.reportSettings().screenContext != nil)

        // Same version and status: only the policy itself differs.
        #expect(runtime.applyWorkspacePolicy(
            policy(version: 1, disabled: [.logs, .customContext]), source: .fresh
        ))
        let settings = try runtime.reportSettings()
        #expect(settings.evidence == Set(CrumbEvidenceCategory.allCases).subtracting([.logs, .customContext, .healthCheck]))
        #expect(settings.customContext.isEmpty)
        #expect(settings.screenContext == nil)

        #expect(runtime.applyWorkspacePolicy(policy(version: 2, allowed: ["plan"]), source: .cached))
        #expect(try runtime.reportSettings().customContext == ["plan": "trial"])
        #expect(try runtime.reportSettings().policyStatus == .cached)

        // A refused policy changes nothing.
        #expect(!runtime.applyWorkspacePolicy(policy(version: 1), source: .fresh))
        #expect(try runtime.reportSettings().customContext == ["plan": "trial"])
    }

    @Test
    func fetchStartAndUnavailabilityTakeEffectOnTheNextRead() throws {
        let clock = TestClock(start)
        let runtime = try startedRuntime(clock)
        try expectClosed(runtime, .notFetched)
        runtime.beginWorkspacePolicyFetch()
        try expectClosed(runtime, .fetching)
        runtime.markWorkspacePolicyUnavailable()
        try expectClosed(runtime, .unavailable)

        #expect(runtime.applyWorkspacePolicy(policy(version: 1, expiresIn: 60), source: .fresh))
        try expectOpen(runtime, .fresh)
        runtime.beginWorkspacePolicyFetch()
        try expectOpen(runtime, .cached)
        // A policy that is still valid survives a failed fetch.
        runtime.markWorkspacePolicyUnavailable()
        try expectOpen(runtime, .cached)

        clock.now = start.addingTimeInterval(61)
        try expectClosed(runtime, .expired)
        runtime.markWorkspacePolicyUnavailable()
        try expectClosed(runtime, .unavailable)
        // The policy was dropped, so a clock set back does not revive it.
        clock.now = start
        try expectClosed(runtime, .unavailable)
    }

    @Test
    func aRestartDoesNotSeeTheEarlierEvaluation() throws {
        let runtime = try startedRuntime(TestClock(start))
        #expect(runtime.applyWorkspacePolicy(policy(version: 1), source: .fresh))
        try expectOpen(runtime, .fresh)

        runtime.resetForTesting()
        #expect(throws: CrumbRuntimeError.notStarted) { try runtime.reportSettings() }
        try runtime.start(configuration())
        try expectClosed(runtime, .notFetched)

        runtime.resetForTesting()
        try runtime.start(configuration(policyURL: nil, evidence: [.logs]))
        #expect(try runtime.reportSettings().evidence == [.logs])
        runtime.resetForTesting()
        try runtime.start(configuration(policyURL: nil, evidence: [.performance]))
        #expect(try runtime.reportSettings().evidence == [.performance])
    }

    /// Compares each read with an evaluation that remembers nothing, over
    /// random policy events and clock movements.
    @Test(arguments: 0..<40)
    func randomEventsMatchAFreshEvaluation(seed: Int) throws {
        var random = SeededGenerator(state: UInt64(seed) &+ 1)
        let clock = TestClock(start)
        let runtime = CrumbRuntime(now: { clock.now })
        var configuration = randomConfiguration(&random)
        try runtime.start(configuration)
        var current: CrumbWorkspacePolicy?
        var status = CrumbPolicyStatus.notFetched
        var highest = 0

        for step in 0..<150 {
            let remote = configuration.workspacePolicy.url != nil
            switch Int.random(in: 0..<12, using: &random) {
            case 0..<4:
                clock.now.addTimeInterval(Double(Int.random(in: -90...90, using: &random)))
            case 4:
                // Exactly at, just before or just after the expiry.
                if let current {
                    clock.now = current.expiresAt.addingTimeInterval([-0.001, 0, 0.001].randomElement(using: &random)!)
                }
            case 5..<8:
                let next = CrumbWorkspacePolicy(
                    version: max(1, highest + Int.random(in: -1...1, using: &random)),
                    expiresAt: clock.now.addingTimeInterval(Double(Int.random(in: -10...120, using: &random))),
                    disabledEvidence: randomSubset(CrumbEvidenceCategory.allCases, &random),
                    hiddenReporterFields: Bool.random(using: &random) ? [.category] : [],
                    allowedContextKeys: randomSubset(["plan", "tier", "email", "other"], &random)
                )
                let fresh = Bool.random(using: &random)
                let accepted = remote && next.expiresAt > clock.now && next.version >= highest
                #expect(runtime.applyWorkspacePolicy(next, source: fresh ? .fresh : .cached) == accepted)
                if accepted {
                    current = next
                    highest = next.version
                    status = fresh ? .fresh : .cached
                }
            case 8:
                runtime.beginWorkspacePolicyFetch()
                if remote { status = current.map { $0.expiresAt > clock.now } == true ? .cached : .fetching }
            case 9:
                runtime.markWorkspacePolicyUnavailable()
                if remote, current.map({ $0.expiresAt > clock.now }) != true {
                    current = nil
                    status = .unavailable
                }
            case 10:
                guard Int.random(in: 0..<4, using: &random) == 0 else { break }
                runtime.resetForTesting()
                configuration = randomConfiguration(&random)
                try runtime.start(configuration)
                (current, status, highest) = (nil, .notFetched, 0)
            default:
                break
            }

            let expired = current.map { $0.expiresAt <= clock.now } == true
            let expected = CrumbPolicyEvaluator.effective(
                for: configuration,
                workspacePolicy: current,
                status: expired ? .expired : status,
                now: clock.now
            )
            let settings = try runtime.reportSettings()
            #expect(settings.evidence == expected.evidence, "step \(step)")
            #expect(settings.reporter.visibleFields == expected.reporterFields, "step \(step)")
            #expect(settings.customContext == expected.customContext, "step \(step)")
            #expect(settings.policyStatus == expected.status, "step \(step)")
            #expect(settings.workspacePolicyVersion == expected.workspacePolicyVersion, "step \(step)")
        }
    }

    /// Odd versions disable logs, so a read that mixes two policies, or one
    /// that returns an older policy than an earlier read did, is visible.
    @Test
    func concurrentReadsNeverSeeAnEarlierPolicy() throws {
        let runtime = try startedRuntime(TestClock(start))
        #expect(runtime.applyWorkspacePolicy(policy(version: 1, disabled: [.logs]), source: .fresh))
        let failures = Counter()
        DispatchQueue.concurrentPerform(iterations: 5) { worker in
            var last = 0
            for step in 2...400 {
                if worker == 0 {
                    _ = runtime.applyWorkspacePolicy(
                        policy(version: step, disabled: step % 2 == 1 ? [.logs] : []), source: .fresh
                    )
                    last = step
                }
                guard let settings = try? runtime.reportSettings(),
                      let version = settings.workspacePolicyVersion,
                      version >= last,
                      settings.evidence.contains(.logs) == (version % 2 == 0)
                else {
                    failures.increment()
                    continue
                }
                last = version
            }
        }
        #expect(failures.value == 0)
    }

    private func startedRuntime(_ clock: TestClock) throws -> CrumbRuntime {
        let runtime = CrumbRuntime(now: { clock.now })
        try runtime.start(configuration())
        return runtime
    }

    private func expectOpen(_ runtime: CrumbRuntime, _ status: CrumbPolicyStatus) throws {
        let settings = try runtime.reportSettings()
        #expect(settings.policyStatus == status)
        #expect(settings.evidence.contains(.logs))
        #expect(settings.customContext == ["plan": "trial", "tier": "gold"])
    }

    private func expectClosed(_ runtime: CrumbRuntime, _ status: CrumbPolicyStatus) throws {
        let settings = try runtime.reportSettings()
        #expect(settings.policyStatus == status)
        #expect(settings.evidence.isEmpty)
        #expect(settings.customContext.isEmpty)
        #expect(settings.reporter.visibleFields == [.description])
        #expect(settings.workspacePolicyVersion == nil)
    }

    private func policy(
        version: Int,
        expiresIn seconds: TimeInterval = 3_600,
        disabled: Set<CrumbEvidenceCategory> = [],
        allowed: Set<String> = ["plan", "tier"]
    ) -> CrumbWorkspacePolicy {
        CrumbWorkspacePolicy(
            version: version,
            expiresAt: start.addingTimeInterval(seconds),
            disabledEvidence: disabled,
            allowedContextKeys: allowed
        )
    }

    private func configuration(
        policyURL: URL? = URL(string: "https://policy.example.invalid/sdk/v1/policy"),
        evidence: Set<CrumbEvidenceCategory> = Set(CrumbEvidenceCategory.allCases),
        visibleFields: Set<CrumbReporterField> = [.category, .description],
        customContext: CrumbCustomContextOptions = .init(
            values: ["plan": "trial", "tier": "gold"], allowedKeys: ["plan", "tier"]
        )
    ) -> CrumbConfiguration {
        CrumbConfiguration(
            projectKey: "synthetic_policy_cache_key",
            environment: "test",
            release: CrumbRelease(appVersion: "1.0.0", nativeBuild: "1"),
            reporter: CrumbReporterOptions(visibleFields: visibleFields),
            evidence: evidence,
            customContext: customContext,
            workspacePolicy: CrumbWorkspacePolicyOptions(url: policyURL)
        )
    }

    private func randomConfiguration(_ random: inout SeededGenerator) -> CrumbConfiguration {
        let values = ["plan": "trial", "tier": "user@example.invalid", "email": "hidden", "other": "x"]
        let url = URL(string: "https://policy.example.invalid/sdk/v1/policy")
        return configuration(
            policyURL: Int.random(in: 0..<4, using: &random) == 0 ? nil : url,
            evidence: randomSubset(CrumbEvidenceCategory.allCases, &random).union([.logs]),
            visibleFields: Bool.random(using: &random) ? [.category, .description] : [.description],
            customContext: .init(values: values, allowedKeys: randomSubset(values.keys.sorted(), &random))
        )
    }

    private func randomSubset<T: Hashable>(_ values: [T], _ random: inout SeededGenerator) -> Set<T> {
        Set(values.filter { _ in Int.random(in: 0..<3, using: &random) > 0 })
    }
}

private final class TestClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
