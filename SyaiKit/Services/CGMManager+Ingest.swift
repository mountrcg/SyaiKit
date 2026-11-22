//
//  CGMManager+Ingest.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation
@preconcurrency import LoopKit

extension SyaiCGMManager {
    @MainActor func ingest(_ sample: GlucoseSample) {
        if state.sensorNeedsReplacement {
            logger.debug("sensor marked for replacement; dropping seq=\(sample.sequence) (\(Int(sample.valueMgDL)) mg/dL)")
            return
        }

        var sample = sample
        // The frame's arrival instant, captured before `date` is replaced by
        // sensor time. The only thing it is ever used for is spanning the
        // silence since the sensor last spoke; it never dates a reading.
        let receivedAt = sample.date

        // `activatedAt` is normally exact already: captured once, at the
        // moment the activation write reset the sensor's RTC to 0
        // (`SyaiPairingService.swift`), and persisted from then on — nothing
        // needs to re-derive it in the common case. This only fills it in if
        // it's somehow missing, using a realtime frame's own wall-clock
        // receipt time and elapsed-seconds field; backfilled frames' receipt
        // time is "when we requested history", not "when the reading was
        // taken", so it must never feed this.
        var activatedAt = state.activatedAt
        if activatedAt == nil, sample.source == .realtime, let elapsedSeconds = sample.elapsedSeconds {
            activatedAt = sample.date.addingTimeInterval(-elapsedSeconds)
        }

        if let elapsedSeconds = sample.elapsedSeconds, let activatedAt {
            let trueDate = activatedAt.addingTimeInterval(elapsedSeconds)
            sample = GlucoseSample(
                date: trueDate, valueMgDL: sample.valueMgDL, trend: sample.trend,
                rateOfChangeMgDLPerMinute: sample.rateOfChangeMgDLPerMinute,
                sequence: sample.sequence, rawBaseMgDL: sample.rawBaseMgDL,
                rawCurrent: sample.rawCurrent, elapsedSeconds: sample.elapsedSeconds,
                condition: sample.condition, hasBlockingIssue: sample.hasBlockingIssue,
                source: sample.source
            )
        }

        let isWarmupReading = Self.isWarmup(
            elapsedSeconds: sample.elapsedSeconds,
            preheatDuration: state.preheatDuration
        )
        let isExpiredReading = Self.isPastWear(
            elapsedSeconds: sample.elapsedSeconds,
            activeDuration: state.activeDuration
        )
        if !isWarmupReading, !isExpiredReading { recordSample(sample) }

        if sample.source == .realtime {
            firePendingBackfill(newest: sample.sequence)
        }

        var updated = state

        // Never move the freshness marker backwards for an old backfilled
        // record. Ordered by the sensor's elapsed field rather than by the
        // dates themselves, so nothing here depends on the phone's clock or on
        // `activatedAt` being right.
        // Only a live record can be the newest one, and it updates both halves
        // of the pair together: an elapsed value paired with a receipt instant
        // from a different frame would misstate the age by the difference.
        if sample.source == .realtime,
           let elapsedSeconds = sample.elapsedSeconds,
           elapsedSeconds >= (updated.latestElapsedSeconds ?? -1)
        {
            updated.latestReadingTimestamp = sample.date
            updated.latestElapsedSeconds = elapsedSeconds
            updated.latestElapsedReceivedAt = receivedAt
        }

        // keep recovery bounded by the newest record held, including gated records
        if Int(sample.sequence) > (updated.lastSequence.map(Int.init) ?? -1) {
            updated.lastSequence = sample.sequence
        }

        if state.activatedAt == nil, let activatedAt {
            updated.sensors.setActivatedAt(activatedAt)
        }
        setState(updated)
        notifyStateObservers()

        updateStatusDetail(nil)

        if isWarmupReading {
            logger.debug("preheat: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence); not forwarding")
            return
        }

        // The sensor keeps streaming past the end of its wear window; those
        // records are beyond what the calibration covers, so like warmup they
        // are dropped here rather than shown or dosed on. The freshness
        // markers above still advance, so a chatty dead sensor doesn't read
        // as signal loss.
        if isExpiredReading {
            logger.debug("past wear: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence); not forwarding")
            return
        }

        if sample.hasBlockingIssue {
            logger.debug("blocking issue: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence); not forwarding")
            recordForwardingOutcome(
                forSequence: sample.sequence,
                wasForwarded: false,
                skipReason: "Sensor reported fault"
            )
            return
        }

        // Data-plausibility guard (fed post-warmup samples only). `attention`
        // suppresses forwarding while it holds; `broken` latches the sensor as
        // failed, persisted, with no destructive action.
        if let rawCurrent = sample.rawCurrent {
            if let event = plausibilityGuard.record(
                sequence: sample.sequence,
                current: rawCurrent,
                glucoseMmolL: sample.rawBaseMgDL / SyaiGlucoseDecoder.mmolToMgDL
            ) {
                switch event.level {
                case .attention:
                    logger
                        .warning(
                            "implausible data streak (\(event.reason.rawValue)) at seq=\(sample.sequence); suppressing forwarding while it holds"
                        )
                case .broken:
                    logger
                        .error(
                            "implausible data broken tier (\(event.reason.rawValue)) at seq=\(sample.sequence); declaring sensor failed"
                        )
                    markSensorFailed(SyaiSensorFault(kind: .signalImplausible, raw: Data(), receivedAt: sample.date))
                }
            }
        }
        if state.sensorFault != nil {
            recordForwardingOutcome(
                forSequence: sample.sequence,
                wasForwarded: false,
                skipReason: "Sensor declared failed (implausible data)"
            )
            return
        }
        if plausibilityGuard.attentionActive {
            updateStatusDetail(LocalizedString(
                "Sensor data looks wrong, readings paused — if this persists, replace the sensor",
                comment: "Status: implausible data streak"
            ))
            recordForwardingOutcome(
                forSequence: sample.sequence,
                wasForwarded: false,
                skipReason: "Implausible data streak"
            )
            return
        }

        let loopCondition: GlucoseCondition?
        switch sample.condition {
        case .belowRange?: loopCondition = .belowRange
        case .aboveRange?: loopCondition = .aboveRange
        case nil: loopCondition = nil
        }

        let newSample = NewGlucoseSample(
            date: sample.date,
            quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: sample.valueMgDL),
            condition: loopCondition,
            trend: Self.mapTrend(sample.trend),
            trendRate: sample.rateOfChangeMgDLPerMinute.map {
                LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0)
            },
            isDisplayOnly: false,
            wasUserEntered: false,
            syncIdentifier: "syai-\(state.mac ?? "unknown")-\(sample.sequence)",
            syncVersion: 1,
            device: device
        )

        logger.debug("forwarding to Loop: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence)")
        var stamped = state

        // Diagnostic only — nothing reads this to make a decision — but kept in
        // sensor order like everything else.
        if sample.date > (stamped.latestForwardedToLoopAt ?? .distantPast) {
            stamped.latestForwardedToLoopAt = sample.date
        }
        if sample.source != .historicalBackfill {
            stamped.latestSample = sample.withForwardingOutcome(wasForwarded: true, skipReason: nil)
        }
        setState(stamped)
        recordForwardingOutcome(forSequence: sample.sequence, wasForwarded: true, skipReason: nil)

        if sample.source == .historicalBackfill {
            pendingBackfillSamples.append(newSample)
        } else {
            flushPendingBackfill()
            delegateQueue?.async { [weak self] in
                guard let self else { return }
                self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData([newSample]))
            }
        }
    }

    /// Whether a reading was taken during warmup, judged by the sensor's own
    /// elapsed-seconds field rather than `date - activatedAt`: same answer when
    /// the anchor is right, independent of it when it isn't.
    ///
    /// Deliberately not expressed as a sequence range. The record index ticks
    /// from 0 at activation at exactly 60 s on both firmwares, but index 0 is
    /// not at the same offset — measured `60·idx + 60` on V1.6 and
    /// `60·idx + 62` on V1.7 — so a 30-minute preheat ends after index 29 on
    /// one and index 28 on the other. Testing elapsed seconds is right on both
    /// without knowing which. A sensor with no known preheat isn't in warmup:
    /// the durations arrive together with the rest of `DeviceInfo`.
    static func isWarmup(elapsedSeconds: TimeInterval?, preheatDuration: TimeInterval?) -> Bool {
        guard let elapsedSeconds, let preheatDuration else { return false }
        return elapsedSeconds <= preheatDuration
    }

    static func isPastWear(elapsedSeconds: TimeInterval?, activeDuration: TimeInterval?) -> Bool {
        guard let elapsedSeconds, let activeDuration else { return false }
        return elapsedSeconds >= activeDuration
    }

    /// Conservative post-preheat boundary shared by both firmware mappings.
    static func firstBackfillableSequence(preheatDuration: TimeInterval) -> UInt16 {
        let first = max(0, preheatDuration / 60)
        return UInt16(min(first, Double(UInt16.max)))
    }

    @MainActor func flushPendingBackfill() {
        guard !pendingBackfillSamples.isEmpty else { return }
        let batch = pendingBackfillSamples
        pendingBackfillSamples.removeAll()
        logger.debug("backfill: flushing \(batch.count) sample(s) to Loop in one batch")
        delegateQueue?.async { [weak self] in
            guard let self else { return }
            self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData(batch))
        }
    }

    private static func mapTrend(_ trend: GlucoseSample.Trend) -> GlucoseTrend? {
        SyaiGlucoseDisplay.mapTrend(trend)
    }

    /// Records that fit in one history notify packet, which is the largest
    /// request the sensor is trusted to serve. Asking for more makes it page,
    /// and one V1.7 build mis-serves paged responses: the packet headers count
    /// correctly while the bodies replay earlier records, so the readings are
    /// real but attributed to the wrong minutes. Paging is sound by protocol
    /// and works on V1.6, so this is a firmware workaround, not a limit.
    ///
    /// A packet is an 8-byte header plus fixed-width records, capped at 176 B
    /// by the ATT MTU: 18 records on V1.7, 20 on V1.6. Both observed on the
    /// wire. Only a confirmed V1.6 gets the larger count, since 18 fits one
    /// packet at either record width.
    ///
    /// A smaller MTU would invalidate these; `SyaiSensorMonitor` warns if a
    /// request ever pages, and its per-record clock check stops a mis-served
    /// batch from being believed.
    static func maxBackfillRequestCount(parseVersion: String) -> UInt16 {
        parseVersion == "V1.6" ? 20 : 18
    }

    /// Excludes the triggering live record; `remaining` is the last index in a partial chunk.
    static func backfillRange(
        have: UInt16,
        newest: UInt16,
        firstRequestable: UInt16,
        maxCount: UInt16
    ) -> (start: UInt16, count: UInt16, remaining: UInt16?)? {
        guard maxCount > 0 else { return nil }
        let start = max(Int(have) + 1, Int(firstRequestable))
        let last = Int(newest) - 1
        guard last >= start else { return nil }
        let end = min(last, start + Int(maxCount) - 1)
        return (UInt16(start), UInt16(end - start + 1), end < last ? UInt16(end) : nil)
    }

    /// Requests whatever is missing between the newest record we hold and the
    /// live one that just arrived. Returns whether a request went out, so the
    /// caller knows older readings are still inbound.
    @MainActor private func firePendingBackfill(newest: UInt16) {
        // A gap opens two ways — a reconnect, or a frame lost mid-stream — and
        // both look identical from here. `pendingBackfillFrom` only carries the
        // tail of a gap too wide for one request; otherwise the ingest
        // watermark is the newest record we hold.
        guard let have = pendingBackfillFrom ?? state.lastSequence else { return }
        pendingBackfillFrom = nil
        guard let monitor else {
            logger.debug("backfill: skipped, no live monitor (have=\(have), seq=\(newest))")
            return
        }
        guard let preheat = state.preheatDuration else {
            logger.debug("backfill: skipped, no preheat duration for the current sensor (have=\(have), seq=\(newest))")
            return
        }
        let parseVersion = SyaiFrameParser.parseVersion(
            forDeviceVersion: state.sensors.current()?.deviceInfo.deviceVersion ?? ""
        )
        guard let range = Self.backfillRange(
            have: have,
            newest: newest,
            firstRequestable: Self.firstBackfillableSequence(preheatDuration: preheat),
            maxCount: Self.maxBackfillRequestCount(parseVersion: parseVersion)
        ) else {
            logger.debug("backfill: nothing missing at seq=\(newest) (have=\(have))")
            return
        }
        pendingBackfillFrom = range.remaining
        let end = range.start + range.count - 1
        if let remaining = range.remaining {
            logger.debug("backfill: requesting records \(range.start)…\(end) (of \(newest - 1); more queued from \(remaining))")
        } else {
            logger.debug("backfill: requesting records \(range.start)…\(end)")
        }
        Task { [weak self] in
            do {
                try await monitor.requestHistoricalBackfill(fromSequence: range.start, count: range.count)
            } catch {
                self?.logger.debug("historical backfill request failed: \(String(describing: error)); hole stays queued")

                Task { @MainActor in
                    guard let self, self.pendingBackfillFrom == range.remaining else { return }
                    self.pendingBackfillFrom = have
                }
            }
        }
    }
}
