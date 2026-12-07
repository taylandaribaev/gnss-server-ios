import Foundation
import Network

final class TCPServer {
    var onClientCountChange: ((Int) -> Void)?
    var onFailure: ((Error) -> Void)?

    private let port: NWEndpoint.Port = 8887
    private let queue = DispatchQueue(label: "gnss.server.tcp")
    private var listener: NWListener?
    private var clients: [UUID: ClientSession] = [:]
    /// Kept unframed: each session frames it as it sends it, so `location_age` counts up to that send, not to
    /// when the fix arrived (a resend or a client connecting later would otherwise be told an old fix is fresh).
    private var latestResponse = ServerResponsePayload(
        status: .uninitialized,
        satellites: LocationService.unavailableSatelliteCount,
        location: nil
    )

    func start() throws {
        AppLogger.shared.info(.server, "Starting TCP server on port \(port)")
        // Frames are small and sent about once a second. With Nagle on, a frame can wait for the ACK of the
        // previous one (e.g. a heartbeat resend right before a new fix), which with delayed ACK on the client
        // is up to ~200 ms.
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true

        let listener = try NWListener(using: parameters, on: port)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case let .failed(error) = state {
                AppLogger.shared.error(.server, "TCP listener failed: \(error.localizedDescription)")
                self.onFailure?(error)
                self.stop()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
        AppLogger.shared.info(.server, "TCP listener started")
    }

    func updateLatest(_ response: ServerResponsePayload, broadcast: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.latestResponse = response
            if broadcast {
                AppLogger.shared.debug(.server, "Broadcasting response to \(self.clients.count) clients")
                for client in self.clients.values {
                    client.send(response)
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            let sessions = Array(self.clients.values)
            self.clients.removeAll()
            sessions.forEach { $0.cancel() }
            AppLogger.shared.info(.server, "TCP server stopped")
            self.onClientCountChange?(0)
        }
    }

    private func accept(_ connection: NWConnection) {
        let session = ClientSession(connection: connection)
        session.latestResponse = { [weak self] in
            self?.latestResponse
        }
        session.onDisconnect = { [weak self] id in
            self?.queue.async {
                guard let self else { return }
                self.clients.removeValue(forKey: id)
                self.onClientCountChange?(self.clients.count)
            }
        }
        session.onHeartbeat = { id in
            AppLogger.shared.recordHeartbeatReceived()
            AppLogger.shared.debug(.client, "Heartbeat received from client \(id)")
        }
        session.onHeartbeatTimeout = { id in
            AppLogger.shared.warn(.client, "Heartbeat timeout for client \(id)")
        }
        session.onSendSuccess = { id in
            AppLogger.shared.recordPacketSent()
            AppLogger.shared.debug(.client, "Sent packet to client \(id)")
        }
        session.onSendError = { id, error in
            AppLogger.shared.recordSendError()
            AppLogger.shared.error(.client, "Send error for client \(id): \(error.localizedDescription)")
        }
        clients[session.id] = session
        AppLogger.shared.info(.client, "Client \(session.id) connected")
        onClientCountChange?(clients.count)
        session.start()
    }
}
