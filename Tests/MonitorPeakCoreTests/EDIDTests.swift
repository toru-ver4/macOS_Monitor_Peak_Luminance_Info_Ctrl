import Foundation
import XCTest
@testable import MonitorPeakCore

func syntheticEDID(extensions: [[UInt8]] = [hdrBlock()]) -> Data {
    var base = [UInt8](repeating: 0, count: 128)
    base.replaceSubrange(0..<8, with: [0, 255, 255, 255, 255, 255, 255, 0])
    base[126] = UInt8(extensions.count)
    return Data(checksum(base) + extensions.flatMap(checksum))
}

func checksum(_ block: [UInt8]) -> [UInt8] {
    Array(block.prefix(127)) + [0 &- block.prefix(127).reduce(UInt8(0), &+)]
}

func hdrBlock(code: UInt8 = 138, average: UInt8 = 64) -> [UInt8] {
    var cta = [UInt8](repeating: 0, count: 128)
    cta.replaceSubrange(0..<11, with: [2, 3, 11, 0, 0xE6, 6, 4, 1, code, average, 30])
    return cta
}

final class EDIDTests: XCTestCase {
    func testEncoding() throws {
        let edid = try EDID(syntheticEDID())
        for (nits, code) in [(400.0, 96), (800, 128), (1000, 138), (600, 115)] {
            let result = try edid.preview(nits)
            XCTAssertEqual(Int(result.code), code)
            XCTAssertEqual(result.encoded, EDID.nits(UInt8(code)))
            XCTAssertEqual(try EDID(result.data).maximumCode, UInt8(code))
        }
    }

    func testPreservesAllExtensionsAndOnlyChangesTwoBytes() throws {
        var unknown = [UInt8](repeating: 0x43, count: 128)
        unknown[0] = 0x70
        let data = syntheticEDID(extensions: [unknown, hdrBlock()])
        let result = try EDID(data).preview(400)
        XCTAssertEqual(data.count, 384)
        XCTAssertEqual(zip(data, result.data).enumerated().compactMap {
            $0.element.0 == $0.element.1 ? nil : $0.offset
        }, [264, 383])
        XCTAssertLessThan(try XCTUnwrap(result.encodedMinimum), try XCTUnwrap(result.originalMinimum))
    }

    func testNoChange() throws {
        let data = syntheticEDID()
        XCTAssertEqual(try EDID(data).preview(1000).data, data)
    }

    func testMissingAndCorruptInputs() {
        let data = syntheticEDID()
        var damaged = data
        damaged[127] ^= 1
        for input in [syntheticEDID(extensions: []), Data(data.dropLast()), damaged,
                      syntheticEDID(extensions: [hdrBlock(code: 0)]),
                      syntheticEDID(extensions: [hdrBlock(), hdrBlock()])] {
            XCTAssertThrowsError(try EDID(input))
        }
    }

    func testInvalidMetadata() {
        for (index, value) in [(2, 10), (6, 2), (7, 129), (4, 0xE3), (9, 150)] {
            var block = hdrBlock()
            block[index] = UInt8(value)
            XCTAssertThrowsError(try EDID(syntheticEDID(extensions: [block])))
        }
    }

    func testInvalidLuminance() throws {
        let edid = try EDID(syntheticEDID())
        for input in [0, 51, 199, Double.nan, .infinity, -.infinity, 20000] {
            XCTAssertThrowsError(try edid.preview(input))
        }
    }
}
