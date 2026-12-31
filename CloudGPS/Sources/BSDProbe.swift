import Foundation
import Darwin

/// 临时诊断：比较 Network.framework 与普通 BSD socket 经 Shadowrocket TUN 的握手差异，
/// 并验证能否用非回环源地址直接连到只监听本机 49152 的 remotepairingd。
final class BSDProbe: @unchecked Sendable {
    static let shared = BSDProbe()
    private let queue = DispatchQueue(label: "songguo.bsdprobe")
    private var listenFD: Int32 = -1

    private init() {}

    func run() {
        queue.async { [weak self] in
            guard let self else { return }
            self.startListener()
            self.testConnect(name: "direct127", src: nil, dst: "127.0.0.1", port: 49152, timeout: 1.5)
            self.testConnect(name: "src109_127", src: "10.9.0.1", dst: "127.0.0.1", port: 49152, timeout: 1.5)
            self.testConnect(name: "srcWifi_127", src: "192.168.0.110", dst: "127.0.0.1", port: 49152, timeout: 1.5)
            self.testConnect(name: "src109_107", src: "10.9.0.1", dst: "10.7.0.1", port: 49152, timeout: 3.0)
            Thread.sleep(forTimeInterval: 0.5)
            self.dialEcho()
        }
    }

    private func startListener() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("SONGGUO_BSDP listener socket failed errno=%d", errno)
            return
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(49501).bigEndian
        addr.sin_addr.s_addr = 0
        let br = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard br == 0, listen(fd, 8) == 0 else {
            NSLog("SONGGUO_BSDP listen failed errno=%d", errno)
            close(fd)
            return
        }
        listenFD = fd
        NSLog("SONGGUO_BSDP listening 0.0.0.0:49501")
        let t = Thread { [weak self] in self?.acceptLoop(fd) }
        t.name = "songguo.bsdprobe.accept"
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
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            var buf = [CChar](repeating: 0, count: 64)
            var n = 0
            _ = inet_ntop(AF_INET, &peer.sin_addr, &buf, socklen_t(buf.count))
            let ip = String(cString: buf)
            let port = Int(UInt16(bigEndian: peer.sin_port))
            NSLog("SONGGUO_BSDP accepted peer=%@:%d", ip, port)
            var data = [UInt8](repeating: 0, count: 32)
            let r = recv(c, &data, data.count, 0)
            n = r
            NSLog("SONGGUO_BSDP accepted recv=%d", n)
            close(c)
        }
    }

    private func testConnect(name: String, src: String?, dst: String, port: UInt16, timeout: Double) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("SONGGUO_BSDP %@ socket failed", name)
            return
        }
        defer { close(fd) }
        if let src {
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = 0
            inet_pton(AF_INET, src, &sa.sin_addr)
            let br = withUnsafePointer(to: &sa) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if br != 0 {
                NSLog("SONGGUO_BSDP %@ bind(%@) failed errno=%d", name, src, errno)
                return
            }
        }
        var da = sockaddr_in()
        da.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        da.sin_family = sa_family_t(AF_INET)
        da.sin_port = port.bigEndian
        inet_pton(AF_INET, dst, &da.sin_addr)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let cr = withUnsafePointer(to: &da) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if cr == 0 {
            NSLog("SONGGUO_BSDP %@ connected immediately", name)
            return
        }
        let e = errno
        guard e == EINPROGRESS else {
            NSLog("SONGGUO_BSDP %@ connect failed errno=%d", name, e)
            return
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, Int32(timeout * 1000))
        if pr <= 0 {
            NSLog("SONGGUO_BSDP %@ timeout poll=%d errno=%d", name, pr, errno)
            return
        }
        var soErr: Int32 = 0
        var slen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &slen)
        if soErr == 0 {
            NSLog("SONGGUO_BSDP %@ connected", name)
        } else {
            NSLog("SONGGUO_BSDP %@ connect error soErr=%d", name, soErr)
        }
    }

    private func dialEcho() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var da = sockaddr_in()
        da.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        da.sin_family = sa_family_t(AF_INET)
        da.sin_port = in_port_t(49501).bigEndian
        inet_pton(AF_INET, "10.7.0.1", &da.sin_addr)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let cr = withUnsafePointer(to: &da) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if cr == 0 {
            NSLog("SONGGUO_BSDP dialEcho connected immediately")
            return
        }
        let e = errno
        guard e == EINPROGRESS else {
            NSLog("SONGGUO_BSDP dialEcho connect failed errno=%d", e)
            return
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pr = poll(&pfd, 1, 3000)
        if pr <= 0 {
            NSLog("SONGGUO_BSDP dialEcho timeout poll=%d errno=%d", pr, errno)
            return
        }
        var soErr: Int32 = 0
        var slen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &slen)
        NSLog("SONGGUO_BSDP dialEcho result soErr=%d", soErr)
        guard soErr == 0 else { return }
        let msg: [UInt8] = [0x70, 0x69, 0x6e, 0x67]
        _ = msg.withUnsafeBytes { send(fd, $0.baseAddress, msg.count, 0) }
        Thread.sleep(forTimeInterval: 0.3)
    }
}
