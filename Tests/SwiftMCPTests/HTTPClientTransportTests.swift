import XCTest
@testable import SwiftMCP

/// Covers the pure reply-parsing in `HTTPClientTransport` — the part that turns
/// an HTTP body (single JSON or `text/event-stream`) into the line-delimited
/// JSON-RPC messages `MCPClient` reads. No network: this is the runnable check
/// that the Streamable HTTP framing is decoded correctly.
final class HTTPClientTransportTests: XCTestCase {

    func testSingleJSONBodyCollapsesToOneLine() {
        let body = """
        {
          "jsonrpc": "2.0",
          "id": 1,
          "result": { "ok": true }
        }
        """
        let out = HTTPClientTransport.decodeMessages(data: Data(body.utf8), contentType: "application/json")
        XCTAssertEqual(out.count, 1)
        XCTAssertFalse(out[0].contains("\n"))                 // single line for the reader
        XCTAssertTrue(out[0].contains("\"id\""))
    }

    func testSSESingleEvent() {
        let body = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n"
        let out = HTTPClientTransport.parseSSE(body)
        XCTAssertEqual(out, ["{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}"])
    }

    func testSSEMultipleEventsAndComments() {
        let body = """
        : keep-alive comment
        data: {"id":1}

        data: {"id":2}

        """
        let out = HTTPClientTransport.parseSSE(body)
        XCTAssertEqual(out, ["{\"id\":1}", "{\"id\":2}"])
    }

    func testSSEMultilineDataJoins() {
        // Two data: lines in one event join with a newline, then collapse to one
        // line for the JSON-RPC reader.
        let body = "data: {\"a\":1,\ndata: \"b\":2}\n\n"
        let out = HTTPClientTransport.parseSSE(body)
        XCTAssertEqual(out.count, 1)
        XCTAssertFalse(out[0].contains("\n"))
        XCTAssertTrue(out[0].contains("\"a\":1") && out[0].contains("\"b\":2"))
    }

    func testEmptyBodyYieldsNothing() {
        XCTAssertEqual(HTTPClientTransport.decodeMessages(data: Data(), contentType: "application/json"), [])
        XCTAssertEqual(HTTPClientTransport.parseSSE(""), [])
    }

    func testContentTypeWithCharsetStillTreatedAsSSE() {
        let body = "data: {\"id\":9}\n\n"
        let out = HTTPClientTransport.decodeMessages(data: Data(body.utf8), contentType: "text/event-stream; charset=utf-8")
        XCTAssertEqual(out, ["{\"id\":9}"])
    }
}
