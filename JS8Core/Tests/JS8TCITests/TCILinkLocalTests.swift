import Network
import XCTest
@testable import JS8TCI

/// The link against a scripted server, for what the bench never does or does not show.
final class TCILinkLocalTests: XCTestCase {
    private static let greeting = "vfo:0,0,7074000;trx:0,false;tx_enable:0,true;ready;"

    /// A server that sends a greeting and notes what the client says, in order.
    private final class Radio: @unchecked Sendable {
        let heard = Box<[String]>([])
        let frames = Box<[TCIFrame]>([])
        private let peer: Box<LocalServer.Peer?>
        private let server: LocalServer

        init(greeting: String = TCILinkLocalTests.greeting) throws {
            let peer = Box<LocalServer.Peer?>(nil)
            self.peer = peer
            server = try LocalServer(onReady: { client in
                peer.update { $0 = client }
                client.send(Data(greeting.utf8), .text)
            }, onText: { [heard] text in heard.update { $0.append(text) } },
            onBinary: { [frames] data in frames.update { $0.append(contentsOf: (try? TCIFrame.decode(data)).map { [$0] } ?? []) } },
            onClose: { [heard] in heard.update { $0.append("(closed)") } })
        }

        var target: TCILink.Target {
            guard case .url(let url) = server.endpoint else { fatalError("the server's endpoint is a URL") }
            return .host("127.0.0.1", UInt16(url.port!))
        }

        func say(_ text: String) { peer.value?.send(Data(text.utf8), .text) }
        func send(_ frame: Data) { peer.value?.send(frame, .binary) }
        func close() { peer.value?.close() }

        /// What came after the setup commands.
        var afterSetup: [String] { Array(heard.value.drop { $0 != "audio_start:0;" }.dropFirst()) }

        func askForAudio(length: UInt32, format: TCISampleFormat = .int16, channels: UInt32 = 1, rate: UInt32 = 48000) {
            var frame = TCIFrame.encode(type: .txChrono, samples: [], format: format, rate: rate, channels: channels, count: 0)
            withUnsafeBytes(of: length.littleEndian) { frame.replaceSubrange(20..<24, with: $0) }
            send(frame)
        }
    }

    private var opened: [LinkRecorder] = []

    override func tearDown() {
        opened.forEach { $0.link.close() }
        opened = []
    }

    private func connected(to radio: Radio, setDataMode: Bool = false) -> LinkRecorder {
        let r = LinkRecorder(radio.target, setDataMode: setDataMode)
        opened.append(r)
        r.connect()
        return r
    }

    func testCloseWhileKeyedSendsTheUnkeyFirst() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.key(true)
        XCTAssertTrue(waitUntil(5) { radio.afterSetup == ["trx:0,true,tci;"] }, "\(radio.heard.value)")
        r.link.close()
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertTrue(waitUntil(5) { radio.heard.value.last == "(closed)" })
        XCTAssertEqual(radio.afterSetup, ["trx:0,true,tci;", "trx:0,false;", "(closed)"])
    }

    func testLettingGoOfAKeyedLinkUnkeysToo() throws {
        let radio = try Radio()
        var link: TCILink? = TCILink(target: radio.target, setDataMode: false)
        link?.open()
        XCTAssertTrue(waitUntil(5) { link!.canTransmit })
        link?.key(true)
        link = nil
        XCTAssertTrue(waitUntil(5) { radio.heard.value.last == "(closed)" })
        XCTAssertEqual(radio.afterSetup, ["trx:0,true,tci;", "trx:0,false;", "(closed)"])
    }

    func testSetsUpAudioAndTheDataMode() throws {
        let radio = try Radio(greeting: "modulations_list:usb,digu;modulation:0,usb;ready;")
        _ = connected(to: radio, setDataMode: true)
        let setup = ["audio_samplerate:12000;", "audio_stream_sample_type:int16;", "audio_stream_channels:1;",
                     "modulation:0,digu;", "audio_start:0;"]
        XCTAssertTrue(waitUntil(5) { radio.heard.value == setup }, "\(radio.heard.value)")
    }

    /// Two sets close together are followed by one read.
    func testALaterFrequencyReplacesTheReadBackStillWaiting() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.setFrequency(7_078_000)
        Thread.sleep(forTimeInterval: 0.3)
        r.link.setFrequency(7_079_000)
        Thread.sleep(forTimeInterval: 1.7)
        XCTAssertEqual(radio.afterSetup, ["vfo:0,0,7078000;", "vfo:0,0,7079000;", "vfo:0,0;"])
    }

    /// Stereo float32 although mono int16 was asked for, with two blocks lost.
    func testLostReceiveBlocksComeAsSilenceInFrontOfTheNext() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        XCTAssertEqual(r.link.streamRate, 48000)
        func send(_ count: UInt32, receiver: UInt32 = 0) {
            let stereo = (0..<960).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }
            radio.send(TCIFrame.encode(type: .rxAudio, samples: stereo, format: .float32, rate: 24000, channels: 2,
                                       receiver: receiver, count: count))
        }
        send(7); send(8, receiver: 1); radio.send(Data([1, 2, 3])); send(10)
        XCTAssertTrue(waitUntil(5) { r.audio.value.count == 2 })
        let blocks = r.audio.value
        let block = [Float](repeating: 0.5, count: 480)
        XCTAssertEqual(blocks[0].samples, block)
        XCTAssertEqual(blocks[1].samples, [Float](repeating: 0, count: 960) + block)
        XCTAssertEqual(blocks[1].time, blocks[0].time + 0.02, accuracy: 1e-6)
        XCTAssertEqual(blocks.map(\.rate), [24000, 24000])
        XCTAssertEqual(r.link.streamRate, 24000)
    }

    /// Few blocks lost, but huge ones: seconds of silence at the highest rate.
    func testLostHugeBlocksDoNotFillMemoryWithSilence() throws {
        let radio = try Radio()
        let time = Box(1000.0)
        let r = LinkRecorder(radio.target, clock: { time.value })
        opened.append(r)
        r.connect()
        let block = [Float](repeating: 0, count: 500_000)
        func send(_ count: UInt32) {
            radio.send(TCIFrame.encode(type: .rxAudio, samples: block, format: .int16, rate: 384_000, channels: 1, count: count))
        }
        send(1)
        XCTAssertTrue(waitUntil(5) { r.audio.value.count == 1 })
        time.update { $0 += 4 * 500_000 / 384_000 }                 // just when the fourth block after it is due
        send(5)
        XCTAssertTrue(waitUntil(5) { r.audio.value.count == 2 })
        XCTAssertEqual(r.audio.value.map(\.samples.count), [500_000, 500_000])
    }

    /// A small change of the clock is not drift, so the timeline has to be told of it.
    func testReceiveAudioIsPlacedByTheClockAgainAfterARestart() throws {
        let radio = try Radio()
        let time = Box(1000.0)
        let r = LinkRecorder(radio.target, clock: { time.value })
        opened.append(r)
        r.connect()
        func send(_ count: UInt32) {
            let block = [Float](repeating: 0.5, count: 480)
            radio.send(TCIFrame.encode(type: .rxAudio, samples: block, format: .float32, rate: 24000, channels: 1, count: count))
            XCTAssertTrue(waitUntil(5) { r.audio.value.count == Int(count) })
        }
        send(1)
        time.update { $0 += 0.03 }                                  // 0.01 s late
        send(2)
        time.update { $0 += 0.02 + 0.1 }                            // on time, on a clock moved by 0.1 s
        r.link.restartReceiveTimeline()
        send(3)
        time.update { $0 += 0.03 }
        send(4)
        let times = r.audio.value.map(\.time)
        XCTAssertEqual(times.count, 4)
        for (time, expected) in zip(times, [999.98, 1000.0, 1000.13, 1000.15]) {
            XCTAssertEqual(time, expected, accuracy: 1e-6)
        }
    }

    func testReceiveAudioAtARateOutOfRangeIsDropped() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        func send(_ rate: UInt32) {
            radio.send(TCIFrame.encode(type: .rxAudio, samples: [0.5, 0.5], format: .float32, rate: rate, channels: 1, count: 0))
        }
        send(7999); send(400_000); radio.say("vfo:0,0,1;")
        XCTAssertTrue(r.hears(.frequency(1)))
        XCTAssertEqual(r.audio.value.count, 0)
        XCTAssertEqual(r.link.streamRate, 48000)
        send(8000)
        XCTAssertTrue(waitUntil(5) { r.audio.value.count == 1 })
        XCTAssertEqual(r.audio.value.map(\.rate), [8000])
        XCTAssertEqual(r.link.streamRate, 8000)
    }

    func testARateNamedOutOfRangeChangesNothing() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        radio.say("audio_samplerate:7999;"); radio.say("audio_samplerate:384001;vfo:0,0,1;")
        XCTAssertTrue(r.hears(.frequency(1)))
        XCTAssertEqual(r.link.streamRate, 48000)
    }

    /// Audio made for one rate and played at another would go on the air at the wrong speed.
    func testARequestAtAnotherRateThanTheFeedsUnkeys() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.prepare(.looping(rate: 48000))
        r.link.key(true)
        radio.askForAudio(length: 64, rate: 44100)
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.noTransmitAudio), within: 0.8))
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertTrue(waitUntil(5) { radio.afterSetup == ["trx:0,true,tci;", "trx:0,false;"] }, "\(radio.heard.value)")
        radio.askForAudio(length: 64, rate: 44100); radio.say("vfo:0,0,1;")
        XCTAssertTrue(r.hears(.frequency(1)))
        XCTAssertEqual(r.cuts.count, 1)
        XCTAssertEqual(radio.frames.value, [])
        XCTAssertEqual(r.states, [.connecting, .connected])
    }

    /// With no feed any usable rate gets silence. One out of range counts as no request at all.
    func testARequestAtARateOutOfRangeIsIgnored() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.key(true)
        radio.askForAudio(length: 64, rate: 44100)
        XCTAssertTrue(waitUntil(0.8) { radio.frames.value.count == 1 })
        for _ in 0..<8 {
            radio.askForAudio(length: 64, rate: 7999); radio.askForAudio(length: 64, rate: 400_000)
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.noTransmitAudio), within: 0.5))
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertEqual(radio.frames.value.count, 1)
        XCTAssertEqual(r.states.last, .connected)
    }

    func testTheRateIsTheOneTheServerNames() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        radio.say("audio_samplerate:24000;")
        XCTAssertTrue(waitUntil(5) { r.link.streamRate == 24000 })
    }

    func testRequestsAreAnsweredFromTheFeedOnlyWhileKeyed() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        radio.askForAudio(length: 100)                              // not keyed: no answer
        radio.say("vfo:0,0,1;")
        XCTAssertTrue(r.hears(.frequency(1)))
        r.link.key(true)
        XCTAssertTrue(r.link.isKeyed)
        XCTAssertTrue(waitUntil(5) { radio.afterSetup.last == "trx:0,true,tci;" })
        radio.askForAudio(length: 64)                               // no feed: silence
        XCTAssertTrue(waitUntil(5) { radio.frames.value.count == 1 })
        r.link.prepare(.looping(rate: 48000))
        XCTAssertTrue(r.link.isFeeding(now: 0))
        radio.askForAudio(length: 64, format: .float32, channels: 2)
        XCTAssertTrue(waitUntil(5) { radio.frames.value.count == 2 })
        let answers = radio.frames.value
        XCTAssertEqual(answers.map(\.samples), [[Float](repeating: 0, count: 64), [Float](repeating: 0.5, count: 64)])
        XCTAssertEqual(answers.map(\.header.channels), [1, 2])
        XCTAssertEqual(answers.map(\.header.count), [0, 1])
        XCTAssertEqual(r.link.txFramesSent, 64 + 32)
        r.link.prepare(nil)
        XCTAssertFalse(r.link.isFeeding(now: 0))
    }

    func testNoRequestForAudioUnkeysAndStaysConnected() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.key(true)
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.noTransmitAudio), within: 3))
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertTrue(waitUntil(5) { radio.afterSetup == ["trx:0,true,tci;", "trx:0,false;"] })
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(r.cuts.count, 1)
        XCTAssertEqual(r.states, [.connecting, .connected])
    }

    /// The echo of an unkeying that comes after the next keying is not the server stopping that one.
    func testALateEchoOfOurUnkeyingDoesNotCutTheNextTransmission() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.key(true); r.link.key(false); r.link.key(true)
        radio.say("trx:0,true;"); radio.say("trx:0,false;"); radio.say("trx:0,true;vfo:0,0,1;")
        XCTAssertTrue(r.hears(.frequency(1)))
        XCTAssertTrue(r.link.isKeyed)
        XCTAssertEqual(r.cuts, [])
        radio.say("trx:0,false;")
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.stoppedTransmission), within: 0.8))
        XCTAssertFalse(r.link.isKeyed)
    }

    /// The server said this before it read our keying, and then keys the radio all the same.
    func testAnUnkeyingThatCrossesOurKeyingStillUnkeysTheRadio() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.prepare(.looping(rate: 48000))
        r.link.key(true)
        radio.say("trx:0,false;"); radio.say("trx:0,true;")
        radio.askForAudio(length: 64)
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.stoppedTransmission), within: 0.8))
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertTrue(waitUntil(2) { radio.afterSetup == ["trx:0,true,tci;", "trx:0,false;"] }, "\(radio.afterSetup)")
        // The echo of that unkeying is no news.
        radio.say("trx:0,false;vfo:0,0,1;")
        XCTAssertTrue(r.hears(.frequency(1)))
        XCTAssertEqual(r.cuts, [TCIMessage.stoppedTransmission])
        XCTAssertEqual(r.states.last, .connected)
    }

    /// With the echoes of the keyings between them, and from a server that does not send those.
    func testTwoLateEchoesDoNotCutTheThirdTransmission() throws {
        for echoes in [["true", "false", "true", "false", "true"], ["false", "false"]] {
            let radio = try Radio()
            let r = connected(to: radio)
            r.link.prepare(.looping(rate: 48000))
            for on in [true, false, true, false, true] { r.link.key(on) }
            echoes.forEach { radio.say("trx:0,\($0);") }
            radio.askForAudio(length: 64)
            XCTAssertTrue(waitUntil(0.8) { radio.frames.value.count == 1 }, "\(echoes)")
            XCTAssertTrue(r.link.isKeyed)
            XCTAssertEqual(r.cuts, [])
            // The next one is the server's own.
            radio.say("trx:0,false;")
            XCTAssertTrue(r.hears(.cutShort(TCIMessage.stoppedTransmission), within: 0.8))
            r.link.close()
        }
    }

    func testUnkeyingIsSentEvenWhenNotKeyed() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.key(false)
        XCTAssertTrue(waitUntil(2) { radio.afterSetup == ["trx:0,false;"] }, "\(radio.afterSetup)")
        // This server does not echo it. Once it confirms a keying, its next false is its own.
        r.link.key(true)
        radio.say("trx:0,true;"); radio.say("trx:0,false;")
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.stoppedTransmission), within: 0.8))
        XCTAssertFalse(r.link.isKeyed)
    }

    func testKeyingWhereItIsNotAllowedSendsNothing() throws {
        let radio = try Radio(greeting: "receive_only:true;ready;")
        let r = connected(to: radio)
        XCTAssertFalse(r.link.canTransmit)
        r.link.key(true)
        XCTAssertTrue(r.hears(.cutShort(TCIMessage.cannotTransmit)))
        XCTAssertFalse(r.link.isKeyed)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(radio.afterSetup, [])
    }

    func testLosingTheConnectionWhileKeyedSaysSoFirst() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        r.link.key(true)
        radio.close()
        XCTAssertTrue(r.hears(.state(.failed(TCIMessage.stoppedAnswering))))
        XCTAssertEqual(r.events.value.suffix(2), [.cutShort(TCIMessage.stoppedAnswering), .state(.failed(TCIMessage.stoppedAnswering))])
        XCTAssertFalse(r.link.isKeyed)
        XCTAssertFalse(r.link.canTransmit)
    }

    func testASilentServerFails() throws {
        let radio = try Radio()
        let r = connected(to: radio)
        XCTAssertTrue(r.hears(.state(.failed(TCIMessage.stoppedAnswering)), within: 4))
        XCTAssertEqual(r.cuts, [])
    }

    func testAServerThatIsNeverReadyFails() throws {
        let radio = try Radio(greeting: "vfo:0,0,7074000;")
        let r = LinkRecorder(radio.target)
        opened.append(r)
        r.link.open()
        XCTAssertTrue(r.hears(.state(.failed(TCIMessage.noAnswer(radio.target.place))), within: 6))
        XCTAssertEqual(r.events.value, [.state(.connecting), .frequency(7_074_000), .state(.failed(TCIMessage.noAnswer(radio.target.place)))])
    }

    func testClosingInsideACallbackIsTheLastWord() throws {
        let radio = try Radio()
        let calls = Box(0)
        let link = TCILink(target: radio.target, setDataMode: false)
        // The greeting brings a frequency, a trx and a state in one message.
        link.onFrequency = { [unowned link] _ in calls.update { $0 += 1 }; link.close() }
        link.onTrx = { _ in calls.update { $0 += 1 } }
        link.onState = { if $0 != .connecting { calls.update { $0 += 1 } } }
        link.open()
        XCTAssertTrue(waitUntil(5) { calls.value > 0 })
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(calls.value, 1)
    }

    /// Whatever is under way when another thread closes the link, nothing is called afterwards.
    func testNothingIsCalledOnceCloseHasReturned() throws {
        let radio = try Radio()
        for round in 0..<60 {
            let closed = Box(false), late = Box(0)
            let note: @Sendable () -> Void = { if closed.value { late.update { $0 += 1 } } }
            let link = TCILink(target: radio.target, setDataMode: false)
            link.onState = { _ in note() }
            link.onFrequency = { _ in note() }
            link.onTrx = { _ in note(); usleep(200); note() }
            link.onTxCutShort = { _ in note() }
            link.open()
            usleep(UInt32(round * 100))
            link.key(true)
            link.close()
            closed.update { $0 = true }
            usleep(2000)
            XCTAssertEqual(late.value, 0)
        }
    }

    func testCallsOutOfOrderDoNothing() throws {
        let radio = try Radio()
        let r = LinkRecorder(radio.target)
        r.link.setFrequency(7_078_000); r.link.key(false)
        r.link.close(); r.link.close()
        r.link.open(); r.link.key(true); r.link.setFrequency(7_078_000)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(r.events.value, [])
        XCTAssertEqual(radio.heard.value, [])
    }
}
