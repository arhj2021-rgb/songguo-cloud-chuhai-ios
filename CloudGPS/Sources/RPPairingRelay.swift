import Foundation
import Network

/// 把 Rust 侧的本机 TCP 连接（127.0.0.1:49153）桥接到经 Shadowrocket 系统代理/NWConnection
/// 到达 10.7.0.1:49152 的 remotepairingd。System HTTP proxy 由小火箭接管，规则把 10.7.0.1/32
/// 交给本地 WireGuard 节点（松果 App 内 EMProxy 51820），EMProxy 交换源目后送回内核的
/// remotepairingd，因此服务端看到的来源 IP 是 10.7.0.1 而不是被拒绝的 127.0.0.1。
final class RPPairingRelay {
    static let shared = RPPairingRelay()
    static let localPort: UInt16 = 49153
    private static let upstreamHost = "10.7.0.1"
    private static let upstreamPort: UInt16 = 49152

    private let queue = DispatchQueue(label: "com.songguo.rppairing.relay")
    private var listener: NWListener?
    private var pipes: [ObjectIdentifier: Pipe] = [:]
    private var started = false

    private init() {}

    @discardableResult
    func startIfNeeded() -> Bool {
        if started { return listener != nil }
        started = true
        guard let port = NWEndpoint.Port(rawValue: Self.localPort) else { return false }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: port)
            l.stateUpdateHandler = { state in
                NSLog("SONGGUO_RELAY listener state=\(state)")
                DiagLog.log("RELAY listener state=\(state)")
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.start(queue: queue)
            listener = l
            NSLog("SONGGUO_RELAY listening 127.0.0.1:\(Self.localPort) -> \(Self.upstreamHost):\(Self.upstreamPort)")
            return true
        } catch {
            NSLog("SONGGUO_RELAY listen failed \(error)")
            started = false
            return false
        }
    }

    private func accept(_ client: NWConnection) {
        let pipe = Pipe(client: client, queue: queue)
        let key = ObjectIdentifier(pipe)
        pipes[key] = pipe
        pipe.onClose = { [weak self] in
            self?.queue.async { self?.pipes.removeValue(forKey: key) }
        }
        client.start(queue: queue)
    }

    private final class Pipe {
        let client: NWConnection
        var upstream: NWConnection?
        let queue: DispatchQueue
        var onClose: (() -> Void)?
        private var closed = false

        init(client: NWConnection, queue: DispatchQueue) {
            self.client = client
            self.queue = queue
            client.stateUpdateHandler = { [weak self] state in
                NSLog("SONGGUO_RELAY client state=\(state)")
                DiagLog.log("RELAY client state=\(state)")
                switch state {
                case .ready:
                    self?.openUpstream()
                case .failed, .cancelled:
                    self?.close()
                default:
                    break
                }
            }
        }

        private func openUpstream() {
            let c = NWConnection(
                host: NWEndpoint.Host("10.7.0.1"),
                port: NWEndpoint.Port(rawValue: 49152) ?? .any,
                using: .tcp
            )
            upstream = c
            c.stateUpdateHandler = { [weak self, weak c] state in
                guard let self, let c, self.upstream === c else { return }
                NSLog("SONGGUO_RELAY upstream state=\(state)")
                DiagLog.log("RELAY upstream state=\(state)")
                switch state {
                case .ready:
                    self.pump(from: self.client, to: c, label: "c->u")
                    self.pump(from: c, to: self.client, label: "u->c")
                case .failed, .cancelled:
                    self.close()
                default:
                    break
                }
            }
            c.start(queue: queue)
        }

        private func pump(from src: NWConnection, to dst: NWConnection, label: String) {
            src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    NSLog("SONGGUO_RELAY \(label) n=\(data.count)")
                    dst.send(content: data, completion: .contentProcessed { [weak self] err in
                        if let err {
                            NSLog("SONGGUO_RELAY \(label) send err=\(err)")
                            self?.close()
                        }
                    })
                }
                if isComplete || error != nil {
                    NSLog("SONGGUO_RELAY \(label) closed complete=\(isComplete) err=\(String(describing: error))")
                    self.close()
                    return
                }
                self.pump(from: src, to: dst, label: label)
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            client.cancel()
            upstream?.cancel()
            onClose?()
        }
    }
}
