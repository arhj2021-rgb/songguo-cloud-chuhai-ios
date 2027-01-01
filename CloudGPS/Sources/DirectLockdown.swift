import Darwin
import Foundation
import IDevice

/// 免 VPN 的本机 lockdownd 直连通道（iOS 26.4+ / 27）。
///
/// 思路来自 zhosix/ldprobe 公开的技术说明，Swift 结构参考了 MIT 许可的
/// soci-art/3uFPSync-iOS `DirectLockdownTransport` / `DirectTunnel` 实现：
/// 用 AF_INET6 双栈 socket，绑定 lo0 绕过沙盒对 62078 的限制，目标写成本机
/// Wi-Fi（en*）或个人热点桥（bridge*）的 IPv4 映射地址，让 lockdownd 看到的
/// 来源是真实网卡地址而不是 127.0.0.1。之后用 classic lockdown 配对记录建立
/// 会话，拉起 CoreDeviceProxy 拿到 RSD adapter + handshake，后续 DVT 改定位
/// 与原来的 RPPairing 路线完全一致。
enum DirectLockdownTransport {
    static let lockdownPort: UInt16 = 62078

    struct Candidate: Equatable {
        let name: String
        let ip: String
        var role: String {
            if name == "emproxy" { return "小火箭回环" }
            if name.hasPrefix("losrc") { return "隧道源地址直连" }
            if name.hasPrefix("bridge") { return "个人热点" }
            if name.hasPrefix("utun") { return "小火箭隧道" }
            if name.hasPrefix("pdp") { return "蜂窝网络" }
            if name == "lo0" { return "本机回环" }
            return "Wi-Fi"
        }
    }

    private static let cacheLock = NSLock()
    private static var cached: [Candidate] = []
    private static var cacheDate = Date.distantPast

    static func candidates() -> [Candidate] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if Date().timeIntervalSince(cacheDate) < 1.5 { return cached }
        let fresh = discover()
        cached = fresh
        cacheDate = Date()
        return fresh
    }

    private static func discover() -> [Candidate] {
        var found: [(name: String, ip: String)] = []
        var foundV6: [(name: String, ip: String)] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let entry = pointer.pointee
            defer { cursor = entry.ifa_next }

            guard let addr = entry.ifa_addr else { continue }
            let name = String(cString: entry.ifa_name)
            if addr.pointee.sa_family == sa_family_t(AF_INET6) {
                // awdl0 / llw0 是常开的非点对点无线接口，带 IPv6 链路本地地址。
                // 纯 5G 下它可能成为除个人热点外唯一可用的非点对点接口。
                // 个人热点打开后 bridge100 也可能带链路本地 IPv6，一并作为原生 IPv6 候选。
                guard name == "awdl0" || name == "llw0" || name.hasPrefix("bridge") else { continue }
                let flags = entry.ifa_flags
                guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
                var sin6 = sockaddr_in6()
                withUnsafeMutableBytes(of: &sin6) { dst in
                    let length = min(Int(addr.pointee.sa_len), dst.count)
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: UnsafeRawPointer(addr), count: length))
                }
                var raw = sin6.sin6_addr
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &raw, &text, socklen_t(text.count)) != nil else { continue }
                let ip = String(cString: text)
                if ip.lowercased().hasPrefix("fe80:") {
                    foundV6.append((name, ip))
                }
                continue
            }
            guard addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let isOnLink = (name.hasPrefix("en") || name.hasPrefix("bridge")) && !name.hasPrefix("ap")
            // 5G 场景没有 Wi-Fi：小火箭开启时 utun* 有本机 IPv4，纯蜂窝走 pdp_ip0。
            // 这两类接口都是点对点接口，单独放开 IFF_POINTOPOINT 过滤做候选兜底。
            let isFallback = name.hasPrefix("utun") || name.hasPrefix("pdp")
            // 最后再试一次本机回环，确认纯 5G 下沙盒是否放行 127.0.0.1:62078。
            let isLoopback = name == "lo0"
            guard isOnLink || isFallback || isLoopback else { continue }
            let flags = entry.ifa_flags
            guard flags & UInt32(IFF_UP) != 0 else { continue }
            if flags & UInt32(IFF_LOOPBACK) != 0 && !isLoopback { continue }
            if isOnLink && flags & UInt32(IFF_POINTOPOINT) != 0 { continue }

            var sin = sockaddr_in()
            withUnsafeMutableBytes(of: &sin) { dst in
                let length = min(Int(addr.pointee.sa_len), dst.count)
                dst.copyBytes(from: UnsafeRawBufferPointer(start: UnsafeRawPointer(addr), count: length))
            }
            var raw = sin.sin_addr
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &raw, &text, socklen_t(text.count)) != nil else { continue }
            let ip = String(cString: text)
            if isLoopback {
                guard ip == "127.0.0.1" else { continue }
            } else {
                guard !ip.hasPrefix("127."), !ip.hasPrefix("169.254."), ip != "0.0.0.0" else { continue }
            }
            found.append((name, ip))
        }

        let wifi = found.filter { $0.name.hasPrefix("en") }
        let hotspot = found.filter { $0.name.hasPrefix("bridge") }
        let vpn = found.filter { $0.name.hasPrefix("utun") }
        let cellular = found.filter { $0.name.hasPrefix("pdp") }
        let loopback = found.filter { $0.name == "lo0" }
        var ordered: [(name: String, ip: String)] = []
        // 小火箭在线时优先走 App 内 EMProxy 回环：这条链路只走本地 VPN 隧道，
        // 不绑定 Wi-Fi 或个人热点 bridge100，离开 Wi-Fi / 锁屏后热点自动关闭也不会掉线。
        if let v = vpn.first {
            ordered.append((name: "emproxy", ip: "10.7.0.1"))
            ordered.append((name: "losrc-utun", ip: v.ip))
        }
        ordered += wifi.filter { $0.name == "en0" }
            + wifi.filter { $0.name != "en0" }
        // ldprobe 验证过：个人热点 bridge100 用「AF_INET6 映射源地址 ::ffff:172.20.10.1 + 目标 ::ffff:0.0.0.0 + IPV6_BOUND_IF(lo0)」
        // 可以稳定连上本机 lockdownd，所以热点场景首选 zero；ld 仅作后备。
        for item in hotspot {
            ordered.append((name: "hotspotzero-\(item.name)", ip: item.ip))
            ordered.append((name: "hotspotld-\(item.name)", ip: item.ip))
        }
        ordered += hotspot
        for item in hotspot {
            ordered.append((name: "bridge4-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge4if-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge4b-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6b-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6if-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6ifb-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6v4if-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6v4ifb-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6-\(item.name)", ip: item.ip))
            ordered.append((name: "bridge6pkt-\(item.name)", ip: item.ip))
        }
        let bridgeV6 = foundV6.filter { $0.name.hasPrefix("bridge") }
        for item in bridgeV6 {
            ordered.append((name: "bridge6ll-\(item.name)", ip: item.ip))
        }
        // 纯 5G 没有热点时的尝试：awdl0 / llw0 链路本地 IPv6（非点对点、非回环）。
        let awdlV6 = foundV6.filter { $0.name == "awdl0" } + foundV6.filter { $0.name != "awdl0" }
        for item in awdlV6 {
            ordered.append((name: "awdl6-\(item.name)", ip: item.ip))
            ordered.append((name: "awdl6lo-\(item.name)", ip: item.ip))
            ordered.append((name: "awdl6if-\(item.name)", ip: item.ip))
        }
        // 纯 5G + 小火箭：utun 是本机唯一非回环 IPv4 接口（pdp_ip0 也是本机接口）。
        // 用 ldprobe 的 dual-stack + lo0 绑定技巧绕过沙盒对 62078 的限制，并把源地址
        // 显式绑定为 utun / pdp 的本机地址，目标写 127.0.0.1，让 lockdownd 看到
        // 10.9.0.1 或 10.77.112.226 这样的真实本机来源，而不是回环或虚构地址。
        if let c = cellular.first {
            ordered.append((name: "losrc-pdp", ip: c.ip))
        }
        // 127.0.0.1 会被沙盒按回环规则拦住；目标写 0.0.0.0 同样落到本机 lockdownd，
        // 但能绕过 62078 的 loopback 沙盒判断（ldprobe 同款技巧）。
        if let v = vpn.first {
            ordered.append((name: "losrc-utun-any", ip: v.ip))
        }
        if let c = cellular.first {
            ordered.append((name: "losrc-pdp-any", ip: c.ip))
        }
        // 小火箭 + EMProxy 回环已在上方优先加入；这里只保留接口直连兜底。
        ordered += vpn + cellular + loopback
        return ordered.map { Candidate(name: $0.name, ip: $0.ip) }
    }

    static var isAvailable: Bool { !candidates().isEmpty }

    static func invalidateCache() {
        cacheLock.lock()
        cacheDate = Date.distantPast
        cacheLock.unlock()
    }

    /// 打开到本机 port 的直连 socket（调用方负责 close）。
    static func openSocket(from candidate: Candidate,
                           port: UInt16 = lockdownPort,
                           timeoutMs: Int32 = 2500,
                           log: @escaping (String) -> Void) -> Int32? {
        if candidate.name.hasPrefix("bridge6ll-") {
            let ifName = String(candidate.name.dropFirst("bridge6ll-".count))
            return openLinkLocalV6Socket(label: candidate.name, interface: ifName, ip: candidate.ip,
                                         mode: "if", port: port, timeoutMs: 1500, log: log)
        }
        if candidate.name.hasPrefix("hotspotld-") || candidate.name.hasPrefix("hotspotzero-") {
            let mode = candidate.name.hasPrefix("hotspotzero-") ? "zero" : "ld"
            return openHotspotLo0Socket(label: candidate.name, ip: candidate.ip, mode: mode,
                                        port: port, timeoutMs: max(timeoutMs, 2500), log: log)
        }
        if candidate.name.hasPrefix("bridge4") || candidate.name.hasPrefix("bridge6") {
            let ipv6 = candidate.name.hasPrefix("bridge6")
            let mode: String
            let ifName: String
            if candidate.name.hasPrefix("bridge6pkt-") {
                mode = "pkt"
                ifName = String(candidate.name.dropFirst("bridge6pkt-".count))
            } else if candidate.name.hasPrefix("bridge6b-") {
                mode = "bind"
                ifName = String(candidate.name.dropFirst("bridge6b-".count))
            } else if candidate.name.hasPrefix("bridge6if-") {
                mode = "if"
                ifName = String(candidate.name.dropFirst("bridge6if-".count))
            } else if candidate.name.hasPrefix("bridge6ifb-") {
                mode = "ifbind"
                ifName = String(candidate.name.dropFirst("bridge6ifb-".count))
            } else if candidate.name.hasPrefix("bridge6v4ifb-") {
                mode = "v4ifbind"
                ifName = String(candidate.name.dropFirst("bridge6v4ifb-".count))
            } else if candidate.name.hasPrefix("bridge6v4if-") {
                mode = "v4if"
                ifName = String(candidate.name.dropFirst("bridge6v4if-".count))
            } else if candidate.name.hasPrefix("bridge6-") {
                mode = "plain"
                ifName = String(candidate.name.dropFirst("bridge6-".count))
            } else if candidate.name.hasPrefix("bridge4if-") {
                mode = "v4if"
                ifName = String(candidate.name.dropFirst("bridge4if-".count))
            } else if candidate.name.hasPrefix("bridge4b-") {
                mode = "v4ifbind"
                ifName = String(candidate.name.dropFirst("bridge4b-".count))
            } else {
                mode = "plain"
                ifName = String(candidate.name.dropFirst("bridge4-".count))
            }
            return openHotspotDirectSocket(label: candidate.name, ip: candidate.ip, ipv6: ipv6,
                                           mode: mode, ifName: ifName,
                                           port: port, timeoutMs: max(timeoutMs, 2500), log: log)
        }
        if candidate.name.hasPrefix("awdl6-") || candidate.name.hasPrefix("awdl6lo-") || candidate.name.hasPrefix("awdl6if-") {
            let mode: String
            let ifName: String
            if candidate.name.hasPrefix("awdl6lo-") {
                mode = "lo"
                ifName = String(candidate.name.dropFirst("awdl6lo-".count))
            } else if candidate.name.hasPrefix("awdl6if-") {
                mode = "if"
                ifName = String(candidate.name.dropFirst("awdl6if-".count))
            } else {
                mode = "plain"
                ifName = String(candidate.name.dropFirst("awdl6-".count))
            }
            return openLinkLocalV6Socket(label: candidate.name, interface: ifName, ip: candidate.ip, mode: mode, port: port, timeoutMs: 1500, log: log)
        }
        if candidate.name == "emproxy" {
            return openEMProxySocket(ip: candidate.ip, port: port, timeoutMs: max(timeoutMs, 4000), log: log)
        }
        if candidate.name.hasPrefix("losrc") {
            let destination = candidate.name.hasSuffix("-any") ? "0.0.0.0" : "127.0.0.1"
            return openLoopbackSourceSocket(sourceIP: candidate.ip, destination: destination, name: candidate.name, port: port, timeoutMs: max(timeoutMs, 2500), log: log)
        }
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("直连 socket(AF_INET6) 失败 errno=\(errno)")
            return nil
        }
        var ok = false
        defer { if !ok { close(fd) } }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var v6only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            log("直连 socket IPV6_V6ONLY 失败 errno=\(errno)")
            return nil
        }

        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0,
              setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            log("直连 socket IPV6_BOUND_IF(lo0) 失败 errno=\(errno)")
            return nil
        }

        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = port.bigEndian
        let mapped = "::ffff:\(candidate.ip)"
        guard mapped.withCString({ inet_pton(AF_INET6, $0, &dest.sin6_addr) }) == 1 else { return nil }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &dest) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                log("直连 socket connect \(candidate.name) \(candidate.ip):\(port) 失败 errno=\(error)")
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else {
                log("直连 socket poll 超时 \(candidate.name) \(candidate.ip):\(port) errno=\(errno)")
                return nil
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                log("直连 socket SO_ERROR=\(soError) \(candidate.name) \(candidate.ip):\(port)")
                return nil
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var local = sockaddr_in6()
        var localLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let grc = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &localLen) }
        }
        if grc == 0 {
            var raw = local.sin6_addr
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &raw, &text, socklen_t(text.count)) != nil {
                log("直连 socket 本地源 \(String(cString: text)) \(candidate.name) \(candidate.ip):\(port)")
            }
        }
        var rtv = timeval(tv_sec: 8, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        ok = true
        log("直连 socket 已连接 \(candidate.name) \(candidate.ip):\(port) fd=\(fd)")
        return fd
    }

    /// ldprobe 在热点 bridge100 上验证过的两种组合（必须同时 IPV6_BOUND_IF(lo0)）：
    /// ld  ：目标 ::ffff:<bridge IP>，不绑源地址（由内核选热点地址）。
    /// zero：目标 ::ffff:0.0.0.0，源地址绑成 ::ffff:<bridge IP>。
    private static func openHotspotLo0Socket(label: String, ip: String, mode: String,
                                             port: UInt16, timeoutMs: Int32,
                                             log: @escaping (String) -> Void) -> Int32? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("热点LD socket 创建失败 label=\(label) errno=\(errno)")
            return nil
        }
        var ok = false
        defer { if !ok { close(fd) } }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var v6only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            log("热点LD IPV6_V6ONLY 失败 label=\(label) errno=\(errno)")
            return nil
        }
        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0,
              setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            log("热点LD BOUND_IF(lo0) 失败 label=\(label) errno=\(errno)")
            return nil
        }
        if mode == "zero" {
            var src = sockaddr_in6()
            src.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            src.sin6_family = sa_family_t(AF_INET6)
            let mappedSrc = "::ffff:\(ip)"
            guard mappedSrc.withCString({ inet_pton(AF_INET6, $0, &src.sin6_addr) }) == 1 else { return nil }
            let brc = withUnsafePointer(to: &src) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            log("热点LD bind source label=\(label) ip=\(ip) rc=\(brc) errno=\(errno)")
            if brc != 0 { return nil }
        }
        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = port.bigEndian
        let target = mode == "zero" ? "::ffff:0.0.0.0" : "::ffff:\(ip)"
        guard target.withCString({ inet_pton(AF_INET6, $0, &dest.sin6_addr) }) == 1 else { return nil }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &dest) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                log("热点LD connect 失败 label=\(label) target=\(target) errno=\(error)")
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else {
                log("热点LD poll 超时 label=\(label) target=\(target) errno=\(errno)")
                return nil
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                log("热点LD SO_ERROR=\(soError) label=\(label) target=\(target)")
                return nil
            }
        }
        var local = sockaddr_in6()
        var localLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let grc = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &localLen) }
        }
        if grc == 0 {
            var raw = local.sin6_addr
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &raw, &text, socklen_t(text.count)) != nil {
                log("热点LD 本地源 \(String(cString: text)) label=\(label) target=\(target)")
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var rtv = timeval(tv_sec: 8, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
        ok = true
        log("热点LD 已连接 label=\(label) target=\(target) fd=\(fd)")
        return fd
    }

    /// 个人热点 bridge100 直连：不做 lo0 绑定，直接用 AF_INET/AF_INET6 连接自身地址。
    /// mode: plain 直接连；bind 先把源地址绑成热点自身地址；if 绑定到热点接口再连。
    private static func openHotspotDirectSocket(label: String, ip: String, ipv6: Bool,
                                                mode: String, ifName: String,
                                                port: UInt16, timeoutMs: Int32,
                                                log: @escaping (String) -> Void) -> Int32? {
        let family = ipv6 ? AF_INET6 : AF_INET
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("热点直连 socket 创建失败 label=\(label) errno=\(errno)")
            return nil
        }
        var ok = false
        defer { if !ok { close(fd) } }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        // IPV6_BOUND_IF 对 v4-mapped 地址不生效（仍走小火箭 utun 拿到 10.9.0.1），
        // 改用 IPv4 层的 IP_BOUND_IF(25) 把路由强制压到 bridge100。
        if mode == "v4if" || mode == "v4ifbind" {
            var index = if_nametoindex(ifName)
            let optIPBoundIf: Int32 = 25
            guard index != 0,
                  setsockopt(fd, IPPROTO_IP, optIPBoundIf, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                log("热点直连 IP_BOUND_IF(\(ifName)) 失败 label=\(label) errno=\(errno)")
                return nil
            }
            log("热点直连 IP_BOUND_IF(\(ifName)) ok label=\(label)")
        }
        if mode == "pkt" {
            let index = if_nametoindex(ifName)
            struct SGIn6Pktinfo { var ipi6_addr: in6_addr = in6_addr(); var ipi6_ifindex: UInt32 = 0 }
            var pkt = SGIn6Pktinfo()
            pkt.ipi6_ifindex = index
            let mappedSrc = "::ffff:\(ip)"
            _ = mappedSrc.withCString { inet_pton(AF_INET6, $0, &pkt.ipi6_addr) }
            let pktOpt: Int32 = 46
            let prc = setsockopt(fd, IPPROTO_IPV6, pktOpt, &pkt, socklen_t(MemoryLayout<SGIn6Pktinfo>.size))
            log("热点直连 PKTINFO(\(ifName)) rc=\(prc) errno=\(errno) label=\(label)")
            if prc != 0 || index == 0 { return nil }
        }
        var rc: Int32 = -1
        if ipv6 {
            var v6only: Int32 = 0
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))
            if mode == "if" || mode == "ifbind" {
                var index = if_nametoindex(ifName)
                guard index != 0,
                      setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                    log("热点直连 BOUND_IF(\(ifName)) 失败 label=\(label) errno=\(errno)")
                    return nil
                }
                log("热点直连 BOUND_IF(\(ifName)) ok label=\(label)")
            }
            if mode == "bind" || mode == "v4ifbind" || mode == "ifbind" {
                var src = sockaddr_in6()
                src.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                src.sin6_family = sa_family_t(AF_INET6)
                src.sin6_port = 0
                let mappedSrc = "::ffff:\(ip)"
                guard mappedSrc.withCString({ inet_pton(AF_INET6, $0, &src.sin6_addr) }) == 1 else { return nil }
                let brc = withUnsafePointer(to: &src) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                log("热点直连 bind source label=\(label) ip=\(ip) rc=\(brc) errno=\(errno)")
                if brc != 0 { return nil }
            }
            var dest = sockaddr_in6()
            dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            dest.sin6_family = sa_family_t(AF_INET6)
            dest.sin6_port = port.bigEndian
            let mapped = "::ffff:\(ip)"
            guard mapped.withCString({ inet_pton(AF_INET6, $0, &dest.sin6_addr) }) == 1 else {
                log("热点直连 地址无效 label=\(label) ip=\(ip)")
                return nil
            }
            rc = withUnsafePointer(to: &dest) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            if mode == "v4ifbind" {
                var src = sockaddr_in()
                src.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                src.sin_family = sa_family_t(AF_INET)
                src.sin_port = 0
                guard ip.withCString({ inet_pton(AF_INET, $0, &src.sin_addr) }) == 1 else { return nil }
                let brc = withUnsafePointer(to: &src) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                log("热点直连 v4 bind source label=\(label) ip=\(ip) rc=\(brc) errno=\(errno)")
                if brc != 0 { return nil }
            }
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = port.bigEndian
            guard ip.withCString({ inet_pton(AF_INET, $0, &dest.sin_addr) }) == 1 else {
                log("热点直连 地址无效 label=\(label) ip=\(ip)")
                return nil
            }
            rc = withUnsafePointer(to: &dest) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                log("热点直连 connect \(label) \(ip):\(port) 失败 errno=\(error)")
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else {
                log("热点直连 poll 超时 \(label) \(ip):\(port) errno=\(errno)")
                return nil
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                log("热点直连 SO_ERROR=\(soError) \(label) \(ip):\(port)")
                return nil
            }
        }
        if ipv6 {
            var local = sockaddr_in6()
            var localLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let grc = withUnsafeMutablePointer(to: &local) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &localLen)
                }
            }
            if grc == 0 {
                var raw = local.sin6_addr
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &raw, &text, socklen_t(text.count)) != nil {
                    log("热点直连 本地源 \(String(cString: text)) port=\(UInt16(bigEndian: local.sin6_port)) label=\(label)")
                }
            }
        } else {
            var local = sockaddr_in()
            var localLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let grc = withUnsafeMutablePointer(to: &local) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &localLen)
                }
            }
            if grc == 0 {
                var raw = local.sin_addr
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &raw, &text, socklen_t(text.count)) != nil {
                    log("热点直连 本地源 \(String(cString: text)) port=\(UInt16(bigEndian: local.sin_port)) label=\(label)")
                }
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        ok = true
        log("热点直连 socket 已连接 \(label) \(ip):\(port) fd=\(fd)")
        return fd
    }

    /// 连接 awdl0 / llw0 自己的链路本地 IPv6 地址，测试 lockdownd 是否接受
    /// 非点对点、非回环的链路本地来源。plain 不绑定接口；lo / if 分别绑定 lo0 / 该接口。
    private static func openLinkLocalV6Socket(label: String,
                                             interface: String,
                                             ip: String,
                                             mode: String,
                                             port: UInt16,
                                             timeoutMs: Int32,
                                             log: @escaping (String) -> Void) -> Int32? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("链本地 socket 创建失败 label=\(label) errno=\(errno)")
            return nil
        }
        var ok = false
        defer { if !ok { close(fd) } }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        if mode != "plain" {
            let bindName = mode == "lo" ? "lo0" : interface
            var index = if_nametoindex(bindName)
            guard index != 0,
                  setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                log("链本地 BOUND_IF(\(bindName)) 失败 label=\(label) errno=\(errno)")
                return nil
            }
        }
        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = port.bigEndian
        let clean = ip.split(separator: "%").first.map(String.init) ?? ip
        guard clean.withCString({ inet_pton(AF_INET6, $0, &dest.sin6_addr) }) == 1 else {
            log("链本地 inet_pton 失败 label=\(label) ip=\(ip)")
            return nil
        }
        dest.sin6_scope_id = if_nametoindex(interface)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &dest) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                log("链本地 connect 失败 label=\(label) ip=\(ip) errno=\(error)")
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else {
                log("链本地 poll 超时 label=\(label) ip=\(ip) errno=\(errno)")
                return nil
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                log("链本地 SO_ERROR=\(soError) label=\(label) ip=\(ip)")
                return nil
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        ok = true
        log("链本地已连接 label=\(label) ip=\(ip):\(port) fd=\(fd)")
        return fd
    }

    /// 普通 socket 连 10.7.0.1:port：被小火箭 TUN 截获后走本地 WireGuard 节点 → EMProxy，
    /// EMProxy 互换源目 IP，将连接以来源 10.7.0.1 投递到本机 127.0.0.1:port。
    private static func openEMProxySocket(ip: String,
                                          port: UInt16,
                                          timeoutMs: Int32,
                                          log: @escaping (String) -> Void) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("EMProxy socket 创建失败 errno=\(errno)")
            return nil
        }
        var ok = false
        defer { if !ok { close(fd) } }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &addr.sin_addr)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                log("EMProxy socket connect \(ip):\(port) 失败 errno=\(error)")
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else {
                log("EMProxy socket poll 超时 \(ip):\(port) errno=\(errno)")
                return nil
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                log("EMProxy socket SO_ERROR=\(soError) \(ip):\(port)")
                return nil
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        ok = true
        log("EMProxy socket 已连接 \(ip):\(port) fd=\(fd)")
        return fd
    }

    /// 以本机 utun / pdp 地址为源，连到 127.0.0.1:port（ldprobe 的 dual-stack + lo0 沙盒绕过）。
    private static func openLoopbackSourceSocket(sourceIP: String,
                                                  destination: String,
                                                  name: String,
                                                  port: UInt16,
                                                  timeoutMs: Int32,
                                                  log: @escaping (String) -> Void) -> Int32? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("源地址直连 socket 创建失败 errno=\(errno)")
            return nil
        }
        var ok = false
        defer { if !ok { close(fd) } }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var v6only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            log("源地址直连 IPV6_V6ONLY 失败 errno=\(errno)")
            return nil
        }
        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0,
              setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            log("源地址直连 IPV6_BOUND_IF(lo0) 失败 errno=\(errno)")
            return nil
        }
        var src = sockaddr_in6()
        src.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        src.sin6_family = sa_family_t(AF_INET6)
        let mappedSource = "::ffff:\(sourceIP)"
        guard mappedSource.withCString({ inet_pton(AF_INET6, $0, &src.sin6_addr) }) == 1 else {
            log("源地址直连无效源地址 \(sourceIP)")
            return nil
        }
        let bindRC = withUnsafePointer(to: &src) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRC == 0 else {
            log("源地址直连 bind \(sourceIP) 失败 errno=\(errno)")
            return nil
        }
        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = port.bigEndian
        let mappedDestination = "::ffff:\(destination)"
        guard mappedDestination.withCString({ inet_pton(AF_INET6, $0, &dest.sin6_addr) }) == 1 else {
            log("源地址直连无效目标 \(destination)")
            return nil
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &dest) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                log("源地址直连 connect \(name) \(sourceIP)->\(destination):\(port) 失败 errno=\(error)")
                return nil
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else {
                log("源地址直连 poll 超时 \(name) \(sourceIP)->\(destination):\(port) errno=\(errno)")
                return nil
            }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                log("源地址直连 SO_ERROR=\(soError) \(name) \(sourceIP)->\(destination):\(port)")
                return nil
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        ok = true
        log("源地址直连已连接 \(name) 源=\(sourceIP) -> \(destination):\(port) fd=\(fd)")
        return fd
    }
}

struct DirectTunnelError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct DirectTunnelHandles {
    let adapter: OpaquePointer
    let handshake: OpaquePointer
    let heartbeat: DirectHeartbeat?
}

/// 通过本机 lockdownd 直连建立 RSD 隧道（不依赖 Shadowrocket / 回环 VPN）。
enum DirectTunnel {
    private static let classicKeys: [String] = [
        "HostID", "SystemBUID", "HostCertificate", "HostPrivateKey",
        "RootCertificate", "RootPrivateKey", "DeviceCertificate",
        "EscrowBag", "WiFiMACAddress"
    ]

    static func looksLikeClassicPairing(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any] else { return false }
        return classicKeys.allSatisfy { dictionary[$0] != nil }
    }

    static func open(classicPairing data: Data,
                     allowHotspotFallback: Bool = true,
                     log: @escaping (String) -> Void) throws -> DirectTunnelHandles {
        let filtered = filteredClassicData(from: data)
        var pairRecord: OpaquePointer?
        let parseError: UnsafeMutablePointer<IdeviceFfiError>? = filtered.withUnsafeBytes { buffer in
            idevice_pairing_file_from_bytes(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                            UInt(filtered.count), &pairRecord)
        }
        if let error = take(parseError, "无法解析 classic lockdown 配对记录") {
            throw error
        }
        guard let pairRecord else {
            throw DirectTunnelError(message: "classic lockdown 配对记录为空")
        }
        defer { idevice_pairing_file_free(pairRecord) }

        var candidates = DirectLockdownTransport.candidates()
        let hasWifi = candidates.contains { $0.name.hasPrefix("en") }
        var lastFailure: Error?
        func tryAll(_ list: [DirectLockdownTransport.Candidate]) -> DirectTunnelHandles? {
            for candidate in list {
                log("直连配对：尝试通过 \(candidate.name)（\(candidate.ip)）连接 lockdownd")
                guard let fd = DirectLockdownTransport.openSocket(from: candidate, log: log) else {
                    log("直连配对：\(candidate.name) 无法连接 62078")
                    continue
                }
                do {
                    let handles = try openOver(candidate: candidate, lockdownFD: fd, pairRecord: pairRecord, log: log)
                    log("直连配对：已通过 \(candidate.name) 建立 CoreDeviceProxy 隧道")
                    return handles
                } catch {
                    lastFailure = error
                    log("直连配对：\(candidate.name) 失败：\(error.localizedDescription)")
                }
            }
            return nil
        }

        guard !candidates.isEmpty else {
            throw DirectTunnelError(message: "没有可用的本机网络接口，无法建立定位链路")
        }
        log("直连配对：候选接口 " + candidates.map { "\($0.name)(\($0.ip))" }.joined(separator: ", "))
        // 先走当前真实可用的接口：小火箭在线时首选 EMProxy 本地回环，不碰个人热点；
        // 只有全部候选都失败且当前没有 Wi-Fi 时，才用热点快捷指令兜底。
        if let handles = tryAll(candidates) {
            return handles
        }

        var shortcutOK = true
        if allowHotspotFallback && !hasWifi {
            log("直连配对：当前网络接口均不可用，调用快捷指令 \(HotspotShortcut.shortcutName) 开启个人热点兜底")
            shortcutOK = HotspotShortcut.enableSync(timeout: 20)
            log("直连配对：快捷指令返回 \(shortcutOK)")
            var hasOnLink = false
            for _ in 0..<25 {
                Thread.sleep(forTimeInterval: 0.4)
                DirectLockdownTransport.invalidateCache()
                candidates = DirectLockdownTransport.candidates()
                if candidates.contains(where: { $0.name.hasPrefix("bridge") }) {
                    hasOnLink = true
                    break
                }
            }
            if !hasOnLink {
                log("直连配对：快捷指令后仍无热点接口，自动开启个人热点")
                let requested = HotspotController.setEnabled(true)
                log("直连配对：个人热点请求返回 \(requested)")
                for _ in 0..<30 {
                    Thread.sleep(forTimeInterval: 0.4)
                    DirectLockdownTransport.invalidateCache()
                    candidates = DirectLockdownTransport.candidates()
                    if candidates.contains(where: { $0.name.hasPrefix("en") || $0.name.hasPrefix("bridge") }) {
                        hasOnLink = true
                        break
                    }
                }
            }
            log("直连配对：热点兜底后候选=" + candidates.map { "\($0.name)(\($0.ip))" }.joined(separator: ", "))
            if let handles = tryAll(candidates) {
                return handles
            }
        }
        let hint = (!hasWifi && !shortcutOK)
            ? "。纯 5G 改定位需要「热点快捷指令」，请先在主页面点「安装热点快捷指令」"
            : ""
        let detail = lastFailure?.localizedDescription ?? "直连配对失败：lockdownd 没有接受任何本机地址"
        log("直连配对：结束 allowHotspot=\(allowHotspotFallback) hasWifi=\(hasWifi) shortcutOK=\(shortcutOK) last=\(detail)")
        throw DirectTunnelError(message: detail + hint)
    }

    private static func filteredClassicData(from data: Data) -> Data {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any] else { return data }
        let allowed = Set(classicKeys + ["UDID"])
        let filtered = dictionary.filter { allowed.contains($0.key) }
        guard filtered.count >= classicKeys.count,
              let merged = try? PropertyListSerialization.data(fromPropertyList: filtered, format: .xml, options: 0) else {
            return data
        }
        return merged
    }

    private static func openOver(candidate: DirectLockdownTransport.Candidate,
                                 lockdownFD: Int32,
                                 pairRecord: OpaquePointer,
                                 log: @escaping (String) -> Void) throws -> DirectTunnelHandles {
        var openFds = [lockdownFD]
        func closeOpenFds() {
            for fd in openFds { close(fd) }
            openFds.removeAll()
        }

        func makeIdevice(from fd: Int32) throws -> OpaquePointer {
            var device: OpaquePointer?
            var error: UnsafeMutablePointer<IdeviceFfiError>?
            "songguo".withCString { label in
                error = idevice_from_fd(fd, label, &device)
            }
            if let error = take(error, "idevice_from_fd 失败") { throw error }
            guard let device else { throw DirectTunnelError(message: "idevice 句柄为空") }
            return device
        }

        var client: OpaquePointer?
        do {
            let device = try makeIdevice(from: lockdownFD)
            if let error = take(lockdownd_new(device, &client), "lockdownd_new 失败") { throw error }
        } catch {
            closeOpenFds()
            throw error
        }
        guard let client else {
            closeOpenFds()
            throw DirectTunnelError(message: "lockdownd 句柄为空")
        }
        defer { lockdownd_client_free(client) }

        if let error = take(lockdownd_start_session(client, pairRecord), "lockdownd_start_session 失败") {
            closeOpenFds()
            throw error
        }

        func startService(_ name: String) throws -> OpaquePointer {
            var port: UInt16 = 0
            var usesTLS = false
            var startError: UnsafeMutablePointer<IdeviceFfiError>?
            name.withCString { identifier in
                startError = lockdownd_start_service(client, identifier, &port, &usesTLS)
            }
            if let error = take(startError, "lockdownd_start_service(\(name)) 失败") { throw error }
            log("直连配对：服务 \(name) 端口=\(port) TLS=\(usesTLS)")
            guard let fd = DirectLockdownTransport.openSocket(from: candidate, port: port, log: log) else {
                throw DirectTunnelError(message: "\(name) 无法连接端口 \(port)")
            }
            openFds.append(fd)
            let device = try makeIdevice(from: fd)
            if usesTLS {
                if let error = take(idevice_start_session(device, pairRecord, false), "\(name) TLS 会话失败") {
                    idevice_free(device)
                    throw error
                }
            }
            return device
        }

        var heartbeat: DirectHeartbeat?
        do {
            var heartbeatClient: OpaquePointer?
            let heartbeatDevice = try startService("com.apple.mobile.heartbeat")
            if let error = take(heartbeat_new(heartbeatDevice, &heartbeatClient), "heartbeat_new 失败") { throw error }
            if let heartbeatClient {
                let started = DirectHeartbeat(client: heartbeatClient, log: log)
                let answered = started.waitUntilAnswered(timeout: 5)
                log("直连配对：heartbeat 已启动 answered=\(answered)")
                heartbeat = started
            } else {
                log("直连配对：heartbeat 句柄为空，继续尝试 CoreDeviceProxy")
            }
        } catch {
            log("直连配对：heartbeat 启动失败（\(error.localizedDescription)），继续尝试 CoreDeviceProxy")
        }

        func cleanupFailure(_ error: Error) -> Error {
            heartbeat?.stop()
            closeOpenFds()
            return error
        }

        var proxy: OpaquePointer?
        do {
            let proxyDevice = try startService("com.apple.internal.devicecompute.CoreDeviceProxy")
            if let error = take(core_device_proxy_new(proxyDevice, &proxy), "core_device_proxy_new 失败") { throw error }
        } catch {
            throw cleanupFailure(error)
        }
        guard let proxy else {
            throw cleanupFailure(DirectTunnelError(message: "CoreDeviceProxy 句柄为空"))
        }
        var proxyOwned = true
        defer { if proxyOwned { core_device_proxy_free(proxy) } }

        var rsdPort: UInt16 = 0
        if let error = take(core_device_proxy_get_server_rsd_port(proxy, &rsdPort), "CoreDeviceProxy 未返回 RSD 端口") {
            throw cleanupFailure(error)
        }
        log("直连配对：CoreDeviceProxy RSD 端口=\(rsdPort)")

        var adapter: OpaquePointer?
        proxyOwned = false
        if let error = take(core_device_proxy_create_tcp_adapter(proxy, &adapter), "CoreDeviceProxy 创建 TCP 适配器失败") {
            throw cleanupFailure(error)
        }
        guard let adapter else {
            throw cleanupFailure(DirectTunnelError(message: "CoreDeviceProxy 适配器为空"))
        }
        var adapterOwned = true
        defer { if adapterOwned { adapter_free(adapter) } }

        log("直连配对：adapter_connect 端口=\(rsdPort)")
        var stream: OpaquePointer?
        if let error = take(adapter_connect(adapter, rsdPort, &stream), "RSD adapter_connect 失败") {
            throw cleanupFailure(error)
        }
        guard let stream else {
            throw cleanupFailure(DirectTunnelError(message: "RSD 数据流为空"))
        }

        log("直连配对：开始 rsd_handshake_new")
        var handshake: OpaquePointer?
        if let error = take(rsd_handshake_new(stream, &handshake), "RSD handshake 失败") {
            throw cleanupFailure(error)
        }
        log("直连配对：rsd_handshake_new 成功")
        guard let handshake else {
            throw cleanupFailure(DirectTunnelError(message: "RSD handshake 为空"))
        }

        adapterOwned = false
        closeOpenFds()
        return DirectTunnelHandles(adapter: adapter, handshake: handshake, heartbeat: heartbeat)
    }

    private static func take(_ error: UnsafeMutablePointer<IdeviceFfiError>?,
                             _ fallback: String) -> DirectTunnelError? {
        guard let error else { return nil }
        let detail = error.pointee.message.map { String(cString: $0) } ?? fallback
        let code = error.pointee.code
        let sub = error.pointee.sub_code
        idevice_error_free(error)
        let codes = sub != 0 ? "\(code)/\(sub)" : "\(code)"
        return DirectTunnelError(message: "\(detail)（错误码 \(codes)）")
    }
}

/// 回应 lockdownd 的 Marco/Polo 心跳，保持 CoreDeviceProxy 隧道不被系统回收。
final class DirectHeartbeat {
    private let client: OpaquePointer
    private let log: (String) -> Void
    private let condition = NSCondition()
    private var answered = false
    private var stopped = false

    init(client: OpaquePointer, log: @escaping (String) -> Void) {
        self.client = client
        self.log = log
        let thread = Thread { [self] in run() }
        thread.name = "songguo.direct-heartbeat"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    var isAnswering: Bool {
        condition.lock()
        defer { condition.unlock() }
        return answered && !stopped
    }

    func waitUntilAnswered(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while !answered, !stopped {
            if !condition.wait(until: deadline) { break }
        }
        return answered
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    private var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopped
    }

    private func run() {
        defer {
            heartbeat_client_free(client)
            condition.lock()
            stopped = true
            condition.broadcast()
            condition.unlock()
        }
        var wait: UInt64 = 15
        while !isStopped {
            var interval: UInt64 = 0
            let error = heartbeat_get_marco(client, wait, &interval)
            if let error {
                let code = error.pointee.code
                let detail = error.pointee.message.map { String(cString: $0) } ?? "heartbeat"
                idevice_error_free(error)
                if isStopped { return }
                if code == 100 {
                    usleep(500_000)
                    continue
                }
                log("直连配对 heartbeat 结束：\(detail)")
                return
            }
            if isStopped { return }
            if let error = heartbeat_send_polo(client) {
                let detail = error.pointee.message.map { String(cString: $0) } ?? "polo"
                idevice_error_free(error)
                log("直连配对 heartbeat 回复失败：\(detail)")
                return
            }
            wait = interval + 5
            condition.lock()
            answered = true
            condition.broadcast()
            condition.unlock()
        }
    }

    deinit { stop() }
}
