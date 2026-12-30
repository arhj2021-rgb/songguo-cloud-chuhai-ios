import Foundation
import Network

/// 回环自检：在 0.0.0.0:49500 监听，再向 10.9.0.254:49500 发起连接。
/// 如果小火箭 + EMProxy 真把包折算回本机，监听端应 accept 到来自 10.9.0.254 的连接；
/// 若只是小火箭 TUN 本地假连通，监听端永远收不到 accept。
final class LoopbackEchoProbe {
    static let shared = LoopbackEchoProbe()

    private let queue = DispatchQueue(label: "songguo.loopback.probe", qos: .utility)
    private var listener: NWListener?
    private var dial: NWConnection?
    private let port: UInt16 = 49500

    private init() {}

    func run() {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "0.0.0.0", port: nwPort)
        do {
            let l = try NWListener(using: params)
            listener = l
            l.stateUpdateHandler = { state in
                NSLog("SONGGUO_ECHO listener state=\(String(describing: state))")
            }
            l.newConnectionHandler = { [weak self] conn in
                NSLog("SONGGUO_ECHO listener ACCEPTED peer=\(String(describing: conn.endpoint))")
                conn.stateUpdateHandler = { st in
                    NSLog("SONGGUO_ECHO inbound state=\(String(describing: st))")
                }
                conn.start(queue: self?.queue ?? .main)
            }
            l.start(queue: queue)
        } catch {
            NSLog("SONGGUO_ECHO listener start failed: \(error)")
            return
        }

        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            NSLog("SONGGUO_ECHO dialing 10.9.0.254:\(self.port)")
            let c = NWConnection(host: "10.9.0.254", port: nwPort, using: .tcp)
            self.dial = c
            c.stateUpdateHandler = { st in
                NSLog("SONGGUO_ECHO dial state=\(String(describing: st))")
            }
            c.start(queue: self.queue)
        }

        queue.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            NSLog("SONGGUO_ECHO probe finished")
            self?.dial?.cancel()
            self?.listener?.cancel()
        }
    }
}
