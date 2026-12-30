import Foundation
import Darwin

/// 本机 remotepairingd 回环桥：
/// Shadowrocket 的 TUN 接口是 10.9.0.1/24；EMProxy 把「10.7.0.1:49152」的包互换源目后，
/// 内核会把它投递到本机 10.9.0.1:49152。这里监听该地址，再用非回环源地址 10.9.0.1
/// 转给只监听 127.0.0.1:49152 的 remotepairingd，双向原样透传 RPPairing。
final class RPCRelay: @unchecked Sendable {
    static let shared = RPCRelay()

    private let listenIP = "10.9.0.1"
    private let listenPort: UInt16 = 49152
    private let targetIP = "127.0.0.1"
    private let targetPort: UInt16 = 49152
    private let queue = DispatchQueue(label: "songguo.rpcrelay.state")
    private var listenFD: Int32 = -1

    private init() {}

    func startIfNeeded() {
        queue.async { [weak self] in self?.ensureListening() }
    }

    private func ensureListening() {
        guard listenFD < 0 else { return }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("SONGGUO_RPR socket failed errno=%d", errno)
            queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.ensureListening() }
            return
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = listenPort.bigEndian
        inet_pton(AF_INET, listenIP, &addr.sin_addr)
        let br = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard br == 0 else {
            let e = errno
            NSLog("SONGGUO_RPR bind %@:%d failed errno=%d", listenIP, listenPort, e)
            close(fd)
            queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.ensureListening() }
            return
        }
        guard listen(fd, 16) == 0 else {
            NSLog("SONGGUO_RPR listen failed errno=%d", errno)
            close(fd)
            queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.ensureListening() }
            return
        }
        listenFD = fd
        NSLog("SONGGUO_RPR listening %@:%d -> %@:%d", listenIP, listenPort, targetIP, targetPort)
        let t = Thread { [weak self] in self?.acceptLoop(fd) }
        t.name = "songguo.rpcrelay.accept"
        t.start()
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            var peer = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &peer) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &len)
                }
            }
            if c < 0 {
                if errno == EINTR { continue }
                NSLog("SONGGUO_RPR accept errno=%d", errno)
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            var noSig: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            _ = withUnsafePointer(to: &peer) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                }
            }
            NSLog("SONGGUO_RPR accept peer=%@:%d", String(cString: host), UInt16(bigEndian: peer.sin_port))
            let t = Thread { [weak self] in self?.serve(client: c) }
            t.name = "songguo.rpcrelay.conn"
            t.start()
        }
    }

    private func serve(client: Int32) {
        defer { close(client) }
        let up = socket(AF_INET, SOCK_STREAM, 0)
        guard up >= 0 else {
            NSLog("SONGGUO_RPR upstream socket failed errno=%d", errno)
            return
        }
        defer { close(up) }
        var noSig: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(up, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))

        // 源地址用 10.9.0.1（非回环），避免 remotepairingd 把来源 127.0.0.1 当非法连接拒绝。
        var src = sockaddr_in()
        src.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        src.sin_family = sa_family_t(AF_INET)
        src.sin_port = 0
        inet_pton(AF_INET, listenIP, &src.sin_addr)
        let br = withUnsafePointer(to: &src) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if br != 0 {
            NSLog("SONGGUO_RPR bind src %@ failed errno=%d", listenIP, errno)
            return
        }

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = targetPort.bigEndian
        inet_pton(AF_INET, targetIP, &dst.sin_addr)
        let cr = withUnsafePointer(to: &dst) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard cr == 0 else {
            NSLog("SONGGUO_RPR connect %@:%d from %@ failed errno=%d", targetIP, targetPort, listenIP, errno)
            return
        }
        NSLog("SONGGUO_RPR upstream connected %@ -> %@:%d", listenIP, targetIP, targetPort)

        var c2u = 0
        var u2c = 0
        var loggedFirst = false
        var buffer = [UInt8](repeating: 0, count: 16384)
        var clientOpen = true
        var upOpen = true
        while clientOpen || upOpen {
            var fds = [
                pollfd(fd: client, events: Int16(POLLIN), revents: 0),
                pollfd(fd: up, events: Int16(POLLIN), revents: 0)
            ]
            let pr = poll(&fds, 2, -1)
            if pr < 0 {
                if errno == EINTR { continue }
                NSLog("SONGGUO_RPR poll errno=%d", errno)
                return
            }
            for i in 0..<2 {
                let re = fds[i].revents
                if re == 0 { continue }
                if (re & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) == 0 { continue }
                if i == 0 && !clientOpen { continue }
                if i == 1 && !upOpen { continue }
                let from = i == 0 ? client : up
                let to = i == 0 ? up : client
                let n = recv(from, &buffer, buffer.count, 0)
                if n > 0 {
                    if i == 0 { c2u += n } else { u2c += n }
                    if !loggedFirst {
                        loggedFirst = true
                        let hex = buffer.prefix(12).map { String(format: "%02x", $0) }.joined()
                        NSLog("SONGGUO_RPR first bytes dir=%@ n=%d hex=%@", i == 0 ? "C2U" : "U2C", n, hex)
                    }
                    var sent = 0
                    while sent < n {
                        let w = send(to, &buffer[sent], n - sent, 0)
                        if w <= 0 {
                            if w < 0 && errno == EINTR { continue }
                            NSLog("SONGGUO_RPR write failed dir=%@ errno=%d", i == 0 ? "C2U" : "U2C", errno)
                            return
                        }
                        sent += w
                    }
                } else if n == 0 {
                    NSLog("SONGGUO_RPR eof dir=%@ total c2u=%d u2c=%d", i == 0 ? "C2U" : "U2C", c2u, u2c)
                    if i == 0 {
                        clientOpen = false
                        shutdown(up, SHUT_WR)
                    } else {
                        upOpen = false
                        shutdown(client, SHUT_WR)
                    }
                } else {
                    if errno == EINTR { continue }
                    NSLog("SONGGUO_RPR read failed dir=%@ errno=%d", i == 0 ? "C2U" : "U2C", errno)
                    return
                }
            }
        }
    }
}
