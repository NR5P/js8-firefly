import XCTest
@testable import JS8TCI

final class TCISessionTests: XCTestCase {
    /// A session that has heard Link705's greeting, and every event it gave.
    private func greeted() -> (TCISession, [TCISession.Event]) {
        var session = TCISession()
        var events: [TCISession.Event] = []
        for line in ["protocol:Link705,2.1;", "device:link705;", "receive_only:false;", "trx_count:1;",
                     "channels_count:1;", "vfo_limits:100000,56000000;", "if_limits:0,0;",
                     "modulations_list:am,sam,lsb,usb,digl,digu,nfm;", "dds:0,7074000;", "if:0,0,0;",
                     "vfo:0,0,7074000;", "modulation:0,usb;", "trx:0,false;", "tune:0,false;",
                     "tx_enable:0,true;", "split_enable:0,false;", "ready;", "start;"] {
            events += session.receive(line)
        }
        return (session, events)
    }

    func testGreeting() {
        let (s, events) = greeted()
        XCTAssertEqual(events, [.frequency(7074000), .mode("usb"), .trx(false), .ready])
        XCTAssertTrue(s.isReady); XCTAssertTrue(s.canTransmit)
        XCTAssertEqual(s.device, "link705"); XCTAssertEqual(s.frequency, 7074000); XCTAssertEqual(s.mode, "usb")
        XCTAssertTrue(s.modes.contains("digu")); XCTAssertEqual(s.audioChannels, 2)
    }

    func testSetupAsksForDataModeOnlyWhenNeeded() {
        var (s, _) = greeted()
        XCTAssertEqual(s.setupCommands(setDataMode: true),
                       ["audio_samplerate:12000;", "audio_stream_sample_type:int16;", "audio_stream_channels:1;", "modulation:0,digu;", "audio_start:0;"])
        XCTAssertEqual(s.setupCommands(setDataMode: false).count, 4)
        _ = s.receive("MODULATION:0,DIGU;")
        XCTAssertFalse(s.setupCommands(setDataMode: true).contains("modulation:0,digu;"))
        var bare = TCISession(); _ = bare.receive("modulations_list:usb,lsb;modulation:0,usb;ready;")
        XCTAssertFalse(bare.setupCommands(setDataMode: true).contains("modulation:0,digu;"))
    }

    func testWhenTheServerWillNotTransmit() {
        var (a, _) = greeted(); _ = a.receive("receive_only:true;"); XCTAssertFalse(a.canTransmit)
        var (b, _) = greeted(); _ = b.receive("tx_enable:0,false;"); XCTAssertFalse(b.canTransmit)
        XCTAssertFalse(TCISession().canTransmit)
    }

    func testAnotherReceiverThatMayNotTransmitDoesNotStopReceiver0() {
        var (s, _) = greeted(); _ = s.receive("tx_enable:1,false;")
        XCTAssertTrue(s.txEnabled); XCTAssertTrue(s.canTransmit)
    }

    func testEventsAfterTheGreeting() {
        var (s, _) = greeted()
        XCTAssertEqual(s.receive("vfo:0,0,7078000;dds:0,7078000;"), [.frequency(7078000)])
        XCTAssertEqual(s.receive("trx:0,true;"), [.trx(true)]); XCTAssertTrue(s.trx)
        XCTAssertEqual(s.receive("vfo:1,0,14074000;vfo:0,1,14074000;trx:1,true;"), [])
        XCTAssertEqual(s.receive("audio_stream_channels:1;audio_samplerate:48000;"), [])
        XCTAssertEqual(s.audioChannels, 1); XCTAssertEqual(s.audioRate, 48000)
    }

    func testNonsenseChangesNothing() {
        var (s, _) = greeted(); let before = s.frequency
        XCTAssertEqual(s.receive("::::,,;vfo;vfo:0;vfo:0,0,abc;trx:0;trx:0,maybe;rx_sensors:0,-90.5;"), [])
        XCTAssertEqual(s.frequency, before)
    }

    func testCommandsToSend() {
        XCTAssertEqual(TCISession.setFrequency(7078000), "vfo:0,0,7078000;")
        XCTAssertEqual(TCISession.key(true), "trx:0,true,tci;"); XCTAssertEqual(TCISession.key(false), "trx:0,false;")
        XCTAssertEqual(TCISession.readFrequency, "vfo:0,0;")
    }
}
