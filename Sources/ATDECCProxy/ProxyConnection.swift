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

import ATDECC
import IEEE802
import Logging
import Synchronization

/// Messages queued for an APC beyond which it is not reading them, and its connection ends.
let AppOutputCapacity = 256
/// Events queued for a connection beyond which more are dropped, as a congested LAN drops
/// frames.
private let _eventCapacity = 1024

/// One APC's connection, whatever carries it: its APS state machine (IEEE 1722.1-2021 Clause
/// C.5.2), driven by what the transport delivers from the APC, the network port, the port's link
/// and a one-second clock (Clause C.5.2.1.4), handled one at a time.
///
/// The transport feeds `deliver(_:)` and `apcClosed(closeCode:)`, and writes `output` to the
/// APC until it ends. The HTTP response that starts the transfer is the transport's: a
/// connection exists only for an accepted request.
final class AtdeccProxyConnection<Port: NetworkPort>: Sendable {
  enum Output: Sendable {
    case appdu(Appdu)
    /// A WebSocket pong, with the ping's payload.
    case pong([UInt8])
    /// The connection is closing; for a WebSocket, the close status to send, if any.
    case close(closeCode: UInt16?)
  }

  private enum Event: Sendable {
    case apc(Appdu)
    case apcClosed(closeCode: UInt16?)
    case layer2(IEEE802Packet)
    case link(Bool)
    /// The network port first receives, or fails to: what is sent from then on can be answered.
    case receptionSettled
    case tick
  }

  /// What to write to the APC, in order; it ends after `.close`.
  let output: AsyncStream<Output>
  private let outputSink: AsyncStream<Output>.Continuation
  private let events: AsyncStream<Event>
  private let eventSink: AsyncStream<Event>.Continuation
  private let port: Port
  private let entityIDs: AtdeccProxyEntityIDs
  private let logger: Logger
  /// Called when the APC has stopped reading, to end the connection at once.
  private let abort = Mutex<(@Sendable () -> ())?>(nil)

  init(port: Port, entityIDs: AtdeccProxyEntityIDs, logger: Logger) {
    (output, outputSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(AppOutputCapacity))
    (events, eventSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(_eventCapacity))
    self.port = port
    self.entityIDs = entityIDs
    self.logger = logger
  }

  /// How the transport ends the connection when the APC stops reading what is sent to it.
  func onAbort(_ body: @escaping @Sendable () -> ()) {
    abort.withLock { $0 = body }
  }

  /// An APPDU from the APC.
  func deliver(_ appdu: Appdu) {
    eventSink.yield(.apc(appdu))
  }

  /// A WebSocket ping from the APC, answered in order with what else is sent.
  func pong(_ payload: [UInt8]) {
    outputSink.yield(.pong(payload))
  }

  /// The APC's end has closed; for a WebSocket, the close status to answer with, if any.
  func apcClosed(closeCode: UInt16?) async {
    // the end must not be lost to a full queue while the connection is still driven
    while case .dropped = eventSink.yield(.apcClosed(closeCode: closeCode)) {
      await Task.yield()
    }
  }

  /// Runs the connection until CLOSED, then ends `output`.
  func run() async {
    let key = entityIDs.makeConnection()
    defer { entityIDs.release(key) }
    await withTaskGroup { group in
      group.addTask { [self] in await monitorLink() }
      group.addTask { [self] in await receiveLayer2() }
      group.addTask { [self] in await tick() }
      await drive(key: key)
      outputSink.finish()
      eventSink.finish()
      group.cancelAll()
    }
  }

  /// The state machine, from the accepted request on; ends at CLOSED.
  private func drive(key: Int) async {
    let start = ContinuousClock.now
    var currentTime: UInt64 { UInt64(max((ContinuousClock.now - start).components.seconds, 0)) }
    var iterator = events.makeAsyncIterator()
    // START_TRANSFER reports the link status, so learn it first; on a link that is up, wait
    // until the port receives too, or the response to the APC's first command can be lost
    var linkStatus: Bool?
    var isReceptionSettled = false
    var pending = [Event]()
    while linkStatus == nil || (linkStatus == true && !isReceptionSettled), let event = await iterator.next() {
      switch event {
      case let .apcClosed(code): return close(closeCode: code)
      case let .link(isUp): linkStatus = isUp
      case .receptionSettled: isReceptionSettled = true
      default: pending.append(event)
      }
    }
    var machine = AtdeccProxyServerStateMachine(linkMacAddress: port.macAddress, linkStatus: linkStatus ?? false) {
      [entityIDs] _, requested in entityIDs.assign(key, requested: requested)
    }
    var closeCode: UInt16? = 1000
    guard await perform(machine.requestReceived(200, at: currentTime), key: key, closeCode) else { return }
    for event in pending {
      guard await perform(handle(event, &machine, &closeCode, at: currentTime), key: key, closeCode) else { return }
    }
    while let event = await iterator.next() {
      guard await perform(handle(event, &machine, &closeCode, at: currentTime), key: key, closeCode) else { return }
    }
  }

  private func handle(
    _ event: Event,
    _ machine: inout AtdeccProxyServerStateMachine,
    _ closeCode: inout UInt16?,
    at currentTime: UInt64
  ) -> [AtdeccProxyServerStateMachine.Action] {
    switch event {
    case let .apc(appdu):
      return machine.apcMessageReceived(appdu, at: currentTime)
    case let .apcClosed(code):
      closeCode = code
      return machine.close()
    case let .layer2(packet):
      entityIDs.observe(packet.payload)
      return machine.layer2FrameReceived(packet, at: currentTime)
    case let .link(isUp):
      return machine.linkStatusChanged(isUp, at: currentTime)
    case .tick:
      return machine.timeAdvanced(to: currentTime)
    case .receptionSettled:
      return []
    }
  }

  /// Performs `actions`; false once the connection is to close. An APC whose messages back up
  /// is not reading them, and its connection is ended, with the transport's abort if it has one.
  private func perform(_ actions: [AtdeccProxyServerStateMachine.Action], key: Int, _ closeCode: UInt16?) async -> Bool {
    for action in actions {
      switch action {
      case .sendHttpResponse:
        // the transport has answered the request already
        break
      case let .sendToApc(appdu):
        if case .dropped = outputSink.yield(.appdu(appdu)) {
          logger.notice("ATDECC proxy closing a connection whose APC is not reading")
          abort.withLock { $0 }?()
          return false
        }
      case let .sendToLayer2(packet):
        entityIDs.observe(packet.payload, sentBy: key)
        do {
          try await port.send(packet)
        } catch {
          logger.debug("ATDECC proxy could not send a frame: \(error)")
        }
      case .closeConnection:
        close(closeCode: closeCode)
        return false
      }
    }
    return true
  }

  private func close(closeCode: UInt16?) {
    outputSink.yield(.close(closeCode: closeCode))
  }

  private func receiveLayer2() async {
    var isSettled = false
    while !Task.isCancelled {
      do {
        try await port.receive {
          settleReception(&isSettled)
        } _: { [eventSink] packet in
          eventSink.yield(.layer2(packet))
        }
      } catch {
        logger.trace("ATDECC proxy reception ended: \(error)")
      }
      settleReception(&isSettled)
      // a port whose link is down fails until it comes up again
      try? await Task.sleep(for: .seconds(1))
    }
  }

  /// Reports `.receptionSettled` the first time only.
  private func settleReception(_ isSettled: inout Bool) {
    guard !isSettled else { return }
    isSettled = true
    eventSink.yield(.receptionSettled)
  }

  private func monitorLink() async {
    do {
      try await port.monitorLinkState { [eventSink] isUp in eventSink.yield(.link(isUp)) }
    } catch {
      logger.warning("ATDECC proxy cannot follow the link state: \(error)")
      eventSink.yield(.link(true))
    }
  }

  private func tick() async {
    while !Task.isCancelled {
      try? await Task.sleep(for: .seconds(1))
      eventSink.yield(.tick)
    }
  }
}
