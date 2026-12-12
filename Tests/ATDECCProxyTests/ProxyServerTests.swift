//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an 'AS IS' BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#if os(Linux)

import ATDECC
@testable import ATDECCProxy
import Glibc
import IEEE802
import IORing
import IORingUtils
import Logging
import SocketAddress
import FlyingFox
import FlyingSocks
import Foundation
import Synchronization
import struct SystemPackage.Errno
import XCTest

private let timeout = Duration.seconds(5)

/// An APC over loopback TCP, speaking either CONNECT or WebSocket as the Noodles controller does.
private final class TestApc {
  let socket: IORingUtils.Socket
  private var buffer = [UInt8]()
  private var appdus = AppduStreamDecoder()
  private var decoded = [Appdu]()
  private var messages = [TestWebSocketMessage]()

  init(port: UInt16, host: String = "127.0.0.1", receiveBufferSize: CInt? = nil) async throws {
    socket = try IORingUtils.Socket(ring: .shared, domain: sa_family_t(AF_INET), type: SOCK_STREAM, protocol: 0)
    if let receiveBufferSize {
      try socket.setIntegerOption(option: SO_RCVBUF, to: receiveBufferSize)
    }
    try await socket.connect(to: sockaddr_in(family: sa_family_t(AF_INET), presentationAddress: "\(host):\(port)"))
  }

  func send(_ bytes: [UInt8]) async throws {
    _ = try await socket.write(bytes, count: bytes.count, awaitingAllWritten: true)
  }

  func sendMessage(_ appdu: Appdu) async throws {
    try await send(testWebSocketFrame(opcode: 0x2, appdu.serialized()))
  }

  /// Whether `open(port:)` upgraded to WebSocket rather than sending CONNECT.
  private(set) var isWebSocket = false

  /// Opens the APP session with CONNECT if the server serves it (the HTTPTunnel trait),
  /// otherwise with a WebSocket upgrade; the response head.
  @discardableResult
  func open(port: UInt16) async throws -> String {
    #if HTTPTunnel
    try await send(testConnectRequest(port: port))
    return try await readHead()
    #else
    return try await openWebSocket(port: port)
    #endif
  }

  /// Upgrades to WebSocket, whatever the trait; the response head.
  func openWebSocket(port: UInt16) async throws -> String {
    isWebSocket = true
    var upgrade = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    upgrade += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    try await send(Array(upgrade.utf8))
    return try await readHead()
  }

  /// An APPDU sent on the session `open(port:)` opened.
  func sendAppdu(_ appdu: Appdu) async throws {
    if isWebSocket {
      try await sendMessage(appdu)
    } else {
      try await send(appdu.serialized())
    }
  }

  /// The next APPDU of the session `open(port:)` opened.
  func nextAppdu() async throws -> Appdu {
    isWebSocket ? try await readMessageAppdu() : try await readAppdu()
  }

  private func fill() async throws {
    let bytes = try await socket.receive(count: 4096, timeout: timeout)
    guard !bytes.isEmpty else { throw POSIXError(.ECONNRESET) }
    buffer += bytes
  }

  /// The response head, as text.
  func readHead() async throws -> String {
    while testEndOfHead(in: buffer) == nil {
      try await fill()
    }
    let end = testEndOfHead(in: buffer)!
    defer { buffer.removeFirst(end) }
    return String(decoding: buffer[..<end], as: UTF8.self)
  }

  /// The next APPDU of a CONNECT stream; several may arrive in one read.
  func readAppdu() async throws -> Appdu {
    decoded += try appdus.decode(buffer)
    buffer = []
    while decoded.isEmpty {
      try await fill()
      decoded += try appdus.decode(buffer)
      buffer = []
    }
    return decoded.removeFirst()
  }

  /// The next WebSocket message; each binary one must be exactly one APPDU.
  func readMessage() async throws -> TestWebSocketMessage {
    while messages.isEmpty {
      messages = testWebSocketMessages(&buffer)
      if messages.isEmpty { try await fill() }
    }
    return messages.removeFirst()
  }

  func readMessageAppdu() async throws -> Appdu {
    guard case let .binary(payload) = try await readMessage() else { throw POSIXError(.EPROTO) }
    return try Appdu(bytes: payload)
  }

  /// The WebSocket close status the server sends, skipping messages before it.
  func readCloseCode() async throws -> UInt16? {
    while true {
      if case let .close(code) = try await readMessage() { return code }
    }
  }

  /// Reads until the server closes the connection.
  func readToEnd() async throws -> [UInt8] {
    var all = buffer
    while true {
      let bytes = try await socket.receive(count: 4096, timeout: timeout)
      guard !bytes.isEmpty else { return all }
      all += bytes
    }
  }
}

final class ProxyServerTests: XCTestCase {
  private var network: VirtualNetwork!
  private var entityPort: VirtualPort!
  private var server: AtdeccProxyServer<VirtualPort>!
  private var serverTask: Task<(), any Error>!
  /// The TCP port the server listens on, at 127.0.0.1.
  private var port: UInt16 = 0
  /// The ports the server's factory made, one per connection.
  private let connectionPorts = PortList()

  override func setUp() async throws {
    network = VirtualNetwork()
    entityPort = network.makePort(macAddress: entityMacAddress)
    try await startServer(maximumConnections: 8)
  }

  override func tearDown() async throws {
    serverTask.cancel()
    _ = await serverTask.result
  }

  private func makeHandler(maximumConnections: Int = 8) -> AtdeccProxyHandler<VirtualPort> {
    let configuration = AtdeccProxyConfiguration(maximumConnections: maximumConnections)
    let network = network!
    return AtdeccProxyHandler(configuration: configuration, linkMacAddress: linkMacAddress, logger: Logger(label: "test")) {
      [connectionPorts] in
      let port = network.makePort(macAddress: linkMacAddress)
      connectionPorts.ports.withLock { $0.append(port) }
      return port
    }
  }

  private func startServer(maximumConnections: Int, transports: Set<AppTransport> = [.connect, .webSocket]) async throws {
    let handler = makeHandler(maximumConnections: maximumConnections)
    server = AtdeccProxyServer(port: 0, transports: transports, handler: handler, logger: Logger(label: "test"))
    serverTask = Task { [server] in try await server!.run() }
    try await server.waitUntilListening()
    guard let port = await server.listeningPort() else { throw POSIXError(.EADDRNOTAVAIL) }
    self.port = port
  }

  /// A frame the entity sends, as on the LAN.
  private func entitySends(_ avtpdu: [UInt8], to destination: EUI48 = AvdeccMulticastMacAddress) async throws {
    try await entityPort.send(IEEE802Packet(
      destMacAddress: destination,
      tci: nil,
      sourceMacAddress: entityMacAddress,
      etherType: AvtpEtherType,
      payload: avtpdu
    ))
  }

  /// The next frame the entity receives.
  private func entityReceives() async throws -> IEEE802Packet {
    let (stream, continuation) = AsyncStream<IEEE802Packet>.makeStream()
    let task = Task { [entityPort] in
      try await entityPort!.receive { packet in continuation.yield(packet) }
    }
    defer { task.cancel() }
    let timer = Task {
      try await Task.sleep(for: timeout)
      continuation.finish()
    }
    defer { timer.cancel() }
    for await packet in stream {
      return packet
    }
    throw POSIXError(.ETIMEDOUT)
  }

  #if HTTPTunnel
  func testAConnectApcIsServedAsInAnnexC() async throws {
    let apc = try await TestApc(port: port)
    try await apc.send(testConnectRequest(port: port))
    let head = try await apc.readHead()
    // the minimum of Clause C.5.2.2.6; FlyingFox may add a Date field, but no length
    XCTAssertTrue(head.hasPrefix("HTTP/1.1 200 OK\r\n"), head)
    XCTAssertFalse(head.contains("Content-Length") || head.contains("Transfer-Encoding"), head)

    let linkUp = try await apc.readAppdu()
    XCTAssertEqual(linkUp.messageType, .linkUp)
    XCTAssertEqual(macBytes(linkUp.address), macBytes(linkMacAddress))

    try await apc.send(Appdu.entityIDRequest(apcMacAddress: apcMacAddress, entityID: UniqueIdentifier()).serialized())
    let response = try await apc.readAppdu()
    XCTAssertEqual(response.messageType, .entityIDResponse)
    XCTAssertEqual(macBytes(response.address), macBytes(apcMacAddress))
    XCTAssertEqual(response.entityID!.rawValue >> 16, UInt64(eui48: linkMacAddress))

    try await entitySends(makeAvtpdu(padding: 2))
    let fromAps = try await apc.readAppdu()
    XCTAssertEqual(fromAps.messageType, .atdeccFromAps)
    XCTAssertEqual(macBytes(fromAps.address), macBytes(entityMacAddress))
    XCTAssertEqual(fromAps.payload, makeAvtpdu())

    let command = makeAvtpdu(subtype: AvtpSubtype.aecp.rawValue, controlDataLength: 20)
    try await apc.send(Appdu.atdeccFromApc(destinationMacAddress: entityMacAddress, avtpdu: command).serialized())
    let frame = try await entityReceives()
    XCTAssertEqual(macBytes(frame.destMacAddress), macBytes(entityMacAddress))
    XCTAssertEqual(macBytes(frame.sourceMacAddress), macBytes(linkMacAddress))
    XCTAssertEqual(frame.payload, command)
  }

  func testAppdusSentWithTheRequestAreNotLost() async throws {
    let apc = try await TestApc(port: port)
    let request = Appdu.entityIDRequest(apcMacAddress: apcMacAddress, entityID: UniqueIdentifier(0x42))
    try await apc.send(testConnectRequest(port: port) + request.serialized())
    _ = try await apc.readHead()
    let awaited1 = try await apc.readAppdu().messageType
    XCTAssertEqual(awaited1, .linkUp)
    let response = try await apc.readAppdu()
    XCTAssertEqual(response.entityID, UniqueIdentifier(0x42))
  }

  func testAnApcPduOutsideTableC7ClosesTheConnection() async throws {
    let apc = try await TestApc(port: port)
    try await apc.send(testConnectRequest(port: port))
    _ = try await apc.readHead()
    _ = try await apc.readAppdu()
    try await apc.send(Appdu.atdeccFromApc(destinationMacAddress: entityMacAddress, avtpdu: makeAvtpdu(subtype: 0x02)).serialized())
    let awaited2 = try await apc.readToEnd()
    XCTAssertEqual(awaited2, [])
  }
  #else
  func testConnectIsRefusedWithoutTheTrait() async throws {
    let apc = try await TestApc(port: port)
    try await apc.send(testConnectRequest(port: port))
    let head = try await apc.readHead()
    XCTAssertTrue(head.hasPrefix("HTTP/1.1 501 Not Implemented\r\n"), head)
    XCTAssertTrue(head.contains("Allow: GET\r\n"), head)
  }
  #endif

  /// The exchange of the Noodles controller: GET /ws from its origin, no subprotocol, one APPDU
  /// per binary message, ENTITY_ID_REQUEST first.
  func testTheNoodlesWebSocketExchangeWorks() async throws {
    try await noodlesExchange(port: port, origin: "https://noodlescontroller.com")
  }

  /// The Noodles exchange with the server on `port`, from a page at `origin`.
  private func noodlesExchange(port: UInt16, origin: String) async throws {
    let apc = try await TestApc(port: port)
    var upgrade = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    upgrade += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
    upgrade += "Origin: \(origin)\r\n\r\n"
    try await apc.send(Array(upgrade.utf8))
    let head = try await apc.readHead()
    XCTAssertTrue(head.hasPrefix("HTTP/1.1 101 Switching Protocols\r\n"), head)
    XCTAssertTrue(head.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"))

    let awaited3 = try await apc.readMessageAppdu().messageType
    XCTAssertEqual(awaited3, .linkUp)
    try await apc.sendMessage(.entityIDRequest(apcMacAddress: apcMacAddress, entityID: UniqueIdentifier(0x0211_22FF_FE33_4455)))
    let response = try await apc.readMessageAppdu()
    XCTAssertEqual(response.entityID, UniqueIdentifier(0x0211_22FF_FE33_4455))

    try await entitySends(makeAvtpdu(subtype: AvtpSubtype.acmp.rawValue, controlDataLength: 44))
    let fromAps = try await apc.readMessageAppdu()
    XCTAssertEqual(fromAps.messageType, .atdeccFromAps)
    XCTAssertEqual(fromAps.payload.first, AvtpSubtype.acmp.rawValue)

    let command = makeAvtpdu(subtype: AvtpSubtype.aecp.rawValue, controlDataLength: 20)
    try await apc.sendMessage(.atdeccFromApc(destinationMacAddress: entityMacAddress, avtpdu: command))
    let awaited4 = try await entityReceives().payload
    XCTAssertEqual(awaited4, command)

    try await apc.send(testWebSocketFrame(opcode: 0x9, [5]))
    let awaited5 = try await apc.readMessage()
    XCTAssertEqual(awaited5, .pong([5]))
    try await apc.send(testWebSocketFrame(opcode: 0x8, [0x03, 0xE8]))
    let awaited6 = try await apc.readMessage()
    XCTAssertEqual(awaited6, .close(1000))
    // one close frame in answer, then the end of the connection
    let rest = try await apc.readToEnd()
    XCTAssertEqual(rest, [])
  }

  /// The handler mounted on an HTTP server that serves other routes, as a device's web server
  /// does: the Noodles exchange on /ws, from the server's own origin and from Noodles', while
  /// other requests are left to the other routes, and a foreign origin is still refused.
  func testTheHandlerMountedOnASharedServerServesNoodles() async throws {
    let shared = HTTPServer(address: try sockaddr_in.inet(ip4: "127.0.0.1", port: 0), logger: .disabled)
    await shared.appendRoute(AppWebSocketRoute, to: makeHandler())
    await shared.appendRoute("GET /*") { _ in HTTPResponse(statusCode: .ok, body: Data("web".utf8)) }
    let sharedTask = Task { try await shared.run() }
    defer { sharedTask.cancel() }
    try await shared.waitUntilListening()
    guard case let .ip4(_, sharedPort) = await shared.listeningAddress else { throw POSIXError(.EADDRNOTAVAIL) }

    try await noodlesExchange(port: sharedPort, origin: "http://127.0.0.1:\(sharedPort)")
    try await noodlesExchange(port: sharedPort, origin: "https://noodlescontroller.com")

    let page = try await TestApc(port: sharedPort)
    try await page.send(Array("GET /index.html HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8))
    let pageHead = try await page.readHead()
    XCTAssertTrue(pageHead.hasPrefix("HTTP/1.1 200 OK\r\n"), pageHead)
    let foreign = try await TestApc(port: sharedPort)
    var upgrade = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(sharedPort)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    upgrade += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: https://evil.example\r\n\r\n"
    try await foreign.send(Array(upgrade.utf8))
    let foreignHead = try await foreign.readHead()
    XCTAssertTrue(foreignHead.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), foreignHead)
  }

  /// A server for CONNECT alone, as a device whose WebSocket is on its web server runs one.
  func testAServerWithoutWebSocketRefusesUpgrades() async throws {
    serverTask.cancel()
    _ = await serverTask.result
    try await startServer(maximumConnections: 8, transports: [.connect])
    let apc = try await TestApc(port: port)
    let head = try await apc.openWebSocket(port: port)
    XCTAssertTrue(head.hasPrefix("HTTP/1.1 404 Not Found\r\n"), head)
  }

  func testAWebSocketFromAForeignOriginIsRefused() async throws {
    let apc = try await TestApc(port: port)
    var upgrade = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    upgrade += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: https://evil.example\r\n\r\n"
    try await apc.send(Array(upgrade.utf8))
    let awaited7 = try await apc.readHead().hasPrefix("HTTP/1.1 403 Forbidden\r\n")
    XCTAssertTrue(awaited7)
  }

  func testApcsBeyondTheLimitAreRefused() async throws {
    serverTask.cancel()
    _ = await serverTask.result
    try await startServer(maximumConnections: 1)
    let first = try await TestApc(port: port)
    let accepted = try await first.open(port: port)
    XCTAssertTrue(Self.isAccepted(accepted), accepted)
    let second = try await TestApc(port: port)
    let refused = try await second.open(port: port)
    XCTAssertTrue(refused.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"), refused)
  }

  func testTwoApcsAreServedAtOnceWithDistinctEntityIDs() async throws {
    let requested = UniqueIdentifier(0x0211_22FF_FE33_4455)
    var ids = [UniqueIdentifier]()
    var apcs = [TestApc]()
    for _ in 0..<2 {
      let apc = try await TestApc(port: port)
      try await apc.open(port: port)
      _ = try await apc.nextAppdu()
      try await apc.sendAppdu(.entityIDRequest(apcMacAddress: apcMacAddress, entityID: requested))
      ids.append(try await apc.nextAppdu().entityID!)
      apcs.append(apc)
    }
    XCTAssertEqual(ids[0], requested)
    XCTAssertNotEqual(ids[1], requested)
    try await entitySends(makeAvtpdu())
    for apc in apcs {
      let awaited10 = try await apc.nextAppdu().messageType
      XCTAssertEqual(awaited10, .atdeccFromAps)
    }
  }

  /// A head accepting the session: 200 for CONNECT, 101 for a WebSocket upgrade.
  private static func isAccepted(_ head: String) -> Bool {
    head.hasPrefix("HTTP/1.1 200 OK\r\n") || head.hasPrefix("HTTP/1.1 101 Switching Protocols\r\n")
  }

  private func upgrade(_ apc: TestApc) async throws {
    var upgrade = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    upgrade += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    try await apc.send(Array(upgrade.utf8))
    _ = try await apc.readHead()
    _ = try await apc.readMessageAppdu()
  }

  func testATextMessageClosesTheWebSocketWith1003() async throws {
    let apc = try await TestApc(port: port)
    try await upgrade(apc)
    try await apc.send(testWebSocketFrame(opcode: 0x1, Array("hello".utf8)))
    let code = try await apc.readCloseCode()
    XCTAssertEqual(code, 1003)
  }

  func testAnAppduSplitAcrossWebSocketMessagesIsAccepted() async throws {
    let apc = try await TestApc(port: port)
    try await upgrade(apc)
    let request = Appdu.entityIDRequest(apcMacAddress: apcMacAddress, entityID: UniqueIdentifier(0x42)).serialized()
    try await apc.send(testWebSocketFrame(opcode: 0x2, Array(request.prefix(5))))
    try await apc.send(testWebSocketFrame(opcode: 0x2, Array(request.dropFirst(5))))
    let response = try await apc.readMessageAppdu()
    XCTAssertEqual(response.entityID, UniqueIdentifier(0x42))
  }

  func testAnOversizedWebSocketMessageClosesWith1009() async throws {
    let apc = try await TestApc(port: port)
    try await upgrade(apc)
    // fragments, so that only the assembled message is too long
    let fragment = [UInt8](repeating: 0, count: 3000)
    try await apc.send(testWebSocketFrame(opcode: 0x2, fragment, fin: false))
    try await apc.send(testWebSocketFrame(opcode: 0x0, fragment))
    let code = try await apc.readCloseCode()
    XCTAssertEqual(code, 1009)
  }

  /// The server bounds each frame to the largest message.
  func testAnOversizedWebSocketFrameEndsTheConnection() async throws {
    let apc = try await TestApc(port: port)
    try await upgrade(apc)
    try await apc.send(testWebSocketFrame(opcode: 0x2, [UInt8](repeating: 0, count: AppWebSocketMaximumMessageLength + 1)))
    // closed with the frame unread, so reset rather than ended; a timeout would fail
    do {
      _ = try await apc.readToEnd()
    } catch let error as Errno where error == .connectionReset {}
  }

  /// A connection the APS closes (C.5.2.2.4, for a subtype outside Table C.7) gives its slot
  /// back, though its client stays connected.
  func testAConnectionTheApsClosesGivesBackItsSlot() async throws {
    serverTask.cancel()
    _ = await serverTask.result
    try await startServer(maximumConnections: 1)
    let first = try await TestApc(port: port)
    try await first.open(port: port)
    _ = try await first.nextAppdu()
    try await first.sendAppdu(.atdeccFromApc(destinationMacAddress: entityMacAddress, avtpdu: makeAvtpdu(subtype: 0x02)))
    // the first client neither reads nor closes; a second must still be served
    var head = ""
    for _ in 0..<50 {
      let second = try await TestApc(port: port)
      head = try await second.open(port: port)
      if Self.isAccepted(head) { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(Self.isAccepted(head), head)
    _ = first
  }

  func testAConnectionThatHasNotSentItsRequestUsesNoSlot() async throws {
    serverTask.cancel()
    _ = await serverTask.result
    try await startServer(maximumConnections: 1)
    let idle = try await TestApc(port: port)
    let apc = try await TestApc(port: port)
    let head = try await apc.open(port: port)
    XCTAssertTrue(Self.isAccepted(head), head)
    _ = idle
  }

  func testAnEntityIDAdvertisedOnTheLanIsNotAssigned() async throws {
    let lanID = UniqueIdentifier(0x0200_00FF_FE00_0042)
    let apc = try await TestApc(port: port)
    try await apc.open(port: port)
    _ = try await apc.nextAppdu()
    try await entitySends(makeAdpdu(entityID: lanID.rawValue))
    let advertisement = try await apc.nextAppdu()
    XCTAssertEqual(advertisement.messageType, .atdeccFromAps)
    try await apc.sendAppdu(.entityIDRequest(apcMacAddress: apcMacAddress, entityID: lanID))
    let response = try await apc.nextAppdu()
    XCTAssertNotEqual(response.entityID, lanID)
  }

  func testTheLinkGoingDownIsReported() async throws {
    let apc = try await TestApc(port: port)
    try await apc.open(port: port)
    let awaited11 = try await apc.nextAppdu().messageType
    XCTAssertEqual(awaited11, .linkUp)
    connectionPorts.ports.withLock { $0.last }?.setLinkUp(false)
    let linkDown = try await apc.nextAppdu()
    XCTAssertEqual(linkDown.messageType, .linkDown)
  }
}

/// A network port whose link state is never reported, so a connection waits before
/// START_TRANSFER.
private final class SilentPort: NetworkPort {
  let macAddress: EUI48 = linkMacAddress

  func send(_ packet: IEEE802Packet) async throws {}

  func receive(_ handler: (IEEE802Packet) async -> ()) async throws {
    try await Task.sleep(for: .seconds(3600))
  }

  func monitorLinkState(_ handler: (Bool) async -> ()) async throws {
    try await Task.sleep(for: .seconds(3600))
  }
}

final class ProxyConnectionTests: XCTestCase {
  /// An APC that reads nothing while the LAN keeps sending has its connection ended once
  /// `AppOutputCapacity` messages are queued for it.
  func testAnApcThatStopsReadingIsDisconnected() async throws {
    let network = VirtualNetwork()
    let entity = network.makePort(macAddress: entityMacAddress)
    let connection = AtdeccProxyConnection(
      port: network.makePort(macAddress: linkMacAddress),
      entityIDs: AtdeccProxyEntityIDs(linkMacAddress: linkMacAddress),
      logger: Logger(label: "test")
    )
    let aborted = AsyncStream<()>.makeStream()
    connection.onAbort { aborted.continuation.yield() }
    let run = Task { await connection.run() }
    var iterator = aborted.stream.makeAsyncIterator()
    let flood = startFlood(from: entity)
    await iterator.next()
    flood.cancel()
    await run.value
  }

  /// An APC that closes its WebSocket before the transfer starts is answered with its close.
  func testAnEarlyCloseIsAnswered() async throws {
    let connection = AtdeccProxyConnection(
      port: SilentPort(),
      entityIDs: AtdeccProxyEntityIDs(linkMacAddress: linkMacAddress),
      logger: Logger(label: "test")
    )
    let run = Task { await connection.run() }
    await connection.apcClosed(closeCode: 1000)
    var outputs = [String]()
    for await output in connection.output {
      if case let .close(code) = output { outputs.append("close \(code.map(String.init) ?? "none")") }
    }
    await run.value
    XCTAssertEqual(outputs, ["close 1000"])
  }

  /// An APC's first command, sent as soon as its entity ID is assigned, is answered by an
  /// entity that answers at once, though the port begins receiving only after it is asked to.
  func testTheFirstCommandOfANewSessionIsAnswered() async throws {
    let network = VirtualNetwork()
    let entity = network.makePort(macAddress: entityMacAddress)
    let command = makeAvtpdu(subtype: AvtpSubtype.aecp.rawValue, controlDataLength: 20)
    var response = command
    response[1] = 0x01 // AEM_RESPONSE
    let answering = Task { [response] in
      try await entity.receive { packet in
        try? await entity.send(IEEE802Packet(
          destMacAddress: packet.sourceMacAddress,
          tci: nil,
          sourceMacAddress: entityMacAddress,
          etherType: AvtpEtherType,
          payload: response
        ))
      }
    }
    defer { answering.cancel() }
    let entityIDs = AtdeccProxyEntityIDs(linkMacAddress: linkMacAddress)
    for session in 0..<20 {
      let connection = AtdeccProxyConnection(
        port: LateReceivingPort(network: network, receptionDelay: .milliseconds(20)),
        entityIDs: entityIDs,
        logger: Logger(label: "test")
      )
      let run = Task { await connection.run() }
      // a lost response would be retried by the APC only after its 1 s timeout
      let deadline = Task {
        try await Task.sleep(for: .seconds(1))
        await connection.apcClosed(closeCode: 1000)
      }
      let answer = await firstAnswer(on: connection, to: command)
      deadline.cancel()
      await connection.apcClosed(closeCode: 1000)
      for await _ in connection.output {}
      await run.value
      XCTAssertEqual(answer, response, "session \(session)")
    }
  }

  /// Reads LINK_UP, asks for an entity ID, then sends `command` as soon as it is assigned;
  /// the AVTPDU of the first ATDECC_FROM_APS, nil if the connection ends first.
  private func firstAnswer(on connection: AtdeccProxyConnection<LateReceivingPort>, to command: [UInt8]) async -> [UInt8]? {
    for await output in connection.output {
      guard case let .appdu(appdu) = output else { continue }
      switch appdu.messageType {
      case .linkUp:
        connection.deliver(.entityIDRequest(apcMacAddress: apcMacAddress, entityID: UniqueIdentifier()))
      case .entityIDResponse:
        connection.deliver(.atdeccFromApc(destinationMacAddress: entityMacAddress, avtpdu: command))
      case .atdeccFromAps:
        return appdu.payload
      default:
        break
      }
    }
    return nil
  }
}

/// A port that, like an AF_PACKET socket opened as reception starts, receives nothing sent
/// to it before its reception begins, `receptionDelay` after it is asked to.
private final class LateReceivingPort: NetworkPort {
  private let network: VirtualNetwork
  private let sender: VirtualPort
  private let receptionDelay: Duration

  init(network: VirtualNetwork, receptionDelay: Duration) {
    self.network = network
    sender = network.makePort(macAddress: linkMacAddress)
    self.receptionDelay = receptionDelay
  }

  deinit {
    sender.close()
  }

  var macAddress: EUI48 { linkMacAddress }

  func send(_ packet: IEEE802Packet) async throws {
    try await sender.send(packet)
  }

  func receive(_ handler: (IEEE802Packet) async -> ()) async throws {
    try await receive(onReady: {}, handler)
  }

  func receive(onReady: () async -> (), _ handler: (IEEE802Packet) async -> ()) async throws {
    try await Task.sleep(for: receptionDelay)
    let receiver = network.makePort(macAddress: linkMacAddress)
    defer { receiver.close() }
    try await receiver.receive(onReady: onReady, handler)
  }
}

/// A port on a `VirtualNetwork` that leaves it, and reports so, when the connection that made it
/// lets it go, as an AF_PACKET socket is closed.
private final class ReleaseReportingPort: NetworkPort {
  private let port: VirtualPort
  private let released: AsyncStream<()>.Continuation

  init(_ port: VirtualPort, released: AsyncStream<()>.Continuation) {
    self.port = port
    self.released = released
  }

  deinit {
    port.close()
    released.yield()
  }

  var macAddress: EUI48 {
    port.macAddress
  }

  func send(_ packet: IEEE802Packet) async throws {
    try await port.send(packet)
  }

  func receive(_ handler: (IEEE802Packet) async -> ()) async throws {
    try await port.receive(handler)
  }

  func monitorLinkState(_ handler: (Bool) async -> ()) async throws {
    try await port.monitorLinkState(handler)
  }
}

final class StalledClientTests: XCTestCase {
  /// A WebSocket client that stops reading leaves FlyingFox blocked writing to it, holding the
  /// socket; once its output overflows, its slot and network port are still given back.
  func testAWebSocketClientThatStopsReadingGivesBackItsSlotAndPort() async throws {
    try await assertAStalledClientGivesBackItsSlotAndPort(accepted: "HTTP/1.1 101 Switching Protocols\r\n") {
      try await $0.openWebSocket(port: $1)
    }
  }

  #if HTTPTunnel
  /// The same over CONNECT, where the tunnel is blocked writing to it.
  func testAConnectClientThatStopsReadingGivesBackItsSlotAndPort() async throws {
    try await assertAStalledClientGivesBackItsSlotAndPort(accepted: "HTTP/1.1 200 OK\r\n") { apc, port in
      try await apc.send(testConnectRequest(port: port))
      return try await apc.readHead()
    }
  }
  #endif

  /// Opens a session with `open`, which answers the response head, then reads nothing while
  /// the LAN floods it; its network port must be released and a second client accepted.
  private func assertAStalledClientGivesBackItsSlotAndPort(
    accepted prefix: String,
    open: (TestApc, UInt16) async throws -> String
  ) async throws {
    let network = VirtualNetwork()
    let entity = network.makePort(macAddress: entityMacAddress)
    let (released, releases) = AsyncStream<()>.makeStream()
    let handler = AtdeccProxyHandler(
      configuration: AtdeccProxyConfiguration(maximumConnections: 1),
      linkMacAddress: linkMacAddress,
      logger: Logger(label: "test")
    ) {
      ReleaseReportingPort(network.makePort(macAddress: linkMacAddress), released: releases)
    }
    let server = AtdeccProxyServer(port: 0, handler: handler, logger: Logger(label: "test"))
    let serverTask = Task { try await server.run() }
    defer { serverTask.cancel() }
    try await server.waitUntilListening()
    guard let port = await server.listeningPort() else { throw POSIXError(.EADDRNOTAVAIL) }

    // the smallest receive window, so that the server's writes back up soon
    let stalled = try await TestApc(port: port, receiveBufferSize: 1)
    let head = try await open(stalled, port)
    XCTAssertTrue(head.hasPrefix(prefix), head)
    // from here on the client reads nothing, and stays connected
    let flood = startFlood(from: entity)
    defer { flood.cancel() }
    let isReleased = await withTaskGroup(of: Bool.self) { group in
      group.addTask { await released.first { _ in true } != nil }
      group.addTask {
        try? await Task.sleep(for: .seconds(30))
        return false
      }
      defer { group.cancelAll() }
      return await group.next() ?? false
    }
    XCTAssertTrue(isReleased, "the stalled connection kept its network port")
    flood.cancel()

    // the slot is released in the same release of the session as the port
    let second = try await TestApc(port: port)
    let accepted = try await open(second, port)
    XCTAssertTrue(accepted.hasPrefix(prefix), accepted)
    _ = stalled
  }
}

/// The entity sending ADP frames as fast as it can, until cancelled.
private func startFlood(from entity: VirtualPort) -> Task<(), any Error> {
  Task {
    while !Task.isCancelled {
      try await entity.send(IEEE802Packet(
        destMacAddress: AvdeccMulticastMacAddress,
        tci: nil,
        sourceMacAddress: entityMacAddress,
        etherType: AvtpEtherType,
        payload: makeAvtpdu()
      ))
      await Task.yield()
    }
  }
}

private final class PortList: Sendable {
  let ports = Mutex([VirtualPort]())
}

#endif
