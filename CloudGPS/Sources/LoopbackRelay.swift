import Foundation
import Darwin

/// 本机回环中继：RPPairing 客户端只拿到 127.0.0.1:49777；
/// 中继把连接源地址绑定到手机当前蜂窝/Wi‑Fi 网卡 IP 后再连 127.0.0.1:49152，
/// 让 remotepairingd 看到的是非回环来源地址，避免被它直接 RST。
final class LoopbackRelay: @unchecked Sendable {
    static let shared = LoopbackRelay()

    private let listenPort: UInt16 = 49777
    private let targetPort: UInt16 = 49152
    private var listenFD: Int32 = -1
    private let stateQueue = DispatchQueue(label: "songguo.loopbackrelay.state")

    private init() {}

    var port: UInt16 { listenPort }

    func startIfNeeded() -> UInt16 {
        stateQueue.sync {
            if listenFD >= 0 { return }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                NSLog("SONGGUO_RELAY socket failed errno=%d", errno)
                return
            }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = listenPort.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            let br = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard br == 0, listen(fd, 8) == 0 else {
                NSLog("SONGGUO_RELAY bind/listen failed errno=%d", errno)
                close(fd)
                return
            }
            listenFD = fd
            NSLog("SONGGUO_RELAY listening 127.0.0.1:%d", listenPort)
            let t = Thread { [weak self] in self?.acceptLoop(fd) }
            t.name = "songguo.loopbackrelay.accept"
            t.start()
        }
        return listenPort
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
                NSLog("SONGGUO_RELAY accept errno=%d", errno)
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            var noSig: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            let t = Thread { [weak self] in self?.handleClient(c) }
            t.name = "songguo.loopbackrelay.conn"
            t.start()
        }
    }

    private func handleClient(_ client: Int32) {
        defer { close(client) }
        guard let localIP = pickLocalIPv4() else {
            NSLog("SONGGUO_RELAY no non-loopback IPv4")
            return
        }
        let up = socket(AF_INET, SOCK_STREAM, 0)
        guard up >= 0 else { return }
        defer { close(up) }
        var noSig: Int32 = 1
        setsockopt(up, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(up, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var src = sockaddr_in()
        src.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        src.sin_family = sa_family_t(AF_INET)
        src.sin_port = 0
        inet_pton(AF_INET, localIP, &src.sin_addr)
        let br = withUnsafePointer(to: &src) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if br != 0 {
            NSLog("SONGGUO_RELAY bind local %@ failed errno=%d", localIP, errno)
            return
        }
        // 强制该连接走 lo0，避免绑了蜂窝/Wi-Fi 源地址后被路由到外网导致超时。
        let ifIndex = if_nametoindex("lo0")
        var boundIf = ifIndex
        let boundRet = setsockopt(up, IPPROTO_IP, IP_BOUND_IF, &boundIf, socklen_t(MemoryLayout<UInt32>.size))
        if boundRet != 0 { NSLog("SONGGUO_RELAY IP_BOUND_IF lo0 failed errno=%d idx=%u", errno, ifIndex) }
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = targetPort.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &dst.sin_addr)
        let cr = withUnsafePointer(to: &dst) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard cr == 0 else {
            NSLog("SONGGUO_RELAY connect from %@ failed errno=%d", localIP, errno)
            return
        }
        NSLog("SONGGUO_RELAY connected src=%@ -> 127.0.0.1:%d", localIP, targetPort)

        let group = DispatchGroup()
        group.enter()
        Thread {
            self.pipe(client, up)
            group.leave()
        }.start()
        group.enter()
        Thread {
            self.pipe(up, client)
            group.leave()
        }.start()
        group.wait()
    }

    private func pipe(_ from: Int32, _ to: Int32) {
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return recv(from, base, raw.count, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            var sent = 0
            while sent < n {
                let w = buf.withUnsafeBytes { raw -> ssize_t in
                    guard let base = raw.baseAddress else { return -1 }
                    return send(to, base.advanced(by: sent), n - sent, 0)
                }
                if w <= 0 {
                    if w < 0 && errno == EINTR { continue }
                    shutdown(from, SHUT_RDWR)
                    shutdown(to, SHUT_RDWR)
                    return
                }
                sent += w
            }
        }
        shutdown(to, SHUT_WR)
    }

    /// 选手机当前非回环 IPv4：优先 Wi‑Fi(en0)，其次蜂窝(pdp_ip*)，再次任意非 lo。
    private func pickLocalIPv4() -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var wifi: String?
        var cell: String?
        var other: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            ptr = cur.pointee.ifa_next
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard rc == 0 else { continue }
            let ip = String(cString: host)
            if name == "en0" { wifi = ip }
            else if name.hasPrefix("pdp_ip") || name.hasPrefix("wwan") { cell = cell ?? ip }
            else { other = other ?? ip }
        }
        return wifi ?? cell ?? other
    }
}