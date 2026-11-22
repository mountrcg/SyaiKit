import LoopKit
@testable import SyaiKit
import XCTest

final class SyaiDenseForwardingTests: XCTestCase {
    private let anchor = Date(timeIntervalSince1970: 1_700_000_000)

    private func sample(
        _ sequence: UInt16, source: GlucoseSample.Source = .realtime,
        elapsed: TimeInterval? = nil, blocked: Bool = false, current: Double? = nil
    ) -> GlucoseSample {
        GlucoseSample(
            date: anchor.addingTimeInterval(60 * Double(sequence) + (source == .historicalBackfill ? 5000 : 0)), valueMgDL: 100,
            trend: .stable,
            rateOfChangeMgDLPerMinute: nil, sequence: sequence, rawBaseMgDL: 100,
            rawCurrent: current, elapsedSeconds: elapsed ?? 60 * Double(sequence),
            hasBlockingIssue: blocked, source: source
        )
    }

    private func stateWithSensor(_ state: CGMManagerState) -> CGMManagerState {
        var state = state
        state.sensors.adopt(
            DeviceInfo(
                mac: "TEST-DENSE", serialNo: "TEST", batchNo: "TEST", deviceType: "X1",
                deviceVersion: "E2.0.1", coefficients: Calibration.appDefaultCoefficientsFixture,
                k: 1, b: 0, produceTime: anchor, activeDuration: 7200, preheatDuration: 1800
            ),
            keyGroup: SyaiKeyGroup(raw: Data()), peripheralID: UUID(), activatedAt: anchor
        )
        return state
    }

    @MainActor func testEveryMinuteAndReconnectGapReachDelegate() async throws {
        let manager = SyaiCGMManager()
        let initialState = manager.state
        defer { manager.setState(initialState) }
        manager.setState(stateWithSensor(initialState))
        let expectedSequences = [[100], [101], [102], [103], [104], [105], [110], [106, 107, 108, 109], [111]]
        let delivered = expectedSequences.map { expectation(description: "Delivered sequences \($0)") }
        let anchor = anchor
        let delegate = DenseForwardingDelegate { samples in
            let sequences = samples.map { Int($0.date.timeIntervalSince(anchor) / 60) }
            if samples.count > 1 {
                XCTAssertEqual(sequences, [106, 107, 108, 109])
                for (a, b) in zip(samples, samples.dropFirst()) {
                    XCTAssertEqual(b.date.timeIntervalSince(a.date), 60)
                }
            } else {
                XCTAssertTrue([100, 101, 102, 103, 104, 105, 110, 111].contains(sequences[0]))
            }
            guard let index = expectedSequences.firstIndex(of: sequences) else {
                XCTFail("Unexpected delegate batch: \(sequences)")
                return
            }
            delivered[index].fulfill()
        }
        manager.cgmManagerDelegate = delegate
        manager.delegateQueue = DispatchQueue(label: "SyaiDenseForwardingTests")
        for sequence: UInt16 in 100 ... 105 { manager.ingest(sample(sequence)) }
        manager.ingest(sample(110))
        let gap = try XCTUnwrap(SyaiCGMManager.backfillRange(have: 105, newest: 110, firstRequestable: 30, maxCount: 18))
        for sequence in gap.start ..< gap.start + gap.count {
            manager.ingest(sample(sequence, source: .historicalBackfill))
        }
        XCTAssertEqual(manager.state.lastSequence, 110)
        XCTAssertEqual(manager.state.latestElapsedSeconds, 6600)
        manager.ingest(sample(111))
        XCTAssertTrue(manager.recentSamples.allSatisfy { $0.wasForwarded == true && $0.forwardSkipReason == nil })
        XCTAssertEqual(manager.state.latestSample?.sequence, 111)
        XCTAssertEqual(manager.state.latestForwardedToLoopAt, anchor.addingTimeInterval(6660))
        XCTAssertEqual(manager.expectedGlucoseSampleInterval, 300)
        await fulfillment(of: delivered, timeout: 3, enforceOrder: true)
        withExtendedLifetime(delegate) {}
    }

    @MainActor func testGatesStillSuppressForwardingAndAdvanceWatermark() async {
        let manager = SyaiCGMManager()
        let initialState = manager.state
        defer { manager.setState(initialState) }
        manager.setState(stateWithSensor(initialState))
        let unexpected = expectation(description: "gated samples must not reach delegate")
        unexpected.isInverted = true
        let delegate = DenseForwardingDelegate { _ in unexpected.fulfill() }
        manager.cgmManagerDelegate = delegate
        manager.delegateQueue = DispatchQueue(label: "SyaiDenseForwardingGates")
        manager.ingest(sample(0, elapsed: 0))
        XCTAssertEqual(manager.state.lastSequence, 0)
        manager.ingest(sample(29, elapsed: 1800))
        manager.ingest(sample(120, elapsed: 7200))
        XCTAssertTrue(manager.recentSamples.isEmpty)
        manager.ingest(sample(121, elapsed: 3600, blocked: true))
        XCTAssertEqual(manager.recentSamples.first?.wasForwarded, false)
        XCTAssertEqual(manager.recentSamples.first?.forwardSkipReason, "Sensor reported fault")
        for sequence: UInt16 in 200 ... 203 {
            _ = manager.plausibilityGuard.record(sequence: sequence, current: 0, glucoseMmolL: 5)
        }
        manager.ingest(sample(204, elapsed: 3660, current: 0))
        XCTAssertEqual(manager.recentSamples.first?.wasForwarded, false)
        XCTAssertEqual(manager.recentSamples.first?.forwardSkipReason, "Implausible data streak")
        for sequence: UInt16 in 205 ... 233 {
            _ = manager.plausibilityGuard.record(sequence: sequence, current: 0, glucoseMmolL: 5)
        }
        manager.ingest(sample(234, elapsed: 3720, current: 0))
        XCTAssertEqual(manager.state.sensorFault, .signalImplausible)
        XCTAssertEqual(manager.recentSamples.first?.wasForwarded, false)
        XCTAssertEqual(manager.recentSamples.first?.forwardSkipReason, "Sensor declared failed (implausible data)")
        XCTAssertEqual(manager.state.lastSequence, 234)
        XCTAssertEqual(manager.state.latestElapsedSeconds, 7200)
        XCTAssertNil(manager.state.latestForwardedToLoopAt)
        await fulfillment(of: [unexpected], timeout: 0.1)
        withExtendedLifetime(delegate) {}
    }
}

private final class DenseForwardingDelegate: CGMManagerDelegate {
    nonisolated let receive: @Sendable([NewGlucoseSample]) -> Void

    init(receive: @escaping @Sendable([NewGlucoseSample]) -> Void) { self.receive = receive }

    nonisolated func cgmManager(_: CGMManager, hasNew result: CGMReadingResult) {
        if case let .newData(samples) = result { receive(samples) }
    }

    nonisolated func startDateToFilterNewData(for _: CGMManager) -> Date? { nil }
    nonisolated func cgmManager(_: CGMManager, hasNew _: [PersistedCgmEvent]) {}
    nonisolated func cgmManagerWantsDeletion(_: CGMManager) async {}
    nonisolated func cgmManagerDidUpdateState(_: CGMManager) {}
    nonisolated func credentialStoragePrefix(for _: CGMManager) -> String { "SyaiDenseTests" }
    nonisolated func cgmManager(_: CGMManager, didUpdate _: CGMManagerStatus) {}
    nonisolated func deviceManager(
        _: DeviceManager, logEventForDeviceIdentifier _: String?,
        type _: DeviceLogEntryType, message _: String, completion: ((Error?) -> Void)?
    ) { completion?(nil) }
    func issueAlert(_: Alert) async {}
    func retractAlert(identifier _: Alert.Identifier) async {}
    func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}
