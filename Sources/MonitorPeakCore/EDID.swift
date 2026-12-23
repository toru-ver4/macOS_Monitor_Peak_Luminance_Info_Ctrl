import Foundation

public struct PeakError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct PeakPreview {
    public let requested: Double
    public let code: UInt8
    public let encoded: Double
    public let originalMinimum: Double?
    public let encodedMinimum: Double?
    public let data: Data
}

public struct EDID {
    public let data: Data
    private let hdrIndex: Int
    public let needsMaximumInsertion: Bool
    /// Zero denotes an unspecified or absent peak. Use maximumNits for display.
    public let maximumCode: UInt8
    public var maximumNits: Double? { maximumCode == 0 ? nil : Self.nits(maximumCode) }
    public let averageCode: UInt8?
    public let minimumCode: UInt8?

    public static func nits(_ code: UInt8) -> Double {
        50 * pow(2, Double(code) / 32)
    }

    public init(_ data: Data) throws {
        let bytes = Array(data)
        guard bytes.count >= 128, bytes.count.isMultiple(of: 128),
              bytes.prefix(8).elementsEqual([0, 255, 255, 255, 255, 255, 255, 0]),
              bytes.count == (Int(bytes[126]) + 1) * 128 else {
            throw PeakError("EDID ヘッダーまたは拡張数が不正です")
        }
        var candidates: [(index: Int, length: Int)] = []
        // The native DTD count covers the entire EDID, including the base block.
        func isTiming(_ index: Int) -> Bool { bytes[index] != 0 || bytes[index + 1] != 0 }
        var timings = stride(from: 54, to: 126, by: 18).filter(isTiming).count
        var nativeTimings = 0
        for base in stride(from: 0, to: bytes.count, by: 128) {
            guard bytes[base..<base + 128].reduce(UInt8(0), &+) == 0 else {
                throw PeakError("EDID ブロックのチェックサムが不正です")
            }
            guard base > 0, bytes[base] == 2 else { continue }
            guard bytes[base + 1] == 3 else {
                throw PeakError("未対応の CTA リビジョンです")
            }
            let end = Int(bytes[base + 2])
            nativeTimings = max(nativeTimings, Int(bytes[base + 3] & 15))
            if end == 0 {
                guard bytes[base + 4..<base + 127].allSatisfy({ $0 == 0 }) else {
                    throw PeakError("CTA のデータ領域が不正です")
                }
                continue
            }
            guard (4...127).contains(end) else {
                throw PeakError("CTA のデータ境界が不正です")
            }
            timings += stride(from: base + end, through: base + 127 - 18, by: 18).filter(isTiming).count
            var offset = base + 4
            while offset < base + end {
                let header = bytes[offset]
                let length = Int(header & 31)
                guard offset + 1 + length <= base + end else {
                    throw PeakError("CTA データブロックが境界を越えています")
                }
                if header >> 5 == 7 {
                    guard length > 0 else { throw PeakError("CTA 拡張タグが欠損しています") }
                    if bytes[offset + 1] == 6 {
                        guard (3...6).contains(length) else {
                            throw PeakError("HDR Static Metadata の長さに対応していません")
                        }
                        candidates.append((offset, length))
                    }
                }
                offset += 1 + length
            }
        }
        guard nativeTimings <= timings else { throw PeakError("ネイティブタイミング数が記述数を超えています") }
        guard candidates.count == 1, let candidate = candidates.first else {
            throw PeakError(candidates.isEmpty ? "HDR Static Metadata がありません" : "HDR Static Metadata が複数あります")
        }
        let start = candidate.index
        guard bytes[start + 2] & 4 != 0 else { throw PeakError("PQ 非対応です") }
        guard bytes[start + 2] & 0xF0 == 0, bytes[start + 3] == 1 else {
            throw PeakError("HDR Static Metadata のフラグに対応していません")
        }
        if candidate.length == 3 {
            // A zero at the end of a full timing descriptor is not padding.
            let base = start / 128 * 128
            let checksum = base + 127
            var padding = base + Int(bytes[base + 2])
            while padding + 18 <= checksum, isTiming(padding) { padding += 18 }
            guard padding < checksum, bytes[padding..<checksum].allSatisfy({ $0 == 0 }) else {
                throw PeakError("最大輝度欄を追加できる CTA 末尾の空き領域がありません")
            }
        }
        let maximum = candidate.length >= 4 ? bytes[start + 4] : 0
        let average = candidate.length >= 5 ? bytes[start + 5] : 0
        let minimum = candidate.length >= 6 ? bytes[start + 6] : 0
        guard maximum == 0 || average <= maximum else { throw PeakError("最大輝度が全画面平均を下回っています") }
        self.data = data
        hdrIndex = start
        needsMaximumInsertion = candidate.length == 3
        maximumCode = maximum
        averageCode = average == 0 ? nil : average
        minimumCode = minimum == 0 ? nil : minimum
    }

    public enum PeakRounding { case nearestCode, atLeast }

    public func preview(_ requested: Double, rounding: PeakRounding = .nearestCode) throws -> PeakPreview {
        guard requested.isFinite, (Self.nits(1)...Self.nits(255)).contains(requested) else {
            throw PeakError("指定輝度が有効範囲外です")
        }
        var code = UInt8((32 * log2(requested / 50)).rounded())
        // Compare actual encoded values. ceil(log2(...)) can overshoot at exact boundaries.
        if rounding == .atLeast, code < 255, Self.nits(code) < requested {
            code += 1
        }
        guard code >= (averageCode ?? 1),
              averageCode.map({ requested >= Self.nits($0) }) ?? true else {
            throw PeakError("符号化後の最大輝度が全画面平均を下回ります")
        }
        let maximumIndex = hdrIndex + 4
        let base = hdrIndex / 128 * 128
        let checksumIndex = base + 127
        var bytes = Array(data)
        if needsMaximumInsertion {
            bytes.remove(at: checksumIndex - 1)
            bytes.insert(code, at: maximumIndex)
            bytes[hdrIndex] += 1
            bytes[base + 2] += 1
        } else {
            bytes[maximumIndex] = code
        }
        bytes[checksumIndex] = 0 &- bytes[base..<checksumIndex].reduce(UInt8(0), &+)
        let revised = Data(bytes)
        let parsed = try EDID(revised)
        // Undo only the permitted edits and compare every byte, including other extensions.
        if needsMaximumInsertion {
            bytes.remove(at: maximumIndex)
            bytes.insert(0, at: checksumIndex - 1)
            bytes[hdrIndex] -= 1
            bytes[base + 2] -= 1
        } else {
            bytes[maximumIndex] = maximumCode
        }
        bytes[checksumIndex] = data[data.startIndex + checksumIndex]
        guard parsed.maximumCode == code, bytes.elementsEqual(data) else {
            throw PeakError("変更差分が不正です")
        }
        func minimum(at peak: Double) -> Double? {
            minimumCode.map { peak * pow(Double($0) / 255, 2) / 100 }
        }
        let encoded = Self.nits(code)
        return PeakPreview(requested: requested, code: code, encoded: encoded,
                           originalMinimum: maximumNits.flatMap(minimum),
                           encodedMinimum: minimum(at: encoded), data: revised)
    }
}
