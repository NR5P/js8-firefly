import XCTest
@testable import JS8TCI

final class TCIAddressTests: XCTestCase {
    private func check(_ typed: String, _ host: String, _ port: UInt16, line: UInt = #line) {
        XCTAssertEqual(TCIAddress(typed: typed, port: 40001), TCIAddress(host: host, port: port), typed, line: line)
    }

    func testAHostAloneTakesThePortOfTheField() {
        check("192.168.1.5", "192.168.1.5", 40001)
        check("ws://radio.local", "radio.local", 40001)
        XCTAssertEqual(TCIAddress(typed: "radio.local", port: 50001), TCIAddress(host: "radio.local", port: 50001))
    }

    func testATypedPortWins() {
        check("192.168.1.5:40002", "192.168.1.5", 40002)
        check("radio.local:40002", "radio.local", 40002)
        check("ws://192.168.1.5:40002/", "192.168.1.5", 40002)
        check("WS://radio.local:40002", "radio.local", 40002)
        check("radio.local:65535", "radio.local", 65535)
    }

    func testIPv6() {
        check("fe80::1%en0", "fe80::1%en0", 40001)
        check("[fe80::1%en0]:40002", "fe80::1%en0", 40002)
        check("[::1]", "::1", 40001)
        check("ws://[::1]:40002/", "::1", 40002)
        check("[::1]:0", "::1", 40001)
    }

    func testAPortThatIsNoneIsLeftOut() {
        for port in ["", "abc", "0", "70000", "-1", "+80", "٤٠"] { check("192.168.1.5:" + port, "192.168.1.5", 40001) }
    }

    func testSpacesAround() {
        check("  192.168.1.5:40002 \n", "192.168.1.5", 40002)
        check(" ws://radio.local ", "radio.local", 40001)
    }

    func testNoHostIsNoAddress() {
        for typed in ["", "   ", "\n", "ws://", " ws:// ", "ws:///", ":", ":40002", "[]", "[]:40002", "["] {
            XCTAssertNil(TCIAddress(typed: typed, port: 40001), typed)
        }
    }

    /// Whatever is typed: no trap, and never an empty host or port 0 from the text.
    func testAnyTextIsTaken() {
        let parts = ["[", "]", ":", "::", "/", "ws://", "%", " ", "1", "40002", "99999999999999999999", "a", "é", "👩‍👩‍👧", "\u{301}", "\0"]
        for a in parts { for b in parts { for c in parts { for d in parts {
            if let address = TCIAddress(typed: a + b + c + d, port: 40001) {
                XCTAssertFalse(address.host.isEmpty); XCTAssertNotEqual(address.port, 0)
                _ = TCILink.Target.host(address.host, address.port).endpoint
            }
        } } } }
    }
}
