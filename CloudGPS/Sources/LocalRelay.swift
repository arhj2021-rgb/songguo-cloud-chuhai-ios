import Foundation

/// 本机回环中继：监听 127.0.0.1 临时端口，把每条连接通过 Karing 的本地 SOCKS5 端口
/// （默认 3065「全直连」）转发到 10.7.0.1:49152。
///
/// 为什么需要：iOS lockdown 只允许在连 Wi‑Fi（本地网络接口存在）时，App 直接向
/// 10.7.0.1:49152 新建连接；纯 5G 冷启动直接 socket 会被拒绝。但 Karing 的
/// Network Extension 进程发起的出站连接仍可到达 10.7.0.1:49152，所以让
/// `tunnel_create_rppairing` 连接本中继，再由 Karing 本地代理转发。
final class LocalRelay {
    static let shared = LocalRelay()

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var relayPort: UInt16 = 0
    private var running = false
    private var events: [String] = []

    var lastEvent: String {
        lock.lock()
        defer { lock.unlock() }
        return events.suffix(6).joined(separator: " → ")
    }

    private func mark(_ event: String) {
        NSLog("[SongguoRelay] \(event)")
        lock.lock()
        events.append(event)
        if events.count > 30 { events.removeFirst(events.count - 30) }
        lock.unlock()
    }

    private let proxyPorts: [UInt16] = [1082]
    private let targetHost = "10.9.0.254"
    private let targetPort: UInt16 = 49152
    static let listenPort: UInt16 = 49777

    private init() {}

    /// 启动（或复用）本地中继，返回本机监听地址。
    func ensureStarted() -> (host: String, port: UInt16)? {
        lock.lock()
        defer { lock.unlock() }
        if listenFD >= 0 { return ("127.0.0.1", relayPort) }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.listenPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 16) == 0 else {
            close(fd)
            return nil
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            return nil
        }

        listenFD = fd
        relayPort = UInt16(bigEndian: bound.sin_port)
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
        return ("127.0.0.1", relayPort)
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let fd = listenFD
            let active = running
            lock.unlock()
            guard active, fd >= 0 else { return }

            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &peerLen)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.serve(client: client)
            }
        }
    }

    private func serve(client: Int32) {
        mark("接入")
        guard let upstream = connectViaKaring() else {
            mark("无代理")
            close(client)
            return
        }
        mark("已连")
        var noSig: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(upstream, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        relay(client: client, upstream: upstream)
        mark("结束")
        close(client)
        close(upstream)
    }

    /// 依次尝试 Karing 的本地 SOCKS5 端口，返回一条已经 CONNECT 到 10.7.0.1:49152 的 socket。
    private func connectViaKaring() -> Int32? {
        for proxyPort in proxyPorts {
            mark("试\(proxyPort)")
            if let fd = connectSocks5(proxyPort: proxyPort) {
                mark("\(proxyPort)✓")
                return fd
            }
            mark("\(proxyPort)✗")
        }
        return nil
    }

    private func connectSocks5(proxyPort: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = proxyPort.bigEndian
        guard inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1 else {
            close(fd)
            return nil
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            close(fd)
            return nil
        }

        let greeting: [UInt8] = [0x05, 0x01, 0x00]
        let gSent = greeting.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard gSent == 3 else { close(fd); return nil }
        var gReply = [UInt8](repeating: 0, count: 2)
        guard recv(fd, &gReply, 2, MSG_WAITALL) == 2, gReply[0] == 0x05, gReply[1] == 0x00 else {
            close(fd)
            return nil
        }

        var req: [UInt8] = [0x05, 0x01, 0x00, 0x01]
        var ip = in_addr()
        guard inet_pton(AF_INET, targetHost, &ip) == 1 else { close(fd); return nil }
        withUnsafeBytes(of: &ip) { req.append(contentsOf: $0) }
        req.append(UInt8(targetPort >> 8))
        req.append(UInt8(targetPort & 0xff))
        let sSent = req.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sSent == req.count else { close(fd); return nil }

        var head = [UInt8](repeating: 0, count: 4)
        guard recv(fd, &head, 4, MSG_WAITALL) == 4, head[0] == 0x05, head[1] == 0x00 else {
            close(fd)
            return nil
        }
        var extra = 0
        switch head[3] {
        case 0x01: extra = 4 + 2
        case 0x04: extra = 16 + 2
        case 0x03:
            var len: UInt8 = 0
            guard recv(fd, &len, 1, MSG_WAITALL) == 1 else { close(fd); return nil }
            extra = Int(len) + 2
        default: extra = 0
        }
        if extra > 0 {
            var junk = [UInt8](repeating: 0, count: extra)
            guard recv(fd, &junk, extra, MSG_WAITALL) == extra else { close(fd); return nil }
        }

        // 握手完成后去掉超时，RPPairing 长连接会长时间空闲。
        var zero = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func relay(client: Int32, upstream: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16384)
        var clientReadOpen = true
        var upstreamReadOpen = true
        var clientBytes = 0
        var upstreamBytes = 0
        var loggedC2U = false
        var loggedU2C = false

        while clientReadOpen || upstreamReadOpen {
            var fds = [
                pollfd(fd: client, events: Int16(POLLIN), revents: 0),
                pollfd(fd: upstream, events: Int16(POLLIN), revents: 0)
            ]
            let pr = poll(&fds, 2, -1)
            if pr < 0 {
                if errno == EINTR { continue }
                mark("poll错\(errno)")
                return
            }
            for i in 0..<2 {
                let revents = fds[i].revents
                if revents == 0 { continue }
                if (revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) == 0 { continue }

                if i == 0 && !clientReadOpen { continue }
                if i == 1 && !upstreamReadOpen { continue }

                let src = i == 0 ? client : upstream
                let dst = i == 0 ? upstream : client
                let n = recv(src, &buffer, buffer.count, 0)
                if n > 0 {
                    if i == 0 {
                        clientBytes += n
                        if !loggedC2U {
                            loggedC2U = true
                            mark("C→U\(n)[\(buffer.prefix(6).map { String(format: "%02x", $0) }.joined())]")
                        }
                    } else {
                        upstreamBytes += n
                        if !loggedU2C {
                            loggedU2C = true
                            mark("U→C\(n)[\(buffer.prefix(6).map { String(format: "%02x", $0) }.joined())]")
                        }
                    }
                    var sent = 0
                    while sent < n {
                        let w = send(dst, &buffer[sent], n - sent, 0)
                        if w <= 0 {
                            mark("写\(i == 0 ? "上游" : "客户端")败\(errno)")
                            return
                        }
                        sent += w
                    }
                } else if n == 0 {
                    if i == 0 {
                        mark("客EOF\(clientBytes)/\(upstreamBytes)")
                        clientReadOpen = false
                        shutdown(upstream, SHUT_WR)
                    } else {
                        mark("上EOF\(clientBytes)/\(upstreamBytes)")
                        upstreamReadOpen = false
                        shutdown(client, SHUT_WR)
                    }
                } else {
                    if errno == EINTR { continue }
                    mark("读\(i == 0 ? "客户端" : "上游")错\(errno)")
                    return
                }
            }
        }
    }
}