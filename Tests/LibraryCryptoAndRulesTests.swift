import CommonCrypto
import Foundation
import Security
import XCTest
@testable import ShuttleSeat

final class LibraryCryptoAndRulesTests: XCTestCase {
    private static let harRSASPKIBase64 = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDHPsDoc0Fo4Gt1SaAHV8CJCUBWMDO8Walh9nsNomDGo2+4BeTE2Xhe4hjhLKMCT9WpwDIG/mI25WJcsKl8qms2EN3CpxiPpjKNJZ7K6XLQrzKdW4EoSuAGKiji6/2yjF5hOlajfUCmSaj82u/8zc6HYMYyoEWQbJ4Yd3e3E/NVcwIDAQAB"

    // MARK: - 1. LibraryCrypto

    func testGenerateAESKeyLengthAndAlphanumericCharset() {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        let key1 = LibraryCrypto.generateAESKey(length: 16)
        let key2 = LibraryCrypto.generateAESKey(length: 16)

        XCTAssertEqual(key1.count, 16)
        XCTAssertEqual(key2.count, 16)
        XCTAssertTrue(key1.unicodeScalars.allSatisfy { allowed.contains($0) })
        XCTAssertTrue(key2.unicodeScalars.allSatisfy { allowed.contains($0) })
        XCTAssertNotEqual(key1, key2)
        XCTAssertEqual(LibraryCrypto.generateAESKey(length: 0), "")
    }

    func testEncryptSeatDevIdAndZeroPaddedDeterminismAndFormat() throws {
        let aesKey = "AbCdEf1234567890"
        let encryptedDevId = try LibraryCrypto.encryptSeatDevId(100456, aesKey: aesKey)
        let encryptedString = try LibraryCrypto.encryptStringZeroPadded("100456", aesKey: aesKey)

        XCTAssertEqual(encryptedDevId, encryptedString)
        XCTAssertEqual(encryptedDevId.count, 32)
        XCTAssertNotNil(encryptedDevId.range(of: "^[0-9A-F]{32}$", options: .regularExpression))

        // Verify AES-128-CBC ZeroPadding independently via CommonCrypto.
        var padded = Data("100456".utf8)
        padded.append(Data(repeating: 0, count: 16 - padded.count))
        var referenceOut = Data(count: 32)
        var referenceLen = 0
        let keyBytes = Array(aesKey.utf8)
        let ivBytes = Array(LibraryCrypto.aesIV.utf8)
        let status = referenceOut.withUnsafeMutableBytes { outPtr in
            padded.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(0),
                    keyBytes, keyBytes.count,
                    ivBytes,
                    inPtr.baseAddress, padded.count,
                    outPtr.baseAddress, 32,
                    &referenceLen
                )
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        let expectedHex = referenceOut.prefix(referenceLen).map { String(format: "%02X", $0) }.joined()
        XCTAssertEqual(encryptedDevId, expectedHex)

        // Exact 16-byte input stays 1 block (32 hex chars), zero-padded equivalent matches, empty input is 1 block.
        let exact16 = try LibraryCrypto.encryptStringZeroPadded("1234567890123456", aesKey: aesKey)
        XCTAssertEqual(exact16.count, 32)
        XCTAssertNotNil(exact16.range(of: "^[0-9A-F]{32}$", options: .regularExpression))

        let paddedExplicitly = try LibraryCrypto.encryptStringZeroPadded(
            "100456" + String(repeating: "\0", count: 10),
            aesKey: aesKey
        )
        XCTAssertEqual(encryptedDevId, paddedExplicitly)

        let emptyCipher = try LibraryCrypto.encryptStringZeroPadded("", aesKey: aesKey)
        XCTAssertEqual(emptyCipher.count, 32)
        XCTAssertNotNil(emptyCipher.range(of: "^[0-9A-F]{32}$", options: .regularExpression))

        let twoBlocks = try LibraryCrypto.encryptStringZeroPadded("12345678901234567", aesKey: aesKey)
        XCTAssertEqual(twoBlocks.count, 64)
        XCTAssertNotNil(twoBlocks.range(of: "^[0-9A-F]{64}$", options: .regularExpression))
    }

    func testEncryptStringZeroPaddedRejectsInvalidAESKeyLength() {
        for badKey in ["", "short", "12345678901234567", "中文密钥12345678"] {
            XCTAssertThrowsError(try LibraryCrypto.encryptSeatDevId(1, aesKey: badKey)) { error in
                guard case LibraryCryptoError.invalidAESKey = error else {
                    XCTFail("Expected invalidAESKey, got \(error)")
                    return
                }
            }
        }
    }

    func testStripSPKIHeaderToPKCS1AndEncryptAESKeyWithHARPublicKey() throws {
        let spkiData = try XCTUnwrap(Data(base64Encoded: Self.harRSASPKIBase64))
        let pkcs1Data = try LibraryCrypto.stripSPKIHeaderToPKCS1(spkiData)

        XCTAssertEqual(pkcs1Data.first, 0x30)
        XCTAssertLessThan(pkcs1Data.count, spkiData.count)

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        var cfError: Unmanaged<CFError>?
        let secKey = SecKeyCreateWithData(pkcs1Data as CFData, attributes as CFDictionary, &cfError)
        XCTAssertNotNil(secKey)
        if let secKey = secKey {
            XCTAssertEqual(SecKeyGetBlockSize(secKey), 128)
        }

        let aesKey = "AbCdEf1234567890"
        let wrappedBase64A = try LibraryCrypto.encryptAESKeyWithRSA(aesKey, spkiBase64PublicKey: Self.harRSASPKIBase64)
        let wrappedBase64B = try LibraryCrypto.encryptAESKeyWithRSA(
            aesKey,
            spkiBase64PublicKey: "\n " + Self.harRSASPKIBase64 + "\n"
        )
        let cipherA = try XCTUnwrap(Data(base64Encoded: wrappedBase64A))
        let cipherB = try XCTUnwrap(Data(base64Encoded: wrappedBase64B))
        XCTAssertEqual(cipherA.count, 128)
        XCTAssertEqual(cipherB.count, 128)
        XCTAssertNotEqual(cipherA, cipherB)

        XCTAssertThrowsError(try LibraryCrypto.stripSPKIHeaderToPKCS1(Data([0x30, 0x00])))
        XCTAssertThrowsError(try LibraryCrypto.encryptAESKeyWithRSA("short", spkiBase64PublicKey: Self.harRSASPKIBase64))
        XCTAssertThrowsError(try LibraryCrypto.encryptAESKeyWithRSA(aesKey, spkiBase64PublicKey: "not-valid-base64!!!"))
    }

    // MARK: - 2. LibraryOpeningRule

    func testOpeningDateForTargetDateMatchesBeijingMidnightPreviousDay() {
        let opening = LibraryOpeningRule.openingDate(forTargetDate: "2026-12-14")
        let expected = makeBeijingDate(year: 2026, month: 12, day: 13, hour: 0, minute: 0, second: 0)
        XCTAssertEqual(opening, expected)
        XCTAssertNil(LibraryOpeningRule.openingDate(forTargetDate: ""))
        XCTAssertNil(LibraryOpeningRule.openingDate(forTargetDate: "2026/12/14"))
        XCTAssertNil(LibraryOpeningRule.openingDate(forTargetDate: "2026-02-30"))
    }

    func testIsAlreadyOpenAndDateHelpers() {
        let oneSecondBefore = makeBeijingDate(year: 2026, month: 12, day: 12, hour: 23, minute: 59, second: 59)
        let exactOpening = makeBeijingDate(year: 2026, month: 12, day: 13, hour: 0, minute: 0, second: 0)
        let oneSecondAfter = makeBeijingDate(year: 2026, month: 12, day: 13, hour: 0, minute: 0, second: 1)

        XCTAssertFalse(LibraryOpeningRule.isAlreadyOpen(targetDate: "2026-12-14", now: oneSecondBefore))
        XCTAssertTrue(LibraryOpeningRule.isAlreadyOpen(targetDate: "2026-12-14", now: exactOpening))
        XCTAssertTrue(LibraryOpeningRule.isAlreadyOpen(targetDate: "2026-12-14", now: oneSecondAfter))
        XCTAssertFalse(LibraryOpeningRule.isAlreadyOpen(targetDate: "invalid", now: exactOpening))

        // 2026-12-12 23:30 +0800 -> today + next 2 days in Beijing time.
        let lateNightBeijing = makeBeijingDate(year: 2026, month: 12, day: 12, hour: 23, minute: 30, second: 0)
        XCTAssertEqual(
            LibraryOpeningRule.availableTargetDates(now: lateNightBeijing),
            ["2026-12-12", "2026-12-13", "2026-12-14"]
        )
        let earlyMorningBeijing = makeBeijingDate(year: 2026, month: 12, day: 13, hour: 0, minute: 30, second: 0)
        XCTAssertEqual(
            LibraryOpeningRule.availableTargetDates(now: earlyMorningBeijing),
            ["2026-12-13", "2026-12-14", "2026-12-15"]
        )

        XCTAssertEqual(LibraryOpeningRule.compactDateString(from: "2026-12-14"), "20261214")
    }

    // MARK: - 3. LibrarySeat Coordinate Parsing & Availability

    func testLibrarySeatCoordinateParsing() throws {
        let valid = makeSeat(devId: 1, devName: "A01", coordinate: "8.257919,89.558233")
        XCTAssertEqual(try XCTUnwrap(valid.xPercent), 8.257919, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(valid.yPercent), 89.558233, accuracy: 1e-6)

        let clamped = makeSeat(devId: 2, devName: "A02", coordinate: " -5.0 , 120.5 ")
        XCTAssertEqual(clamped.xPercent, 0.0)
        XCTAssertEqual(clamped.yPercent, 100.0)

        for raw in [nil, "", "8.25", "1,2,3", "abc,50", "nan,50"] {
            let invalid = makeSeat(devId: 3, devName: "A03", coordinate: raw)
            XCTAssertNil(invalid.xPercent)
            XCTAssertNil(invalid.yPercent)
        }
    }

    func testLibrarySeatAvailabilityStatesAndBoundaryTouching() {
        let freeSeat = makeSeat(devId: 10, devName: "A10")
        XCTAssertEqual(
            freeSeat.availability(from: "2026-12-14 08:00:00", to: "2026-12-14 12:00:00"),
            .available
        )
        XCTAssertTrue(freeSeat.isAvailable(from: "08:00", to: "12:00"))

        let occupiedSeat = makeSeat(
            devId: 11,
            devName: "A11",
            resvInfo: [
                LibrarySeatResvSlot(
                    id: "slot-1",
                    uuid: "u-1",
                    resvId: 1,
                    startTime: "2026-12-14 08:00:00",
                    endTime: "2026-12-14 10:00:00",
                    resvStatus: 1029
                )
            ]
        )

        // Adjacent boundary-touching windows are non-overlapping.
        XCTAssertEqual(
            occupiedSeat.availability(from: "2026-12-14 06:00:00", to: "2026-12-14 08:00:00"),
            .partiallyOccupied
        )
        XCTAssertEqual(
            occupiedSeat.availability(from: "10:00", to: "12:00"),
            .partiallyOccupied
        )
        XCTAssertTrue(occupiedSeat.isAvailable(from: "10:00", to: "12:00"))

        // Overlapping windows conflict.
        XCTAssertEqual(
            occupiedSeat.availability(from: "2026-12-14 09:00:00", to: "2026-12-14 11:00:00"),
            .conflict
        )
        XCTAssertEqual(occupiedSeat.availability(from: "08:00", to: "10:00"), .conflict)
        XCTAssertEqual(occupiedSeat.availability(from: "07:00", to: "11:00"), .conflict)
        XCTAssertFalse(occupiedSeat.isAvailable(from: "08:30", to: "09:30"))

        // Offline / closed / invalid windows are unavailable.
        let offlineSeat = makeSeat(devId: 12, devName: "A12", devStatus: 1, openState: 1)
        XCTAssertEqual(offlineSeat.availability(from: "08:00", to: "10:00"), .unavailable)
        XCTAssertFalse(offlineSeat.isAvailable(from: "08:00", to: "10:00"))

        let closedSeat = makeSeat(devId: 13, devName: "A13", devStatus: 0, openState: 0)
        XCTAssertEqual(closedSeat.availability(from: "08:00", to: "10:00"), .unavailable)

        XCTAssertEqual(freeSeat.availability(from: "12:00", to: "12:00"), .unavailable)
        XCTAssertEqual(freeSeat.availability(from: "14:00", to: "12:00"), .unavailable)
    }

    func testNearestFallbackSeatsOrdersByDistanceAndFiltersTakenOrConflicting() {
        let takenAnchor = makeSeat(devId: 100, devName: "A10", coordinate: "10,10")
        let nearPartial = makeSeat(
            devId: 101,
            devName: "A11",
            coordinate: "12,10",
            resvInfo: [
                LibrarySeatResvSlot(
                    id: "s1",
                    uuid: nil,
                    resvId: nil,
                    startTime: "2026-12-14 08:00:00",
                    endTime: "2026-12-14 10:00:00",
                    resvStatus: nil
                )
            ]
        )
        let closerConflict = makeSeat(
            devId: 102,
            devName: "A09",
            coordinate: "10.5,10",
            resvInfo: [
                LibrarySeatResvSlot(
                    id: "s2",
                    uuid: nil,
                    resvId: nil,
                    startTime: "2026-12-14 09:30:00",
                    endTime: "2026-12-14 11:00:00",
                    resvStatus: nil
                )
            ]
        )
        let closerOffline = makeSeat(devId: 103, devName: "A08", devStatus: 2, coordinate: "10.2,10")
        let midFree = makeSeat(devId: 104, devName: "A20", coordinate: "15,14")
        let farFree = makeSeat(devId: 105, devName: "A30", coordinate: "50,50")
        let noCoordNearNumber = makeSeat(devId: 106, devName: "A12", coordinate: nil)

        let fallbacks = LibraryOpeningRule.nearestFallbackSeats(
            from: [farFree, noCoordNearNumber, closerOffline, closerConflict, takenAnchor, midFree, nearPartial],
            excludingDevIds: [100],
            anchorX: 10,
            anchorY: 10,
            anchorName: "A10",
            beginTime: "2026-12-14 10:00:00",
            endTime: "2026-12-14 12:00:00"
        )

        XCTAssertEqual(fallbacks.map { $0.devId }, [101, 104, 105, 106])
    }

    // MARK: - 4. LibraryTimeSlotSplitter Multi-Hour & All-Day Segmentation

    func testTimeSlotSplitterAllDayFourHourChunks() {
        let segments = LibraryTimeSlotSplitter.split(
            startMinutes: 8 * 60,
            endMinutes: 22 * 60,
            maxSegmentMinutes: 240,
            minSegmentMinutes: 30
        )
        XCTAssertEqual(
            segments.map(\.label),
            ["08:00-12:00", "12:00-16:00", "16:00-20:00", "20:00-22:00"]
        )
        XCTAssertEqual(segments.first?.startTime, "08:00:00")
        XCTAssertEqual(segments.last?.endTime, "22:00:00")
    }

    func testTimeSlotSplitterRebalancesShortTailAndSupportsNoSplit() {
        // 4h15m split by 4h (min 30m) should rebalance to 3h45m + 30m instead of a 15m tail.
        let rebalanced = LibraryTimeSlotSplitter.split(
            startMinutes: 8 * 60,
            endMinutes: 12 * 60 + 15,
            maxSegmentMinutes: 240,
            minSegmentMinutes: 30
        )
        XCTAssertEqual(rebalanced.map(\.label), ["08:00-11:45", "11:45-12:15"])

        // No split (nil limit) keeps full-day single segment.
        let single = LibraryTimeSlotSplitter.split(
            startMinutes: 8 * 60,
            endMinutes: 22 * 60,
            maxSegmentMinutes: nil
        )
        XCTAssertEqual(single.map(\.label), ["08:00-22:00"])

        XCTAssertEqual(LibraryTimeSlotSplitter.parseMinutes("08:30"), 510)
        XCTAssertEqual(LibraryTimeSlotSplitter.parseMinutes("2026-12-14 22:00:00"), 1320)
        XCTAssertNil(LibraryTimeSlotSplitter.parseMinutes("invalid"))
    }

    // MARK: - Helpers

    private func makeBeijingDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = BeijingTime.timeZone
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = BeijingTime.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return calendar.date(from: comps)!
    }

    private func makeSeat(
        devId: Int,
        devName: String,
        devStatus: Int = 0,
        openState: Int = 1,
        coordinate: String? = "50,50",
        resvInfo: [LibrarySeatResvSlot] = []
    ) -> LibrarySeat {
        return LibrarySeat(
            devId: devId,
            devSn: devId,
            devName: devName,
            devStatus: devStatus,
            openState: openState,
            roomId: 1,
            roomName: "三层东区",
            labId: 2,
            labName: "良乡图书馆",
            coordinate: coordinate,
            openStart: "08:00",
            openEnd: "22:00",
            resvRule: nil,
            resvInfo: resvInfo
        )
    }

    func testLibrarySeatAndStudyRoomDecodeNullFields() throws {
        let seatJSON = """
        [{"devId":"101","devSn":null,"devName":null,"devStatus":"0","openState":1,"roomId":2,"roomName":null,"labId":3,"labName":null,"openStart":null,"openEnd":null,"resvInfo":[{"id":1,"startTime":null,"endTime":"2026-12-26 10:00:00"}]}]
        """
        let seats = try JSONDecoder().decode([LibrarySeat].self, from: Data(seatJSON.utf8))
        XCTAssertEqual(seats.count, 1)
        XCTAssertEqual(seats[0].devId, 101)
        XCTAssertEqual(seats[0].devName, "")
        XCTAssertEqual(seats[0].resvInfo.count, 1)
        XCTAssertEqual(seats[0].resvInfo[0].id, "1")
        XCTAssertEqual(seats[0].resvInfo[0].startTime, "")

        let roomJSON = """
        [{"devId":202,"devSn":null,"devName":null,"minUser":"2","maxUser":4,"roomName":null,"labName":null,"openStart":null,"openEnd":null,"resvInfo":null}]
        """
        let rooms = try JSONDecoder().decode([LibraryStudyRoom].self, from: Data(roomJSON.utf8))
        XCTAssertEqual(rooms.count, 1)
        XCTAssertEqual(rooms[0].devId, 202)
        XCTAssertEqual(rooms[0].devName, "")
        XCTAssertEqual(rooms[0].minUser, 2)
        XCTAssertEqual(rooms[0].maxUser, 4)
        XCTAssertTrue(rooms[0].resvInfo.isEmpty)
    }
}
