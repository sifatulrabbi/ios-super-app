import Foundation
import Testing

/// The test page server itself. The closed-port UI test stops a server and starts another on its port, so `stop()` must
/// return only once the port is free.
struct LocalPageServerTests {
    @Test func aStoppedServersPortCanBeUsedAgainAtOnce() throws {
        for _ in 0..<5 {
            let first = try LocalPageServer()
            let port = first.port
            first.stop()
            let second = try LocalPageServer(port: port)
            #expect(second.port == port)
            second.stop()
        }
    }

    @Test func stoppingTwiceIsSafe() throws {
        let server = try LocalPageServer()
        server.stop()
        server.stop()
    }
}
