import Foundation
import Network

/// WebSocket + HTTP server for the haptic bridge.
/// - WebSocket port 7723: streams voice data to Safari / iOS clients
/// - HTTP port 7724: serves the web player page
@MainActor
final class HapticBridgeServer: ObservableObject {

    @Published var isRunning = false
    @Published var connectedCount = 0
    @Published var localURL: String = ""

    static let wsPort: UInt16 = 7723
    static let httpPort: UInt16 = 7724

    private var wsListener: NWListener?
    private var httpListener: NWListener?
    // Connections tracked on main actor
    private var wsConnections: [ObjectIdentifier: NWConnection] = [:]
    private let serverQueue = DispatchQueue(label: "haptic.bridge", qos: .userInteractive)

    // MARK: - Start / Stop

    func start() {
        guard !isRunning else { return }
        startWebSocket()
        startHTTP()
        if let ip = localIP() {
            localURL = "http://\(ip):\(Self.httpPort)"
        }
    }

    func stop() {
        wsListener?.cancel(); wsListener = nil
        httpListener?.cancel(); httpListener = nil
        wsConnections.values.forEach { $0.cancel() }
        wsConnections.removeAll()
        isRunning = false; connectedCount = 0; localURL = ""
    }

    // MARK: - WebSocket

    private func startWebSocket() {
        guard let l = try? NWListener(using: wsParams(), on: .init(integerLiteral: Self.wsPort)) else { return }
        l.service = NWListener.Service(type: "_nospeakerhaptic._tcp")
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.acceptWS(conn) }
        }
        l.stateUpdateHandler = { [weak self] s in
            Task { @MainActor in if case .ready = s { self?.isRunning = true } }
        }
        l.start(queue: serverQueue)
        wsListener = l
    }

    private func wsParams() -> NWParameters {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        let p = NWParameters.tcp
        p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        return p
    }

    private func acceptWS(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            Task { @MainActor in
                switch state {
                case .ready:
                    self.wsConnections[ObjectIdentifier(conn)] = conn
                    self.connectedCount = self.wsConnections.count
                    self.listenWS(conn)
                case .failed, .cancelled:
                    self.wsConnections.removeValue(forKey: ObjectIdentifier(conn))
                    self.connectedCount = self.wsConnections.count
                default: break
                }
            }
        }
        wsConnections[key] = conn
        conn.start(queue: serverQueue)
    }

    private func listenWS(_ conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] _, _, _, err in
            guard err == nil, let conn else { return }
            Task { @MainActor in self?.listenWS(conn) }
        }
    }

    // MARK: - HTTP (serves embedded page)

    private func startHTTP() {
        guard let l = try? NWListener(using: .tcp, on: .init(integerLiteral: Self.httpPort)) else { return }
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.handleHTTP(conn) }
        }
        l.start(queue: serverQueue)
        httpListener = l
    }

    private func handleHTTP(_ conn: NWConnection) {
        conn.start(queue: serverQueue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] _, _, _, _ in
            guard let self else { conn.cancel(); return }
            Task { @MainActor in
                guard let html = self.loadHTML(),
                      let bodyData = html.data(using: .utf8) else { conn.cancel(); return }
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var resp = header.data(using: .utf8)!
                resp.append(bodyData)
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private func loadHTML() -> String? {
        Bundle.main.url(forResource: "nospeaker_bridge", withExtension: "html")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    // MARK: - Broadcast

    func broadcast(voices: [(frequency: Double, amplitude: Double)]) {
        guard !wsConnections.isEmpty else { return }
        let items = voices.prefix(4).map {
            String(format: "{\"hz\":%.2f,\"amp\":%.3f}", $0.frequency, $0.amplitude)
        }.joined(separator: ",")
        guard let data = "{\"voices\":[\(items)]}".data(using: .utf8) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "v", metadata: [meta])
        let conns = Array(wsConnections.values)
        serverQueue.async {
            for c in conns where c.state == .ready {
                c.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
            }
        }
    }

    // MARK: - Helpers

    private func localIP() -> String? {
        var addr: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var p = ifaddr
        while let ifa = p {
            if ifa.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.pointee.ifa_name)
                if name.hasPrefix("en") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(ifa.pointee.ifa_addr, socklen_t(ifa.pointee.ifa_addr.pointee.sa_len),
                                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    addr = String(cString: host)
                }
            }
            p = ifa.pointee.ifa_next
        }
        return addr
    }
}
