import Foundation
import Darwin
import UIKit

private let songguoEMLogCallback: @convention(c) (Int32, UnsafePointer<CChar>?) -> Bool = { level, message in
    let text = message.map { String(cString: $0) } ?? ""
    NSLog("SONGGUO_EMP_IO lv=%d %@", level, text)
    return true
}

/// 在松果 App 进程内起一个本地 WireGuard 回环服务（127.0.0.1:51820）。
/// Shadowrocket 开启「包含路由 10.7.0.1/32」后会作为自带的 WireGuard EMP 客户端连到这里，
/// 把去往 10.7.0.1 的包交换源/目的 IP 后原样送回本机协议栈，从而抵达本机 remotepairingd。
/// 服务随 App 启动；App 被划掉后进程退出，重新打开 App 会自动再拉起。
final class EMProxyServer {
    static let shared = EMProxyServer()

    private let bindAddress = "127.0.0.1:51820"
    private(set) var lastReturnCode: Int32?
    private var running = false

    private init() {}

    var isRunning: Bool { running }

    func startIfNeeded() {
        guard !running else { return }
        startUDPProbe()
    }

    /// 临时诊断：不启动 EMProxy，直接占住 UDP 127.0.0.1:51820，记录小火箭 WireGuard 是否有包发进来。
    private func startUDPProbe() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(51820).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let br = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        let err = errno
        NSLog("SONGGUO_UDPPROBE bind=%d errno=%d fd=%d", br, err, fd)
        if br != 0 { close(fd); return }
        running = true
        let t = Thread { [weak self] in self?.udpProbeLoop(fd) }
        t.name = "songguo.udpprobe"
        t.start()
        lastReturnCode = 0
    }

    private func udpProbeLoop(_ fd: Int32) {
        while true {
            var buf = [UInt8](repeating: 0, count: 2048)
            var peer = sockaddr_in()
            var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &peer) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                        recvfrom(fd, base, raw.count, 0, sp, &plen)
                    }
                }
            }
            if n <= 0 { continue }
            let hex = buf.prefix(min(Int(n), 16)).map { String(format: "%02x", $0) }.joined()
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            _ = withUnsafePointer(to: &peer) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    getnameinfo(sp, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                }
            }
            let port = Int(UInt16(bigEndian: peer.sin_port))
            NSLog("SONGGUO_UDPPROBE recv n=%d from=%@:%d hex=%@", n, String(cString: host), port, hex)
        }
    }

    /// 临时自检：确认 EMProxy 是否真的绑住 UDP 127.0.0.1:51820、garbage 包是否被 ICMP 拒绝，
    /// 以及 App 直连 127.0.0.1:49152 是否被拒。结果只写 NSLog，不改变业务逻辑。
    func probeSockets() {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(51820).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        // 1) 尝试自己 bind 同一端口：EADDRINUSE(48) 说明 EMProxy 线程确实占着端口。
        let bfd = socket(AF_INET, SOCK_DGRAM, 0)
        var bindRet: Int32 = -99
        var bindErr: Int32 = 0
        if bfd >= 0 {
            bindRet = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(bfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            bindErr = errno
            close(bfd)
        }

        // 2) 已连接 UDP 发垃圾包：能收到 ICMP port unreachable => recv=-1 errno=61；有监听则超时 errno=35。
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var sendRet: Int32 = -99
        var recvRet: Int32 = -99
        var recvErr: Int32 = 0
        if fd >= 0 {
            var tv = timeval(tv_sec: 0, tv_usec: 250_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            var probe = [UInt8](repeating: 0x5A, count: 32)
            sendRet = probe.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return Int32(send(fd, base, raw.count, 0))
            }
            var buf = [UInt8](repeating: 0, count: 64)
            recvRet = buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return Int32(recv(fd, base, raw.count, 0))
            }
            recvErr = errno
            close(fd)
        }

        // 3) 直接 TCP 连 127.0.0.1:49152（非阻塞 + 300ms 等待）
        let tfd = socket(AF_INET, SOCK_STREAM, 0)
        var tcpRet: Int32 = -99
        var tcpErr: Int32 = 0
        var tcpSoErr: Int32 = 0
        if tfd >= 0 {
            var taddr = sockaddr_in()
            taddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            taddr.sin_family = sa_family_t(AF_INET)
            taddr.sin_port = in_port_t(49152).bigEndian
            inet_pton(AF_INET, "127.0.0.1", &taddr.sin_addr)
            let flags = fcntl(tfd, F_GETFL, 0)
            _ = fcntl(tfd, F_SETFL, flags | O_NONBLOCK)
            tcpRet = withUnsafePointer(to: &taddr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(tfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            tcpErr = errno
            if tcpRet != 0 && tcpErr == EINPROGRESS {
                usleep(150_000)
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(tfd, SOL_SOCKET, SO_ERROR, &tcpSoErr, &len)
                var peer = sockaddr_in()
                var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let pr = withUnsafeMutablePointer(to: &peer) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(tfd, $0, &plen) }
                }
                if pr != 0 && tcpSoErr == 0 { tcpSoErr = -2 }
            }
            close(tfd)
        }

        NSLog("SONGGUO_EMP_DIAG bind=%d bindErrno=%d send=%d recv=%d recvErrno=%d tcp49152=%d tcpErrno=%d tcpSoErr=%d",
              bindRet, bindErr, sendRet, recvRet, recvErr, tcpRet, tcpErr, tcpSoErr)
    }

    func stop() {
        guard running else { return }
        let code = stop_emotional_damage()
        running = false
        NSLog("SONGGUO_EMP stop ret=%d", code)
    }
}
