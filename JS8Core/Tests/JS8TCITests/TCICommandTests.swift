import XCTest
@testable import JS8TCI

final class TCICommandTests: XCTestCase {
    func testParse() {
        XCTAssertEqual(TCICommand.parse("VFO:0,0,7078000;TRX:0,true;"),
                       [TCICommand("vfo", ["0", "0", "7078000"]), TCICommand("trx", ["0", "true"])])
        XCTAssertEqual(TCICommand.parse(" ready ; "), [TCICommand("ready")])
        XCTAssertEqual(TCICommand.parse("modulations_list:am, usb ,digu;"), [TCICommand("modulations_list", ["am", "usb", "digu"])])
        XCTAssertEqual(TCICommand.parse(""), [])
        XCTAssertEqual(TCICommand.parse(";;:;"), [TCICommand("")])   // a nameless command is kept and ignored later
        XCTAssertEqual(TCICommand.parse("vfo:0,0;"), [TCICommand("vfo", ["0", "0"])])
    }

    /// A connection cut in mid-message hands over the piece as if it were whole.
    func testAFinalPartWithNoSemicolonIsIgnored() {
        XCTAssertEqual(TCICommand.parse("trx:0,true;vfo:0,0,7078"), [TCICommand("trx", ["0", "true"])])
        XCTAssertEqual(TCICommand.parse("ready"), [])
    }

    func testWire() {
        XCTAssertEqual(TCICommand("vfo", ["0", "0", "7078000"]).wire, "vfo:0,0,7078000;")
        XCTAssertEqual(TCICommand("ready").wire, "ready;")
    }

    func testArguments() {
        let c = TCICommand.parse("trx:0,TRUE,x,18446744073709551615;")[0]
        XCTAssertEqual(c.int(0), 0); XCTAssertEqual(c.bool(1), true)
        XCTAssertNil(c.int(2)); XCTAssertNil(c.bool(2)); XCTAssertNil(c.int(9)); XCTAssertNil(c.bool(-1))
        XCTAssertEqual(c.uint64(3), UInt64.max); XCTAssertNil(c.int(3))
    }
}
