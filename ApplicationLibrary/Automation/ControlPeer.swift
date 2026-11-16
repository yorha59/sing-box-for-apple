import Foundation
import Network

@MainActor
final class ControlPeer {
  let connection: NWConnection
  let handler: (Data) async -> Data
  let onClose: () -> Void
  var buffer = Data()
  var timeout: Task<Void, Never>?
  var closed = false
  static let maxRequestBytes = 8 * 1024 * 1024

  init(
    connection: NWConnection, handler: @escaping (Data) async -> Data,
    onClose: @escaping () -> Void
  ) {
    self.connection = connection
    self.handler = handler
    self.onClose = onClose
  }

  func start() {
    connection.start(queue: .main)
    timeout = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 120 * NSEC_PER_SEC)
      guard !Task.isCancelled else { return }
      self?.close()
    }
    receive()
  }

  func receive() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
      [weak self] data, _, complete, error in
      Task { @MainActor in
        guard let self, !self.closed else { return }
        if let data { self.buffer.append(data) }
        guard self.buffer.count <= Self.maxRequestBytes else {
          self.close()
          return
        }
        if let end = self.buffer.firstIndex(of: 10) {
          let request = Data(self.buffer[..<end])
          self.buffer.removeAll()
          var response = await self.handler(request)
          response.append(10)
          guard !self.closed else { return }
          self.connection.send(
            content: response, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [weak self] error in
              Task { @MainActor in
                guard let self else { return }
                if error != nil {
                  self.close()
                  return
                }
                // Processing means queued, not delivered. Cancelling here can truncate
                // large TLS responses. Wait for the peer to consume the reply and close.
                self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
                  [weak self] _, _, _, _ in
                  Task { @MainActor in self?.close() }
                }
              }
            })
        } else if complete || error != nil {
          self.close()
        } else {
          self.receive()
        }
      }
    }
  }

  func close() {
    guard !closed else { return }
    closed = true
    timeout?.cancel()
    timeout = nil
    connection.cancel()
    onClose()
  }
}
