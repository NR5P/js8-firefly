import Foundation

/// How the sample values of a binary frame are written. All are little-endian.
public enum TCISampleFormat: UInt32, Sendable, CaseIterable {
    case int16 = 0, int24 = 1, int32 = 2, float32 = 3

    public var bytesPerSample: Int {
        switch self {
        case .int16: return 2
        case .int24: return 3
        case .int32, .float32: return 4
        }
    }

    /// The integer that stands for 1.0; 1 for float32.
    fileprivate var fullScale: Double {
        switch self {
        case .int16: return 32767
        case .int24: return 8388607
        case .int32: return 2147483647
        case .float32: return 1
        }
    }
}

public enum TCIStreamType: UInt32, Sendable { case iq = 0, rxAudio = 1, txAudio = 2, txChrono = 3, lineOut = 4 }

/// The 64 bytes at the start of a binary frame.
public struct TCIFrameHeader: Equatable, Sendable {
    public static let size = 64
    public var receiver: UInt32, sampleRate: UInt32, format: TCISampleFormat
    /// The number of sample values, as the sender wrote it. It may not match the bytes that follow.
    public var length: UInt32, type: TCIStreamType, channels: UInt32, count: UInt32

    public init(receiver: UInt32, sampleRate: UInt32, format: TCISampleFormat, length: UInt32,
                type: TCIStreamType, channels: UInt32, count: UInt32) {
        self.receiver = receiver
        self.sampleRate = sampleRate
        self.format = format
        self.length = length
        self.type = type
        self.channels = channels
        self.count = count
    }
}

public enum TCIFrameError: Error, Equatable { case tooShort(Int), unknownFormat(UInt32), unknownType(UInt32) }

/// One binary message: a header and the samples after it.
public struct TCIFrame: Equatable, Sendable {
    public var header: TCIFrameHeader
    /// -1...1, interleaved; as many as `header.length` says, or fewer if fewer arrived.
    public var samples: [Float]

    public static func decode(_ data: Data) throws -> TCIFrame {
        guard data.count >= TCIFrameHeader.size else { throw TCIFrameError.tooShort(data.count) }
        // The raw buffer starts at offset 0 even when `data` is a slice.
        return try data.withUnsafeBytes { bytes -> TCIFrame in
            func word(_ index: Int) -> UInt32 {
                UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self))
            }
            guard let format = TCISampleFormat(rawValue: word(2)) else { throw TCIFrameError.unknownFormat(word(2)) }
            guard let type = TCIStreamType(rawValue: word(6)) else { throw TCIFrameError.unknownType(word(6)) }
            let header = TCIFrameHeader(receiver: word(0), sampleRate: word(1), format: format,
                                        length: word(5), type: type, channels: word(7), count: word(8))

            let size = format.bytesPerSample
            let present = (bytes.count - TCIFrameHeader.size) / size
            let n = min(Int(header.length), present)
            let samples = (0..<n).map { value(bytes, at: TCIFrameHeader.size + $0 * size, as: format) }
            return TCIFrame(header: header, samples: samples)
        }
    }

    public static func encode(type: TCIStreamType, samples: [Float], format: TCISampleFormat, rate: UInt32,
                              channels: UInt32, receiver: UInt32 = 0, count: UInt32) -> Data {
        var data = Data(capacity: TCIFrameHeader.size + samples.count * format.bytesPerSample)
        func append(_ word: UInt32, bytes: Int = 4) {
            for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: word >> (8 * i))) }
        }
        // receiver, sample_rate, format, codec, crc, length, type, channels, count, seven reserved
        for word in [receiver, rate, format.rawValue, 0, 0, UInt32(truncatingIfNeeded: samples.count),
                     type.rawValue, channels, count, 0, 0, 0, 0, 0, 0, 0] {
            append(word)
        }
        for sample in samples {
            let x = clipped(sample)
            if format == .float32 {
                append(x.bitPattern)
            } else {
                // In Double: as a Float, int32's full scale rounds up past Int32.max.
                let integer = Int32((Double(x) * format.fullScale).rounded())
                append(UInt32(bitPattern: integer), bytes: format.bytesPerSample)
            }
        }
        return data
    }

    /// The first channel of the interleaved samples.
    public func channel0(fallbackChannels: Int) -> [Float] {
        let channels = header.channels == 0 ? fallbackChannels : Int(header.channels)
        guard channels > 1 else { return samples }
        return stride(from: 0, to: samples.count, by: channels).map { samples[$0] }
    }

    /// The sample at `offset`; the caller has checked that all its bytes are there.
    private static func value(_ bytes: UnsafeRawBufferPointer, at offset: Int, as format: TCISampleFormat) -> Float {
        let integer: Int32
        switch format {
        case .int16:
            integer = Int32(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
        case .int24:
            let low = UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
            integer = Int32(bitPattern: low << 8) >> 8      // extends the sign
        case .int32:
            integer = Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self))
        case .float32:
            let bits = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            return clipped(Float(bitPattern: bits))
        }
        return Float(Double(integer) / format.fullScale)
    }

    /// Limited to -1...1; not-a-number becomes silence.
    private static func clipped(_ x: Float) -> Float {
        x.isNaN ? 0 : min(max(x, -1), 1)
    }
}
