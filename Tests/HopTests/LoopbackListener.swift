import Darwin
import Foundation
import Testing

/// What a test's server listens with: one port, on both 127.0.0.1 and ::1.
/// `localhost` is either, and WebKit asks ::1 first. A server on 127.0.0.1
/// alone can share its port with another program on ::1 (the Android emulator
/// takes a few), and then that one gets what a test sends to `localhost`.
nonisolated final class LoopbackListener: @unchecked Sendable {
    let port: UInt16
    private let sockets: [Int32]
    private var sources: [DispatchSourceRead] = []

    /// On `port` if it's free, or any other that is.
    init(port wanted: UInt16 = 0) throws {
        var wanted = wanted
        for _ in 0..<50 {
            do {
                let (four, port) = try Self.listen(on: AF_INET, port: wanted)
                wanted = 0
                do {
                    let (six, _) = try Self.listen(on: AF_INET6, port: port)
                    (self.port, sockets) = (port, [four, six])
                    return
                } catch let error as POSIXError where [.EADDRNOTAVAIL, .EAFNOSUPPORT].contains(error.code) {
                    // No IPv6 on this Mac, so `localhost` is 127.0.0.1 alone.
                    (self.port, sockets) = (port, [four])
                    return
                } catch {
                    Darwin.close(four)
                    throw error
                }
            } catch let error as POSIXError where error.code == .EADDRINUSE {
                wanted = 0
            }
        }
        throw POSIXError(.EADDRINUSE)
    }

    deinit { stop() }

    /// Hands each connection to `serve`, which closes it.
    func start(on queue: DispatchQueue, serve: @escaping @Sendable (Int32) -> Void) {
        sources = sockets.map { socket in
            let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
            source.setEventHandler {
                while true {
                    let client = Darwin.accept(socket, nil, nil)
                    if client < 0 { break }
                    _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL, 0) & ~O_NONBLOCK)
                    var one: Int32 = 1
                    _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    queue.async { serve(client) }
                }
            }
            source.setCancelHandler { Darwin.close(socket) }
            source.resume()
            return source
        }
    }

    func stop() {
        sources.forEach { $0.cancel() }
        sources = []
    }

    /// A port that nothing answers on, at either address. Not a fixed low one,
    /// such as 1: WebKit blocks those, in a way that depends on the macOS.
    static func closedPort() throws -> UInt16 {
        let listener = try LoopbackListener()
        listener.sockets.forEach { Darwin.close($0) }
        return listener.port
    }

    /// A socket listening on this Mac's own address in `family`, and its port.
    static func listen(on family: Int32, port: UInt16) throws -> (socket: Int32, port: UInt16) {
        let socket = Darwin.socket(family, SOCK_STREAM, 0)
        guard socket >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var one: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL, 0) | O_NONBLOCK)

        var address = sockaddr_storage()
        var length: socklen_t
        if family == AF_INET6 {
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            withUnsafeMutableBytes(of: &address) {
                $0.bindMemory(to: sockaddr_in6.self)[0] = sockaddr_in6(
                    sin6_len: UInt8(length), sin6_family: sa_family_t(family), sin6_port: port.bigEndian,
                    sin6_flowinfo: 0, sin6_addr: in6addr_loopback, sin6_scope_id: 0)
            }
        } else {
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutableBytes(of: &address) {
                $0.bindMemory(to: sockaddr_in.self)[0] = sockaddr_in(
                    sin_len: UInt8(length), sin_family: sa_family_t(family), sin_port: port.bigEndian,
                    sin_addr: in_addr(s_addr: INADDR_LOOPBACK.bigEndian), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
            }
        }
        let failed = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, length) != 0 || Darwin.listen(socket, 16) != 0
                    || getsockname(socket, $0, &length) != 0
            }
        }
        if failed {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(socket)
            throw error
        }
        // The port is in the same place in both kinds of address.
        let bound = withUnsafeBytes(of: &address) { $0.load(as: sockaddr_in.self).sin_port }
        return (socket, UInt16(bigEndian: bound))
    }
}

extension AllTests {
    @Suite struct LoopbackListenerTests {
        @Test func aServerAnswersOnBothOfLocalhostsAddresses() async throws {
            let server = try LinkTestServer(pages: ["/": "here"])
            defer { server.stop() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            for host in ["127.0.0.1", "[::1]", "localhost"] {
                let url = try #require(URL(string: "http://\(host):\(server.port)/"))
                let (body, _) = try await session.data(from: url)
                #expect(String(decoding: body, as: UTF8.self) == "here", "\(host)")
            }
            #expect(server.hits("/") == 3)
        }

        @Test func aPortAnotherProgramHasOnOneAddressIsLeftToIt() throws {
            for family in [AF_INET, AF_INET6] {
                let (other, taken) = try LoopbackListener.listen(on: family, port: 0)
                defer { Darwin.close(other) }
                let listener = try LoopbackListener(port: taken)
                defer { listener.stop() }
                #expect(listener.port != taken)
            }
        }
    }
}
