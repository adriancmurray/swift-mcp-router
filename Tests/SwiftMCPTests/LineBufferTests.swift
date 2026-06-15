import XCTest
@testable import SwiftMCP

/// Covers the bounded-buffer hardening in `LineBuffer`: normal incremental
/// line splitting must keep working, and an unterminated line past the cap must
/// be discarded (bounded memory) while the stream resyncs on the next newline.
final class LineBufferTests: XCTestCase {

    func testSplitsLinesAndStripsCR() {
        let buf = LineBuffer()
        XCTAssertEqual(buf.append(Data("a\r\nb\n".utf8)), ["a", "b"])
        XCTAssertNil(buf.flush())
    }

    func testBuffersPartialLineAcrossChunks() {
        let buf = LineBuffer()
        XCTAssertEqual(buf.append(Data("hel".utf8)), [])
        XCTAssertEqual(buf.append(Data("lo\nwor".utf8)), ["hello"])
        XCTAssertEqual(buf.flush(), "wor")
    }

    func testOversizedUnterminatedLineIsDroppedThenResyncs() {
        let cap = 1024
        let buf = LineBuffer(maxBytes: cap, label: "test")
        // No newline, well past the cap -> discarded, no lines emitted.
        let huge = Data(repeating: 0x41 /* 'A' */, count: cap * 4)
        XCTAssertEqual(buf.append(huge), [])
        XCTAssertNil(buf.flush(), "runaway partial line must not be retained")
        // Stream resyncs: a clean line after the drop is delivered normally.
        XCTAssertEqual(buf.append(Data("recovered\n".utf8)), ["recovered"])
    }

    func testLineUnderCapIsKept() {
        let buf = LineBuffer(maxBytes: 1024, label: "test")
        let ok = String(repeating: "x", count: 1000)
        XCTAssertEqual(buf.append(Data((ok + "\n").utf8)), [ok])
    }
}
