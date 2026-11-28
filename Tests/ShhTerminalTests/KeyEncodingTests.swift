import XCTest

@testable import ShhTerminal

final class KeyEncodingTests: XCTestCase {
    func testEscapeEncoding() {
        let expected = Data([0x1B])
        XCTAssertEqual(TerminalKeyEncoder.escape(), expected)
        XCTAssertEqual(TerminalKeyEncoder.encode(.escape), expected)
    }

    func testTabEncoding() {
        let normalTab = Data([0x09])
        XCTAssertEqual(TerminalKeyEncoder.tab(shift: false), normalTab)
        XCTAssertEqual(TerminalKeyEncoder.encode(.tab(shift: false)), normalTab)

        let shiftTab = Data([0x1B, 0x5B, 0x5A])  // ESC [ Z
        XCTAssertEqual(TerminalKeyEncoder.tab(shift: true), shiftTab)
        XCTAssertEqual(TerminalKeyEncoder.encode(.tab(shift: true)), shiftTab)
    }

    func testArrowKeysNormalMode() {
        let cases: [(ArrowDirection, [UInt8])] = [
            (.up, [0x1B, 0x5B, 0x41]),
            (.down, [0x1B, 0x5B, 0x42]),
            (.right, [0x1B, 0x5B, 0x43]),
            (.left, [0x1B, 0x5B, 0x44]),
        ]
        for (direction, bytes) in cases {
            XCTAssertEqual(
                TerminalKeyEncoder.arrow(direction, modifiers: [], applicationCursor: false),
                Data(bytes)
            )
        }
    }

    func testArrowKeysApplicationCursorMode() {
        let cases: [(ArrowDirection, [UInt8])] = [
            (.up, [0x1B, 0x4F, 0x41]),
            (.down, [0x1B, 0x4F, 0x42]),
            (.right, [0x1B, 0x4F, 0x43]),
            (.left, [0x1B, 0x4F, 0x44]),
        ]
        for (direction, bytes) in cases {
            XCTAssertEqual(
                TerminalKeyEncoder.arrow(direction, modifiers: [], applicationCursor: true),
                Data(bytes)
            )
        }
    }

    func testArrowKeysWithModifiers() {
        // Shift -> modifier code 2 (1 + 1)
        XCTAssertEqual(
            TerminalKeyEncoder.arrow(.up, modifiers: [.shift]),
            Data([0x1B, 0x5B, 0x31, 0x3B, 0x32, 0x41])  // ESC [ 1 ; 2 A
        )

        // Option/Alt -> modifier code 3 (1 + 2)
        XCTAssertEqual(
            TerminalKeyEncoder.arrow(.down, modifiers: [.option]),
            Data([0x1B, 0x5B, 0x31, 0x3B, 0x33, 0x42])  // ESC [ 1 ; 3 B
        )

        // Control -> modifier code 5 (1 + 4)
        XCTAssertEqual(
            TerminalKeyEncoder.arrow(.left, modifiers: [.control]),
            Data([0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x44])  // ESC [ 1 ; 5 D
        )
        XCTAssertEqual(
            TerminalKeyEncoder.arrow(.right, modifiers: [.control]),
            Data([0x1B, 0x5B, 0x31, 0x3B, 0x35, 0x43])  // ESC [ 1 ; 5 C
        )

        // Shift + Control -> modifier code 6 (1 + 1 + 4)
        XCTAssertEqual(
            TerminalKeyEncoder.arrow(.up, modifiers: [.shift, .control]),
            Data([0x1B, 0x5B, 0x31, 0x3B, 0x36, 0x41])  // ESC [ 1 ; 6 A
        )

        // Emacs word navigation helpers
        XCTAssertEqual(TerminalKeyEncoder.emacsWordBack(), Data([0x1B, 0x62]))  // ESC b
        XCTAssertEqual(TerminalKeyEncoder.emacsWordForward(), Data([0x1B, 0x66]))  // ESC f
    }

    func testCtrlCAndCtrlD() {
        XCTAssertEqual(TerminalKeyEncoder.ctrlC(), Data([0x03]))
        XCTAssertEqual(TerminalKeyEncoder.encode(.ctrlC), Data([0x03]))

        XCTAssertEqual(TerminalKeyEncoder.ctrlD(), Data([0x04]))
        XCTAssertEqual(TerminalKeyEncoder.encode(.ctrlD), Data([0x04]))
    }

    func testControlKeyEncoding() {
        let cases: [(Character, UInt8)] = [
            ("a", 0x01), ("c", 0x03), ("d", 0x04), ("z", 0x1A),
            ("A", 0x01), ("C", 0x03), ("D", 0x04), ("Z", 0x1A),
            ("@", 0x00), (" ", 0x00), ("[", 0x1B), ("\\", 0x1C),
            ("]", 0x1D), ("^", 0x1E), ("_", 0x1F), ("?", 0x7F),
        ]
        for (character, byte) in cases {
            XCTAssertEqual(TerminalKeyEncoder.control(character), Data([byte]))
        }

        // Non-ASCII
        XCTAssertNil(TerminalKeyEncoder.control("🚀"))
    }

    func testOptionMetaCombinations() {
        XCTAssertEqual(TerminalKeyEncoder.meta("a"), Data([0x1B, 0x61]))
        XCTAssertEqual(TerminalKeyEncoder.meta("x"), Data([0x1B, 0x78]))
        XCTAssertEqual(TerminalKeyEncoder.meta("1"), Data([0x1B, 0x31]))

        XCTAssertEqual(
            TerminalKeyEncoder.meta("git status"), Data([0x1B]) + Data("git status".utf8))
    }

    func testFunctionKeys() {
        let cases: [(Int, [UInt8])] = [
            (1, [0x1B, 0x4F, 0x50]),
            (2, [0x1B, 0x4F, 0x51]),
            (3, [0x1B, 0x4F, 0x52]),
            (4, [0x1B, 0x4F, 0x53]),
            (5, [0x1B, 0x5B, 0x31, 0x35, 0x7E]),
            (6, [0x1B, 0x5B, 0x31, 0x37, 0x7E]),
            (7, [0x1B, 0x5B, 0x31, 0x38, 0x7E]),
            (8, [0x1B, 0x5B, 0x31, 0x39, 0x7E]),
            (9, [0x1B, 0x5B, 0x32, 0x30, 0x7E]),
            (10, [0x1B, 0x5B, 0x32, 0x31, 0x7E]),
            (11, [0x1B, 0x5B, 0x32, 0x33, 0x7E]),
            (12, [0x1B, 0x5B, 0x32, 0x34, 0x7E]),
        ]
        for (number, bytes) in cases {
            XCTAssertEqual(TerminalKeyEncoder.functionKey(number), Data(bytes))
        }

        // Invalid function keys
        XCTAssertNil(TerminalKeyEncoder.functionKey(0))
        XCTAssertNil(TerminalKeyEncoder.functionKey(13))
    }

    func testBracketedPasteEncoding() {
        let text = "echo 'hello world'"

        // With bracketed paste enabled
        let bracketed = TerminalKeyEncoder.encodePaste(text, bracketed: true)
        let expectedStart = Data([0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E])  // ESC [ 200 ~
        let expectedEnd = Data([0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E])  // ESC [ 201 ~
        XCTAssertTrue(bracketed.starts(with: expectedStart))
        XCTAssertEqual(bracketed.suffix(expectedEnd.count), expectedEnd)
        XCTAssertEqual(bracketed, expectedStart + Data(text.utf8) + expectedEnd)

        // With bracketed paste disabled
        let unbracketed = TerminalKeyEncoder.encodePaste(text, bracketed: false)
        XCTAssertEqual(unbracketed, Data(text.utf8))
    }
}
