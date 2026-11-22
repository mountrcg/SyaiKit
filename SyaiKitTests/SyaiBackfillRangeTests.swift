//
//  SyaiBackfillRangeTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

final class SyaiBackfillRangeTests: XCTestCase {
    private func range(
        have: UInt16, newest: UInt16, firstRequestable: UInt16 = 30, maxCount: UInt16 = 400
    ) -> (start: UInt16, count: UInt16, remaining: UInt16?)? {
        SyaiCGMManager.backfillRange(
            have: have, newest: newest, firstRequestable: firstRequestable, maxCount: maxCount
        )
    }

    func testContiguousStreamRequestsNothing() {
        XCTAssertNil(range(have: 2904, newest: 2905))
    }

    func testAlreadyHaveTheNewestRequestsNothing() {
        XCTAssertNil(range(have: 2905, newest: 2905))
        XCTAssertNil(range(have: 2910, newest: 2905))
    }

    func testSingleMissingRecordIsRequested() {
        let r = range(have: 3063, newest: 3065)
        XCTAssertEqual(r?.start, 3064)
        XCTAssertEqual(r?.count, 1)
        XCTAssertNil(r?.remaining)
    }

    func testGapIncludesEveryRecordAndExcludesTriggeringLiveFrame() {
        let r = range(have: 3060, newest: 3075)
        XCTAssertEqual(r?.start, 3061)
        XCTAssertEqual(r?.count, 14)
        XCTAssertNil(r?.remaining)
    }

    func testZeroCountRequestsNothing() {
        XCTAssertNil(range(have: 30, newest: 40, maxCount: 0))
    }

    func testOneRecordChunksKeepTheTail() {
        let r = range(have: 30, newest: 33, maxCount: 1)
        XCTAssertEqual(r?.start, 31)
        XCTAssertEqual(r?.count, 1)
        XCTAssertEqual(r?.remaining, 31)
        let last = range(have: 31, newest: 33, maxCount: 1)
        XCTAssertEqual(last?.start, 32)
        XCTAssertEqual(last?.count, 1)
        XCTAssertNil(last?.remaining)
    }

    func testWarmupEraRecordsAreClampedOut() {
        let r = range(have: 5, newest: 61, firstRequestable: 30)
        XCTAssertEqual(r?.start, 30)
        XCTAssertEqual(r?.count, 31, "30…60")
    }

    func testGapEntirelyBelowTheWarmupClampRequestsNothing() {
        XCTAssertNil(range(have: 2, newest: 20, firstRequestable: 30))
    }

    func testWideGapIsChunkedWithoutSkippingRecords() {
        for maxCount: UInt16 in [18, 20, 400] {
            var have: UInt16 = 100
            var requested: [UInt16] = []
            while let r = range(have: have, newest: 1001, maxCount: maxCount) {
                XCTAssertLessThanOrEqual(r.count, maxCount)
                requested += Array(r.start ..< r.start + r.count)
                guard let remaining = r.remaining else { break }
                XCTAssertEqual(remaining, r.start + r.count - 1)
                have = remaining
            }
            XCTAssertEqual(requested, Array(UInt16(101) ... UInt16(1000)))
        }
    }

    func testSaturatedSequencesDoNotTrap() {
        XCTAssertNil(range(have: .max, newest: .max))
        XCTAssertNil(range(have: .max, newest: 0))
        XCTAssertNil(range(have: 0, newest: 0, firstRequestable: 0))
        let r = range(have: 65530, newest: .max)
        XCTAssertEqual(r?.start, 65531)
        XCTAssertEqual(r?.count, 4)
        XCTAssertNil(r?.remaining)
    }
}

/// Pins the per-firmware chunk size. One history notify packet is 176 B, an
/// 8-byte header plus fixed-width records, and the sensor is only trusted to
/// serve a request that fits in one, because at least one V1.7 build mis-serves
/// a paged response while its header keeps counting correctly.
final class SyaiBackfillChunkSizeTests: XCTestCase {
    func testChunkFitsOneNotifyPacket() {
        let packetBytes = 176
        let usable = packetBytes - SyaiFrameCipher.headerWidth
        for version in ["V1.6", "V1.7"] {
            let recLen = SyaiFrameCipher.recordLength(parseVersion: version)
            let chunk = Int(SyaiCGMManager.maxBackfillRequestCount(parseVersion: version))
            XCTAssertLessThanOrEqual(
                chunk * recLen, usable,
                "\(version): a \(chunk)-record request must not spill into a second packet"
            )
        }
    }

    func testMatchesTheRecordCountsSeenOnTheWire() {
        XCTAssertEqual(SyaiCGMManager.maxBackfillRequestCount(parseVersion: "V1.7"), 18)
        XCTAssertEqual(SyaiCGMManager.maxBackfillRequestCount(parseVersion: "V1.6"), 20)
    }

    /// An unknown version must not silently get V1.6's larger chunk: 9-byte
    /// records are the safe assumption for anything we can't identify.
    func testUnknownVersionIsNotGivenTheLargerChunk() {
        let unknown = SyaiCGMManager.maxBackfillRequestCount(parseVersion: "V1.5")
        XCTAssertLessThanOrEqual(
            Int(unknown) * 9, 176 - SyaiFrameCipher.headerWidth,
            "an unidentified sensor must still fit one packet at the larger record width"
        )
    }
}
