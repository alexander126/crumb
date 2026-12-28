import Foundation
import Testing
@testable import CrumbCore

/// The runtime sanitizes the custom context once per configuration and decides
/// on every read what a report may carry. Tests read the settings before the
/// event they are about, so the sanitized values already exist by then.
struct CrumbSanitizedContextTests {
    private let farExpiry = Date(timeIntervalSince1970: 4_000_000_000)

    @Test
    func readingSettingsDoesNotSanitizeTheContextAgain() throws {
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
        // Sanitizing on every read costs about 25 times the reference.
        let reads = try elapsed {
            for _ in 0..<500 { _ = try runtime.reportSettings() }
        }
        #expect(reads < evaluations)
    }

    @Test
    func expiryTakesEffectOnTheNextRead() throws {
        let runtime = try startedRuntime()
        let expiresAt = Date().addingTimeInterval(0.3)
        let applied = runtime.applyWorkspacePolicy(policy(version: 1, expiresAt: expiresAt), source: .fresh)
        try #require(applied || Date() >= expiresAt)
        var isPastExpiry = false
        while !isPastExpiry {
            let before = Date()
            let settings = try runtime.reportSettings()
            if Date() < expiresAt {
                #expect(settings.customContext == ["plan": "trial", "tier": "gold"])
            }
            isPastExpiry = before >= expiresAt
            if isPastExpiry, applied { try expectClosed(runtime, .expired) }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    @Test
    func aStricterPolicyTakesEffectOnTheNextRead() throws {
        let runtime = try startedRuntime()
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
        let runtime = try startedRuntime()
        try expectClosed(runtime, .notFetched)
        runtime.beginWorkspacePolicyFetch()
        try expectClosed(runtime, .fetching)
        runtime.markWorkspacePolicyUnavailable()
        try expectClosed(runtime, .unavailable)

        #expect(runtime.applyWorkspacePolicy(policy(version: 1), source: .fresh))
        try expectOpen(runtime, .fresh)
        runtime.beginWorkspacePolicyFetch()
        try expectOpen(runtime, .cached)
    }

    @Test
    func aNewConfigurationDoesNotSeeTheEarlierContext() throws {
        let runtime = CrumbRuntime()
        for plan in ["trial", "paid"] {
            runtime.resetForTesting()
            try runtime.start(configuration(
                policyURL: nil,
                customContext: .init(values: ["plan": plan], allowedKeys: ["plan"])
            ))
            #expect(try runtime.reportSettings().customContext == ["plan": plan])
        }
        runtime.resetForTesting()
        #expect(throws: CrumbRuntimeError.notStarted) { try runtime.reportSettings() }
        try runtime.start(configuration())
        try expectClosed(runtime, .notFetched)
    }

    /// Values sanitized once must give what sanitizing on every evaluation
    /// gives, for any policy and any clock, including past the byte limit.
    @Test(arguments: 0..<40)
    func valuesSanitizedOnceMatchAFreshEvaluation(seed: Int) {
        var random = SeededGenerator(state: UInt64(seed) &+ 1_000)
        let configuration = randomConfiguration(&random)
        let values = CrumbCustomContextSanitizer.sanitizedValues(configuration.customContext)
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        for _ in 0..<25 {
            let policy = Int.random(in: 0..<8, using: &random) == 0
                ? nil : randomPolicy(version: 1, expiresAt: expiry, &random)
            let status: CrumbPolicyStatus = [.fresh, .cached, .fetching, .expired].randomElement(using: &random)!
            let now = expiry.addingTimeInterval([-3_600, -0.001, 0, 0.001, 3_600].randomElement(using: &random)!)
            #expect(
                CrumbPolicyEvaluator.effective(
                    for: configuration, workspacePolicy: policy, status: status, now: now, contextValue: { values[$0] }
                ) == CrumbPolicyEvaluator.effective(
                    for: configuration, workspacePolicy: policy, status: status, now: now
                )
            )
        }
    }

    /// Compares each read with a fresh evaluation, over random policy events and
    /// configurations.
    @Test(arguments: 0..<40)
    func randomEventsMatchAFreshEvaluation(seed: Int) throws {
        var random = SeededGenerator(state: UInt64(seed) &+ 1)
        let runtime = CrumbRuntime()
        var configuration = randomConfiguration(&random)
        try runtime.start(configuration)
        var current: CrumbWorkspacePolicy?
        var status = CrumbPolicyStatus.notFetched
        var highest = 0

        for step in 0..<40 {
            let remote = configuration.workspacePolicy.url != nil
            switch Int.random(in: 0..<8, using: &random) {
            case 0..<4:
                let next = randomPolicy(
                    version: max(1, highest + Int.random(in: -1...1, using: &random)), expiresAt: farExpiry, &random
                )
                let accepted = remote && next.version >= highest
                #expect(runtime.applyWorkspacePolicy(next, source: .fresh) == accepted)
                if accepted { (current, status, highest) = (next, .fresh, next.version) }
            case 4:
                runtime.beginWorkspacePolicyFetch()
                if remote { status = current == nil ? .fetching : .cached }
            case 5:
                runtime.markWorkspacePolicyUnavailable()
                if remote, current == nil { status = .unavailable }
            case 6:
                runtime.resetForTesting()
                configuration = randomConfiguration(&random)
                try runtime.start(configuration)
                (current, status, highest) = (nil, .notFetched, 0)
            default:
                break
            }

            let expected = CrumbPolicyEvaluator.effective(for: configuration, workspacePolicy: current, status: status)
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
        let runtime = try startedRuntime()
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

    private func startedRuntime() throws -> CrumbRuntime {
        let runtime = CrumbRuntime()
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
        expiresAt: Date? = nil,
        disabled: Set<CrumbEvidenceCategory> = [],
        allowed: Set<String> = ["plan", "tier"]
    ) -> CrumbWorkspacePolicy {
        CrumbWorkspacePolicy(
            version: version,
            expiresAt: expiresAt ?? farExpiry,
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

    /// Up to 16 long keys and values, so that some contexts pass the byte limit.
    private let randomKeys = (0..<13).map { "key_\($0)_" + String(repeating: "k", count: 50) } + ["plan", "tier", "email"]

    private func randomConfiguration(_ random: inout SeededGenerator) -> CrumbConfiguration {
        let samples = ["trial", "user@example.invalid", "  ", String(repeating: "variant é ", count: 80)]
        let values = Dictionary(uniqueKeysWithValues: randomKeys.map { key in
            (key, Bool.random(using: &random) ? samples[3] : samples.randomElement(using: &random)!)
        })
        return configuration(
            policyURL: Int.random(in: 0..<4, using: &random) == 0
                ? nil : URL(string: "https://policy.example.invalid/sdk/v1/policy"),
            evidence: randomSubset(CrumbEvidenceCategory.allCases, &random),
            visibleFields: Bool.random(using: &random) ? [.category, .description] : [.description],
            customContext: .init(
                values: values,
                allowedKeys: Bool.random(using: &random) ? Set(randomKeys) : randomSubset(randomKeys, &random)
            )
        )
    }

    private func randomPolicy(
        version: Int, expiresAt: Date, _ random: inout SeededGenerator
    ) -> CrumbWorkspacePolicy {
        CrumbWorkspacePolicy(
            version: version,
            expiresAt: expiresAt,
            disabledEvidence: Bool.random(using: &random) ? [] : randomSubset(CrumbEvidenceCategory.allCases, &random),
            hiddenReporterFields: Bool.random(using: &random) ? [.category] : [],
            allowedContextKeys: Bool.random(using: &random) ? Set(randomKeys) : randomSubset(randomKeys, &random)
        )
    }

    private func randomSubset<T: Hashable>(_ values: [T], _ random: inout SeededGenerator) -> Set<T> {
        Set(values.filter { _ in Int.random(in: 0..<3, using: &random) > 0 })
    }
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
