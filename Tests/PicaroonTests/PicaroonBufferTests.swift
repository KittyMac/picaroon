import XCTest
import Hitch
import Flynn

import Picaroon

// Echoes the request body length so tests can confirm a large body was received intact.
private func bufferHandler(connection: Connection,
                           config: ServerConfig,
                           httpRequest: HttpRequest) -> HttpResponse? {
    let n = httpRequest.content?.count ?? 0
    return HttpResponse(text: "len=\(n)")
}

final class picaroonBufferTests: XCTestCase {

    func testConfigDefaultsAndClamping() {
        XCTAssertEqual(ServerConfig(address: "127.0.0.1", port: 8080).initialRequestBufferInBytes, 1024 * 16)
        // never larger than the maximum
        let c = ServerConfig(address: "127.0.0.1", port: 8080, maxRequestInBytes: 4096, initialRequestBufferInBytes: 1024 * 1024)
        XCTAssertEqual(c.initialRequestBufferInBytes, 4096)
        // never absurdly small
        let c2 = ServerConfig(address: "127.0.0.1", port: 8080, initialRequestBufferInBytes: 0)
        XCTAssertEqual(c2.initialRequestBufferInBytes, 1024)
    }

    func testConfigDecodesWithoutField() throws {
        let json = #"{"address":"127.0.0.1","port":8080,"basePath":"","clientTimeout":5,"serverTimeout":30,"maxRequestInBytes":1048576,"connectionMaxBackoff":0.5,"sessionPer":0,"sessionActivityTimeout":3600,"maximumSessions":10,"debug":false}"#
        let config = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8))
        XCTAssertEqual(config.initialRequestBufferInBytes, 1024 * 16)
    }

    private func startServer(maxRequestInBytes: Int, initial: Int) -> (Server<PicaroonTesting.WebUserSession>, Int) {
        let port = Int.random(in: 20000..<60000)
        let config = ServerConfig(address: "127.0.0.1", port: port,
                                  maxRequestInBytes: maxRequestInBytes,
                                  initialRequestBufferInBytes: initial)
        let server = Server<PicaroonTesting.WebUserSession>(config: config, staticStorageHandler: bufferHandler)
        server.listen()
        Flynn.usleep(250_000)
        return (server, port)
    }

    private func post(port: Int, body: String, timeout: TimeInterval = 10) -> String {
        guard let socket = Socket(blocking: true) else { return "" }
        defer { socket.close() }
        socket.connectTo(address: "127.0.0.1", port: port)
        socket.setReadTimeout(milliseconds: 100)
        let req = "POST / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        socket.send(hitch: Hitch(string: req))
        let start = Date()
        var data = Data(); var buf = [UInt8](repeating: 0, count: 65536)
        while abs(start.timeIntervalSinceNow) < timeout {
            let n = buf.withUnsafeMutableBufferPointer { socket.recv(bytes: $0.baseAddress, count: $0.count) }
            if n < 0 { break }
            if n > 0 { data.append(contentsOf: buf[0..<n]) }
        }
        return String(decoding: data, as: UTF8.self)
    }

    // A body far larger than the initial buffer must still be received intact (exercises several grows).
    func testBufferGrowsForLargeBody() {
        let (server, port) = startServer(maxRequestInBytes: 1024 * 1024, initial: 1024) // 1KB initial, 1MB max
        defer { server.stop() }
        let size = 500 * 1024 // 500KB, ~9 doublings from 1KB
        let resp = post(port: port, body: String(repeating: "x", count: size))
        XCTAssertTrue(resp.hasPrefix("HTTP/1.1 200"), String(resp.prefix(80)))
        XCTAssertTrue(resp.contains("len=\(size)"), "expected len=\(size); got: \(resp.suffix(40))")
    }

    // A body over the maximum must be rejected with 413, not accepted by growing past the cap.
    func testBufferRejectsOverMax() {
        let (server, port) = startServer(maxRequestInBytes: 64 * 1024, initial: 1024) // 64KB max
        defer { server.stop() }
        let resp = post(port: port, body: String(repeating: "y", count: 200 * 1024)) // 200KB > 64KB
        XCTAssertTrue(resp.hasPrefix("HTTP/1.1 413"), String(resp.prefix(80)))
    }

    // Small requests on a tiny initial buffer still work (no grow needed).
    func testSmallBodyNoGrow() {
        let (server, port) = startServer(maxRequestInBytes: 1024 * 1024, initial: 1024)
        defer { server.stop() }
        let resp = post(port: port, body: "hello")
        XCTAssertTrue(resp.hasPrefix("HTTP/1.1 200"), String(resp.prefix(80)))
        XCTAssertTrue(resp.contains("len=5"), String(resp.suffix(30)))
    }
}
