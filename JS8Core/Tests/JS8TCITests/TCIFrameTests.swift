import XCTest
@testable import JS8TCI

final class TCIFrameTests: XCTestCase {
    func testHeaderLayout() {
        let d = TCIFrame.encode(type: .rxAudio, samples: [0.5], format: .float32, rate: 48000, channels: 1, count: 7)
        XCTAssertEqual(d.count, 68)
        XCTAssertEqual([UInt8](d[4..<8]), [0x80, 0xBB, 0, 0])      // 48000
        XCTAssertEqual([UInt8](d[8..<12]), [3, 0, 0, 0])           // float32
        XCTAssertEqual([UInt8](d[20..<24]), [1, 0, 0, 0])          // length
        XCTAssertEqual([UInt8](d[24..<28]), [1, 0, 0, 0])          // type
        XCTAssertEqual([UInt8](d[28..<32]), [1, 0, 0, 0])          // channels
        XCTAssertEqual([UInt8](d[32..<36]), [7, 0, 0, 0])          // count
        XCTAssertEqual([UInt8](d[64..<68]), [0, 0, 0, 0x3F])       // 0.5
    }
    func testRoundTripEveryFormat() throws {
        let v: [Float] = [0, 0.25, -0.5, 1, -1]
        for f in TCISampleFormat.allCases {
            let back = try TCIFrame.decode(TCIFrame.encode(type: .txAudio, samples: v, format: f, rate: 12000, channels: 1, count: 0))
            XCTAssertEqual(back.header.format, f); XCTAssertEqual(back.samples.count, 5)
            for (a, b) in zip(back.samples, v) { XCTAssertEqual(a, b, accuracy: 1.0 / 32000) }
        }
    }
    func testInt24IsLittleEndianSigned() throws {
        var d = TCIFrame.encode(type: .rxAudio, samples: [], format: .int24, rate: 48000, channels: 1, count: 0)
        d.replaceSubrange(20..<24, with: [2, 0, 0, 0]); d.append(contentsOf: [0xFF, 0xFF, 0x7F, 0x00, 0x00, 0x80])
        let s = try TCIFrame.decode(d).samples
        XCTAssertEqual(s[0], 1, accuracy: 1e-6); XCTAssertEqual(s[1], -8388608.0 / 8388607.0, accuracy: 1e-6)
    }
    func testClipping() throws {
        let s = try TCIFrame.decode(TCIFrame.encode(type: .txAudio, samples: [2, -3], format: .int16, rate: 48000, channels: 1, count: 0)).samples
        XCTAssertEqual(s, [1, -1])
    }
    func testShortAndUnknown() {
        XCTAssertThrowsError(try TCIFrame.decode(Data(count: 63))) { XCTAssertEqual($0 as? TCIFrameError, .tooShort(63)) }
        var d = Data(count: 64); d[8] = 9
        XCTAssertThrowsError(try TCIFrame.decode(d)) { XCTAssertEqual($0 as? TCIFrameError, .unknownFormat(9)) }
        d[8] = 0; d[24] = 7
        XCTAssertThrowsError(try TCIFrame.decode(d)) { XCTAssertEqual($0 as? TCIFrameError, .unknownType(7)) }
    }
    func testLengthIsCheckedAgainstTheBytesPresent() throws {
        var d = TCIFrame.encode(type: .rxAudio, samples: [0.1, 0.2, 0.3], format: .int16, rate: 48000, channels: 1, count: 0)
        d.replaceSubrange(20..<24, with: [0xFF, 0xFF, 0xFF, 0xFF])           // promises 4 thousand million values
        XCTAssertEqual(try TCIFrame.decode(d).samples.count, 3)
        d.replaceSubrange(20..<24, with: [2, 0, 0, 0]); d.append(0x55)        // fewer asked than present, and a stray byte
        XCTAssertEqual(try TCIFrame.decode(d).samples.count, 2)
    }
    func testChronoKeepsItsLength() throws {
        var d = TCIFrame.encode(type: .txChrono, samples: [], format: .float32, rate: 48000, channels: 2, count: 3)
        d.replaceSubrange(20..<24, with: [0x00, 0x08, 0, 0])
        let f = try TCIFrame.decode(d)
        XCTAssertEqual(f.header.length, 2048); XCTAssertEqual(f.samples, []); XCTAssertEqual(f.header.channels, 2)
    }
    func testChannel0() throws {
        let two = try TCIFrame.decode(TCIFrame.encode(type: .rxAudio, samples: [1, 2, 3, 4].map { Float($0) / 10 }, format: .float32, rate: 48000, channels: 2, count: 0))
        XCTAssertEqual(two.channel0(fallbackChannels: 1), [0.1, 0.3])
        var zero = two; zero.header.channels = 0
        XCTAssertEqual(zero.channel0(fallbackChannels: 2), [0.1, 0.3]); XCTAssertEqual(zero.channel0(fallbackChannels: 1).count, 4)
    }
    func testRandomBytesNeverCrash() {
        var g = SystemRandomNumberGenerator()
        for n in 0..<400 {
            let d = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
            _ = try? TCIFrame.decode(d)
        }
    }
    // Random bytes alone almost never carry a known format, so set valid format and type words to reach the samples.
    func testRandomFramesWithValidHeadersNeverCrash() throws {
        func put(_ word: UInt32, at offset: Int, in d: inout Data) {
            d.replaceSubrange(offset..<offset + 4, with: (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) })
        }
        for format in TCISampleFormat.allCases {
            for body in 0..<40 {                                       // includes a partial last sample
                for type in UInt32(0)...4 {
                    var d = Data((0..<64 + body).map { _ in UInt8.random(in: 0...255) })
                    let length = Bool.random() ? UInt32.random(in: 0...50) : UInt32.random(in: 0...UInt32.max)
                    let channels = Bool.random() ? UInt32.random(in: 0...3) : UInt32.random(in: 0...UInt32.max)
                    put(format.rawValue, at: 8, in: &d)
                    put(length, at: 20, in: &d)
                    put(type, at: 24, in: &d)
                    put(channels, at: 28, in: &d)
                    let slice = (Data([9, 9, 9]) + d)[3...]
                    let f = try TCIFrame.decode(slice)
                    XCTAssertEqual(f.samples.count, min(Int(length), body / format.bytesPerSample))
                    XCTAssertLessThanOrEqual(f.channel0(fallbackChannels: Int.random(in: 0...3)).count, f.samples.count)
                }
            }
        }
    }
    func testDecodingASliceOfLargerData() throws {     // Data slices do not start at index 0
        let whole = Data([9, 9, 9]) + TCIFrame.encode(type: .rxAudio, samples: [0.5], format: .float32, rate: 48000, channels: 1, count: 0)
        XCTAssertEqual(try TCIFrame.decode(whole[3...]).samples, [0.5])
    }
}
