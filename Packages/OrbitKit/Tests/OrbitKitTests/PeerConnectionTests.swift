import Testing
import Foundation
import Network
@testable import OrbitKit

/// Waits for the first event matching `predicate`, or nil on timeout / stream end.
func waitForEvent(_ conn: PeerConnection, timeout: TimeInterval = 5,
                  where predicate: @escaping @Sendable (PeerConnection.Event) -> Bool) async -> PeerConnection.Event? {
    await withTaskGroup(of: PeerConnection.Event?.self) { group in
        group.addTask { for await e in conn.events where predicate(e) { return e }; return nil }
        group.addTask { try? await Task.sleep(for: .seconds(timeout)); return nil }
        let r = await group.next() ?? nil
        group.cancelAll()
        return r
    }
}

func isHello(_ e: PeerConnection.Event) -> Bool { if case .message(.hello) = e { return true }; return false }
func isReady(_ e: PeerConnection.Event) -> Bool { if case .ready = e { return true }; return false }
func isClosed(_ e: PeerConnection.Event) -> Bool { if case .closed = e { return true }; return false }

/// Returns an identity plus a cleanup object (kept so call sites can `defer { cleanup.delete() }`).
struct TestIdentityCleanup { let dir: URL; func delete() { try? FileManager.default.removeItem(at: dir) } }
func testIdentity() throws -> (Identity, TestIdentityCleanup) {
    let dir = FileManager.default.temporaryDirectory.appending(path: "orbit-test-\(UUID().uuidString)")
    // SecPKCS12Import occasionally reports "no identity" when suites import concurrently; a retry is enough.
    for _ in 0..<3 { if let id = try? FileIdentityStore(directory: dir).loadOrCreate() { return (id, TestIdentityCleanup(dir: dir)) } }
    return (try FileIdentityStore(directory: dir).loadOrCreate(), TestIdentityCleanup(dir: dir))
}

func helloMessage(_ name: String) -> Message { .hello(id: name, name: name, kind: .mac, v: 1, caps: []) }

@Suite(.serialized) struct PeerConnectionTests {
    /// Starts a loopback server with `serverAccept` and connects a client with `clientAccept`.
    func connect(server: Identity, client: Identity,
                 serverAccept: @escaping @Sendable (Data) -> Bool, clientAccept: @escaping @Sendable (Data) -> Bool,
                 pingInterval: TimeInterval = 5) async throws -> (client: PeerConnection, server: PeerConnection, advertiser: Advertiser) {
        let advertiser = try Advertiser(parameters: TLS.parameters(identity: server, accept: serverAccept), info: nil)
        let port = try await advertiser.start()
        let serverConn = Task { () -> PeerConnection? in
            for await c in advertiser.connections {
                let p = PeerConnection(connection: c, hello: helloMessage("server"), pingInterval: pingInterval)
                p.start(); return p
            }
            return nil
        }
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: TLS.parameters(identity: client, accept: clientAccept))
        let clientPeer = PeerConnection(connection: nw, hello: helloMessage("client"), pingInterval: pingInterval)
        clientPeer.start()
        let sp = await serverConn.value
        return (clientPeer, try #require(sp), advertiser)
    }

    @Test func pinnedMatchConnectsAndExchangesHello() async throws {
        let (a, sa) = try testIdentity(), (b, sb) = try testIdentity()
        defer { sa.delete(); sb.delete() }
        let (client, server, adv) = try await connect(server: a, client: b,
                                                      serverAccept: { $0 == b.fingerprint }, clientAccept: { $0 == a.fingerprint })
        defer { client.cancel(); server.cancel(); adv.stop() }
        let sh = await waitForEvent(server, where: isHello), ch = await waitForEvent(client, where: isHello)
        #expect(sh != nil && ch != nil)
        if case .message(.hello(let id, _, _, _, _))? = sh { #expect(id == "client") }
        if case .message(.hello(let id, _, _, _, _))? = ch { #expect(id == "server") }
    }

    @Test func clientRejectsWrongServerFingerprint() async throws {
        let (a, sa) = try testIdentity(), (b, sb) = try testIdentity()
        defer { sa.delete(); sb.delete() }
        let (client, server, adv) = try await connect(server: a, client: b,
                                                      serverAccept: { _ in true }, clientAccept: { $0 == Data(repeating: 0, count: 32) })
        defer { client.cancel(); server.cancel(); adv.stop() }
        let closed = await waitForEvent(client, timeout: 3, where: isClosed)
        #expect(closed != nil) // TLS rejection surfaces as a close (or, for Bonjour endpoints, the connect timeout)
        #expect(await waitForEvent(server, timeout: 2, where: isHello) == nil)
    }

    @Test func serverRejectsUnpinnedClient() async throws {
        let (a, sa) = try testIdentity(), (b, sb) = try testIdentity()
        defer { sa.delete(); sb.delete() }
        let (client, server, adv) = try await connect(server: a, client: b,
                                                      serverAccept: { _ in false }, clientAccept: { _ in true })
        defer { client.cancel(); server.cancel(); adv.stop() }
        #expect(await waitForEvent(server, where: isReady) == nil)
        #expect(await waitForEvent(client, where: isHello) == nil)
    }

    @Test func silentPeerIsDroppedByPingTimeout() async throws {
        let (a, sa) = try testIdentity(), (b, sb) = try testIdentity()
        defer { sa.delete(); sb.delete() }
        let advertiser = try Advertiser(parameters: TLS.parameters(identity: a, accept: { _ in true }), info: nil)
        let port = try await advertiser.start()
        defer { advertiser.stop() }
        // Raw server-side connection that completes TLS but never reads or writes a frame.
        let silent = Task { () -> NWConnection? in
            for await c in advertiser.connections { c.start(queue: .global()); return c }
            return nil
        }
        let nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: TLS.parameters(identity: b, accept: { _ in true }))
        let client = PeerConnection(connection: nw, hello: helloMessage("client"), pingInterval: 0.1)
        client.start()
        let started = Date()
        let closed = await waitForEvent(client, timeout: 5, where: isClosed)
        if case .closed(let reason)? = closed { #expect(reason == "ping timeout") } else { Issue.record("no close event") }
        #expect(Date().timeIntervalSince(started) < 2) // 3 × 0.1 s plus handshake
        await silent.value?.cancel()
    }
}
