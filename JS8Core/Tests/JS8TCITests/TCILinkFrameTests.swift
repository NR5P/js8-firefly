import Network
import XCTest
@testable import JS8TCI

final class TCILinkFrameTests: XCTestCase {
    func testTxFrameAnswersInTheFormatAndChannelsAsked() throws {
        let chrono = TCIFrameHeader(receiver: 0, sampleRate: 48000, format: .float32, length: 8, type: .txChrono, channels: 2, count: 4)
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 1), 4)
        let f = try TCIFrame.decode(TCILink.txFrame(answering: chrono, mono: [0.1, 0.2, 0.3, 0.4], fallbackChannels: 1, count: 9))
        XCTAssertEqual(f.header.type, .txAudio); XCTAssertEqual(f.header.channels, 2); XCTAssertEqual(f.header.length, 8)
        XCTAssertEqual(f.header.format, .float32); XCTAssertEqual(f.header.sampleRate, 48000); XCTAssertEqual(f.header.count, 9)
        XCTAssertEqual(f.samples, [0.1, 0.1, 0.2, 0.2, 0.3, 0.3, 0.4, 0.4])
    }

    func testAChronoWithNoChannelCountUsesTheOneAgreed() throws {
        let chrono = TCIFrameHeader(receiver: 0, sampleRate: 48000, format: .int16, length: 2048, type: .txChrono, channels: 0, count: 0)
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 1), 2048)
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 2), 1024)
        let f = try TCIFrame.decode(TCILink.txFrame(answering: chrono, mono: [1, -1], fallbackChannels: 2, count: 0))
        XCTAssertEqual(f.header.channels, 2)
        XCTAssertEqual(f.samples, [1, 1, -1, -1])
    }

    func testTxFrameCapsARunawayRequest() {
        var chrono = TCIFrameHeader(receiver: 0, sampleRate: 48000, format: .int16, length: .max, type: .txChrono, channels: 1, count: 0)
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 1), 48000)
        chrono.sampleRate = 0; XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 1), 0)

        // The reply fits in one message, whatever the rate, format and channel count.
        let room = TCI.maxMessageBytes - TCIFrameHeader.size
        chrono.sampleRate = .max
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 1), room / 2)
        for format in TCISampleFormat.allCases {
            for channels: UInt32 in [1, 2, 3, 1000, 200_000] {
                chrono.format = format; chrono.channels = channels
                let n = TCILink.txFrames(asked: chrono, fallbackChannels: 1)
                XCTAssertEqual(n, room / (Int(channels) * format.bytesPerSample))
                let reply = TCILink.txFrame(answering: chrono, mono: [Float](repeating: 0, count: n), fallbackChannels: 1, count: 0)
                XCTAssertLessThanOrEqual(reply.count, TCI.maxMessageBytes)
            }
        }
        chrono.channels = .max
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: 1), 0)
        XCTAssertEqual(TCILink.txFrame(answering: chrono, mono: [], fallbackChannels: 1, count: 0).count, TCIFrameHeader.size)
        chrono.channels = 0
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: .max), 0)
        XCTAssertEqual(TCILink.txFrame(answering: chrono, mono: [], fallbackChannels: .max, count: 0).count, TCIFrameHeader.size)
        XCTAssertEqual(TCILink.txFrames(asked: chrono, fallbackChannels: .min), room / 4)
    }

    func testTargets() {
        XCTAssertEqual(TCILink.Target.host("link705.local", 40001).place, "link705.local:40001")
        XCTAssertEqual(TCILink.Target.service("Link705 on tx500mp").place, "Link705 on tx500mp")
    }

    func testTargetEndpoints() {
        func url(_ text: String) -> NWEndpoint { .url(URL(string: text)!) }
        XCTAssertEqual(TCILink.Target.host("link705.local", 40001).endpoint, url("ws://link705.local:40001/"))
        XCTAssertEqual(TCILink.Target.host("192.168.1.5", 40001).endpoint, url("ws://192.168.1.5:40001/"))
        XCTAssertEqual(TCILink.Target.host("::1", 40002).endpoint, url("ws://[::1]:40002/"))
        XCTAssertEqual(TCILink.Target.host("[::1]", 40002).endpoint, url("ws://[::1]:40002/"))
        XCTAssertEqual(TCILink.Target.host("fe80::1%en0", 40001).endpoint, url("ws://[fe80::1%25en0]:40001/"))
        // No URL can be formed from these.
        for host in ["a b", "h/p", "u@h", ""] {
            XCTAssertEqual(TCILink.Target.host(host, 40001).endpoint, .hostPort(host: .init(host), port: 40001), host)
        }
        XCTAssertEqual(TCILink.Target.service("Link705 on tx500mp").endpoint,
                       .service(name: "Link705 on tx500mp", type: "_tci._tcp", domain: "local.", interface: nil))
    }
}
