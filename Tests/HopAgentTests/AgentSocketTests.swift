import Darwin
import Foundation
import Testing
@testable import HopAgent

@Suite("AgentSocket Transport")
nonisolated struct AgentSocketTests {
    private func makeShortTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/ha-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(dir.path, 0o700)
        return dir
    }

    @Test func roundTripAndPermissionsAndPeerUID() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("test.sock")

        let server = AgentSocketServer(socketURL: sockURL) { request, peer in
            .success(id: request.id, result: .object([
                "echo": .string(request.method),
                "uid": .int(Int(peer.uid)),
                "hasPID": .bool(peer.pid != nil),
            ]))
        }
        try server.start()
        defer { server.stop() }

        // Verify 0700 directory and 0600 socket permissions.
        var dirStat = stat()
        #expect(lstat(dir.path, &dirStat) == 0)
        #expect((dirStat.st_mode & 0o777) == 0o700)

        var sockStat = stat()
        #expect(lstat(sockURL.path, &sockStat) == 0)
        #expect((sockStat.st_mode & S_IFMT) == S_IFSOCK)
        #expect((sockStat.st_mode & 0o777) == 0o600)

        let client = AgentSocketClient(socketURL: sockURL)
        let response = try await client.sendAsync(AgentRequest(id: "r1", method: "hello"))
        #expect(response.ok)
        #expect(response.id == "r1")
        #expect(response.result?["echo"]?.stringValue == "hello")
        #expect(response.result?["uid"]?.intValue == Int(getuid()))
        #expect(response.result?["hasPID"]?.boolValue == true)
    }

    @Test func refusesToOverwriteRegularFileOrActiveSocket() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Regular file must never be unlinked by server.start().
        let regular = dir.appendingPathComponent("not-a-sock.sock")
        try Data("important".utf8).write(to: regular)
        let badServer = AgentSocketServer(socketURL: regular) { req, _ in .success(id: req.id, result: .null) }
        #expect(throws: AgentError.self) {
            try badServer.start()
        }
        #expect(FileManager.default.fileExists(atPath: regular.path))

        // Active socket must not be hijacked by a second server.
        let sock = dir.appendingPathComponent("live.sock")
        let first = AgentSocketServer(socketURL: sock) { req, _ in .success(id: req.id, result: .string("first")) }
        try first.start()
        defer { first.stop() }

        let second = AgentSocketServer(socketURL: sock) { req, _ in .success(id: req.id, result: .string("second")) }
        #expect(throws: AgentError.self) {
            try second.start()
        }
    }

    @Test func cleansUpStaleDeadSocket() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("stale.sock")

        // Create a real bound Unix socket, then close its fd without unlinking to simulate a crashed daemon.
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sock.path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let len = socklen_t((MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path) ?? 2) + bytes.count + 1)
        addr.sun_len = UInt8(len)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        #expect(rc == 0)
        Darwin.close(fd)

        #expect(!AgentSocketProbe.isListening(at: sock))

        // Starting a fresh server on the stale socket path must succeed.
        let server = AgentSocketServer(socketURL: sock) { req, _ in .success(id: req.id, result: .string("recovered")) }
        try server.start()
        defer { server.stop() }

        let resp = try await AgentSocketClient(socketURL: sock).sendAsync(AgentRequest(method: "ping"))
        #expect(resp.ok)
        #expect(resp.result?.stringValue == "recovered")
    }

    @Test func rejectsOversizedFrame() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("cap.sock")

        let server = AgentSocketServer(socketURL: sock, maxFrameBytes: 512) { req, _ in
            .success(id: req.id, result: .null)
        }
        try server.start()
        defer { server.stop() }

        let huge = AgentRequest(method: "eval", params: ["expression": .string(String(repeating: "x", count: 2048))])
        let resp = try await AgentSocketClient(socketURL: sock).sendAsync(huge)
        #expect(!resp.ok)
        #expect(resp.error?.code == "invalid_params")
    }

    @Test func aBigReplyArrivesWhole() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("big.sock")
        // Just under the 16 MB limit. Searched from its start again for each
        // piece, it took longer to read than the server waits to send it.
        let text = String(repeating: "x", count: 15 * 1024 * 1024)
        let server = AgentSocketServer(socketURL: sock) { req, _ in .success(id: req.id, result: .string(text)) }
        try server.start()
        defer { server.stop() }

        let resp = try await AgentSocketClient(socketURL: sock).sendAsync(AgentRequest(method: "eval"), timeout: 60)
        #expect(resp.result?.stringValue?.utf8.count == text.utf8.count)
    }

    @Test func refusesLooseExistingDirectoryWithoutChmoddingIt() throws {
        let dir = URL(fileURLWithPath: "/tmp/ha-loose-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = chmod(dir.path, 0o755)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(throws: AgentError.self) {
            try AgentPaths.ensureSecureDirectory(dir)
        }
        // Directory permissions must remain untouched (0755, NOT silently chmodded to 0700).
        var st = stat()
        #expect(lstat(dir.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o755)
    }

    @Test func serverEnforcesRequestTimeout() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("timeout.sock")

        let server = AgentSocketServer(socketURL: sock, requestTimeoutSeconds: 0.25) { req, _ in
            try? await Task.sleep(for: .seconds(5))
            return .success(id: req.id, result: .string("late"))
        }
        try server.start()
        defer { server.stop() }

        let resp = try await AgentSocketClient(socketURL: sock).sendAsync(AgentRequest(method: "hang"), timeout: 5.0)
        #expect(!resp.ok)
        #expect(resp.error?.code == "timeout")
    }

    @Test func cancellingARequestStopsItOnTheServer() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("cancel.sock")
        let (events, heard) = AsyncStream.makeStream(of: String.self)
        let server = AgentSocketServer(socketURL: sock) { req, _ in
            heard.yield("started")
            do { try await Task.sleep(for: .seconds(20)) } catch { heard.yield("stopped") }
            heard.finish()
            return .success(id: req.id, result: .null)
        }
        try server.start()
        defer { server.stop() }

        let cancellation = AgentCancellation()
        let reply = Task.detached { try AgentSocketClient(socketURL: sock).send(AgentRequest(method: "wait"), timeout: 20, cancellation: cancellation) }
        let limit = Task { try await Task.sleep(for: .seconds(30)); heard.finish() }
        defer { limit.cancel() }
        var seen: [String] = []
        for await event in events {
            seen.append(event)
            if event == "started" { cancellation.cancel() }
        }
        #expect(seen == ["started", "stopped"])
        await #expect(throws: AgentError.self) { try await reply.value }
        // Cancelled before it's sent, it never is.
        #expect(throws: AgentError.self) {
            try AgentSocketClient(socketURL: sock).send(AgentRequest(method: "late"), timeout: 5, cancellation: cancellation)
        }
    }

    @Test func concurrentServerStartsNeverClobberWinner() async throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sock = dir.appendingPathComponent("race.sock")

        let servers = (0..<4).map { idx in
            AgentSocketServer(socketURL: sock) { req, _ in .success(id: req.id, result: .int(idx)) }
        }
        let started: [AgentSocketServer] = await withTaskGroup(of: AgentSocketServer?.self) { group in
            for srv in servers {
                group.addTask {
                    (try? srv.start()) != nil ? srv : nil
                }
            }
            var winners: [AgentSocketServer] = []
            for await w in group {
                if let w { winners.append(w) }
            }
            return winners
        }
        defer { servers.forEach { $0.stop() } }

        #expect(started.count == 1)
        let resp = try await AgentSocketClient(socketURL: sock).sendAsync(AgentRequest(method: "who"))
        #expect(resp.ok)
    }
}
