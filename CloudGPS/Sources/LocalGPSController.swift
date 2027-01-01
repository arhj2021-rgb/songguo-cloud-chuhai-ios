import CryptoKit
import Darwin
import Foundation
import IDevice
import Network
import Security

/// 本机自签控制端：通过 App 内置 EMProxy 回环服务 + Shadowrocket「包含路由 10.7.0.1/32」
/// 连接 iOS 本机的 remotepairingd（10.7.0.1:49152），挂载 DDI 后走 DVT LocationSimulation
/// 直接修改整机定位；同一条 VPN 还能同时代理翻墙流量。
final class LocalGPSController: @unchecked Sendable {
    static let shared = LocalGPSController()

    struct LocalGPSError: LocalizedError {
        let step: String
        let message: String
        var errorDescription: String? { "\(step)：\(message)" }
    }

    private enum Timeout {
        static let tunnel: TimeInterval = 45
        static let query: TimeInterval = 30
        static let mount: TimeInterval = 180
        static let location: TimeInterval = 20
        static let send: TimeInterval = 15
    }

    private let host = "127.0.0.1"
    private let port: UInt16 = RPPairingRelay.localPort
    private let hostname = "songguo"
    private let queue = DispatchQueue(label: "songguo.cloudgps.device", qos: .utility)

    private static let initLogger: Void = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = dir.appendingPathComponent("idevice_debug.log").path
        if let c = strdup(path) {
            let rc = idevice_init_logger(Debug, Debug, c)
            free(c)
            NSLog("SONGGUO_RP logger init rc=\(rc.rawValue) path=\(path)")
        }
    }()
    

    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var heartbeat: DirectHeartbeat?
    private var server: OpaquePointer?
    private var location: OpaquePointer?

    private init() {}

    /// 是否已经建立并保持着 RPPairing 长连接。iOS 的本机配对监听只在连上 Wi‑Fi 时开放新连接，
    /// 但已经建立的 TCP 连接在切到蜂窝后仍然有效，所以所有操作必须优先复用这条长连接。
    var hasOpenLink: Bool {
        queue.sync { adapter != nil }
    }

    /// 显式断开长连接（下次操作需要重新连 Wi‑Fi 建链）。
    func resetLink() {
        queue.sync { closeLocked() }
    }

    // MARK: - Pairing file

    private var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private var supportDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var supportPairingURL: URL { supportDir.appendingPathComponent("rppairing.plist") }
    private var documentsPairingURL: URL { documentsDir.appendingPathComponent("rppairing.plist") }
    private var supportClassicPairingURL: URL { supportDir.appendingPathComponent("classic_pair.plist") }
    private var documentsClassicPairingURL: URL { documentsDir.appendingPathComponent("classic_pair.plist") }

    var hasPairingFile: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: supportPairingURL.path)
            || fm.fileExists(atPath: documentsPairingURL.path)
            || fm.fileExists(atPath: supportClassicPairingURL.path)
            || fm.fileExists(atPath: documentsClassicPairingURL.path)
    }

    /// 本机配对文件的 SHA-256：用作云端一对一匹配凭证（不暴露私钥也无需硬件 UDID）。
    var pairingSHA256: String? {
        guard let data = try? loadPairing(), !data.isEmpty else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 记住本机对应的云端 UDID（Keychain 跨 App 重装保留，便于重装后精确恢复自己的配对）。
    var storedDeviceUDID: String {
        get { keychainRead("paired_udid") }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty { keychainDelete("paired_udid") } else { keychainWrite("paired_udid", v) }
        }
    }

    private let keychainService = "com.songguo.cloudgps.pairing"
    private func keychainQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: account]
    }
    private func keychainRead(_ account: String) -> String {
        var q = keychainQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    private func keychainWrite(_ account: String, _ value: String) {
        keychainDelete(account)
        var q = keychainQuery(account)
        q[kSecValueData as String] = Data(value.utf8)
        _ = SecItemAdd(q as CFDictionary, nil)
    }
    private func keychainDelete(_ account: String) {
        _ = SecItemDelete(keychainQuery(account) as CFDictionary)
    }

    /// Windows 首次配对时把 rppairing.plist / classic_pair.plist 推进 App 的 Documents，
    /// 这里自动收编到 Application Support。
    @discardableResult
    func adoptPairingFileIfNeeded() -> Bool {
        let fm = FileManager.default
        func adopt(documents: URL, support: URL) {
            guard let dropped = try? Data(contentsOf: documents), !dropped.isEmpty else { return }
            if let current = try? Data(contentsOf: support), current == dropped { return }
            do {
                try dropped.write(to: support, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: support.path)
            } catch {
                NSLog("SONGGUO_PAIR adopt failed: \(error.localizedDescription)")
            }
        }
        adopt(documents: documentsClassicPairingURL, support: supportClassicPairingURL)
        adopt(documents: documentsPairingURL, support: supportPairingURL)
        return fm.fileExists(atPath: supportPairingURL.path)
            || fm.fileExists(atPath: supportClassicPairingURL.path)
    }

    /// classic lockdown 配对记录（含 HostID/HostCertificate/HostPrivateKey/EscrowBag）。
    private func loadClassicPairing() -> Data? {
        _ = adoptPairingFileIfNeeded()
        for url in [documentsClassicPairingURL, supportClassicPairingURL] {
            if let data = try? Data(contentsOf: url), !data.isEmpty, DirectTunnel.looksLikeClassicPairing(data) {
                return data
            }
        }
        return nil
    }

    /// 从云端备份恢复配对文件（App 重装后无需再找 Windows）。
    @discardableResult
    func importPairingData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        do {
            try data.write(to: supportPairingURL, options: .atomic)
            try? fmSetPermissions(supportPairingURL)
            try? data.write(to: documentsPairingURL, options: .atomic)
            return true
        } catch { return false }
    }

    private func fmSetPermissions(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadPairing() throws -> Data {
        _ = adoptPairingFileIfNeeded()
        if let data = try? Data(contentsOf: supportPairingURL), !data.isEmpty { return data }
        if let data = try? Data(contentsOf: documentsPairingURL), !data.isEmpty { return data }
        throw LocalGPSError(step: "读取配对文件", message: "还没有 rppairing.plist，请先用 Windows 首次配对工具完成首次配对")
    }

    // MARK: - TCP probe

    /// 只测试到 10.7.0.1:49152 的 TCP 是否连通；remotepairingd 不是 HTTP 服务，连接成功即说明回环生效。
    func probeLoopback(timeout: TimeInterval = 12) async -> (Bool, String) {
        await probeLoopbackDirect(timeout: timeout)
    }

    /// 临时诊断：TCP 连通后发一帧原生 RPPairing 握手，记录服务器是否回包或直接断开。
    private func probeRawRPPairing(connection: NWConnection, done: @escaping (String) -> Void) {
        let json = #"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#
        var frame = Data("RPPairing".utf8)
        let payload = Array(json.utf8)
        let len = UInt16(payload.count)
        frame.append(UInt8(len >> 8))
        frame.append(UInt8(len & 0xff))
        frame.append(contentsOf: payload)
        let gate = ResumeGate()
        let finishProbe: (String) -> Void = { msg in
            guard gate.claim() else { return }
            done(msg)
        }
        connection.send(content: frame, completion: .contentProcessed { error in
            NSLog("SONGGUO_RP send bytes=\(frame.count) err=\(String(describing: error))")
            if let error {
                finishProbe("RPPairing 发送失败：\(error)")
                return
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                let n = data?.count ?? 0
                let hex = data?.prefix(48).map { String(format: "%02x", $0) }.joined() ?? ""
                let text = data.flatMap { String(data: $0.prefix(400), encoding: .utf8) } ?? ""
                NSLog("SONGGUO_RP recv n=\(n) complete=\(isComplete) err=\(String(describing: error)) hex=\(hex) text=\(text)")
                finishProbe("RPPairing 回包 \(n) 字节")
            }
        })
        queue.asyncAfter(deadline: .now() + 2.0) {
            finishProbe("RPPairing 回包超时")
        }
    }

    private func probeLoopbackDirect(timeout: TimeInterval) async -> (Bool, String) {
        await withCheckedContinuation { cont in
            let gate = ResumeGate()
            let connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port) ?? .any,
                using: .tcp
            )
            let finish: (Bool, String) -> Void = { ok, msg in
                guard gate.claim() else { return }
                DiagLog.log("NW probe finish ok=\(ok) msg=\(msg)")
                connection.cancel()
                cont.resume(returning: (ok, msg))
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    NSLog("SONGGUO_NW ready \(self.host):\(self.port)")
                    DiagLog.log("NW probe ready \(self.host):\(self.port)")
                    // TCP 已连通就说明回环链路正常；raw RPPairing 探针发出的 v19 握手会被
                    // remotepairingd 主动断开，不能把它当成本机中继不可用。
                    finish(true, "TCP 已连接")
                case .failed(let error):
                    NSLog("SONGGUO_NW failed err=\(String(describing: error))")
                    DiagLog.log("NW probe failed err=\(String(describing: error))")
                    finish(false, "连接 \(self.host):\(self.port) 失败：\(error.localizedDescription)")
                case .waiting(let error):
                    // TUN 建立/本地网络授权期间会短暂 waiting，继续等到超时，不能当场判死。
                    NSLog("SONGGUO_NW waiting err=\(String(describing: error))")
                default:
                    break
                }
            }
            connection.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + timeout) {
                finish(false, "连接 \(self.host):\(self.port) 超时（请确认 Shadowrocket 已连接并开启「包含路由 10.7.0.1/32」）")
            }
        }
    }

    /// 输出所有活动接口的 IPv4 地址和掩码，用来确认蜂窝接口网段并验证 Clash Mi TUN 回环。
    func logNetworkDiagnostics() {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else {
            NSLog("SONGGUO_NET getifaddrs failed errno=\(errno)")
            return
        }
        defer { freeifaddrs(ifap) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            ptr = cur.pointee.ifa_next
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, let addr = cur.pointee.ifa_addr, let mask = cur.pointee.ifa_netmask else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            let ip = Self.numericAddress(addr)
            let netmask = Self.numericAddress(mask)
            NSLog("SONGGUO_NET \(family == AF_INET ? "v4" : "v6") \(name) ip=\(ip) mask=\(netmask) flags=\(flags)")
        }
    }

    private static func numericAddress(_ sa: UnsafeMutablePointer<sockaddr>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = host.withUnsafeMutableBufferPointer { buf in
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), buf.baseAddress, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
        }
        return rc == 0 ? String(cString: host) : "?"
    }

    /// 临时诊断：通过 Karing 本机 mixed 端口（全直连 3065）用 SOCKS5 CONNECT 到 10.7.0.1:49152，
    /// 验证能否绕开 App 直接向隧道路由建链的限制。只用于真机定位问题。
    private func probeKaringSocks5(proxyPort: UInt16 = 3065, timeout: TimeInterval = 3) async -> (Bool, String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else {
                    cont.resume(returning: (false, "socket errno \(errno)"))
                    return
                }
                defer { close(fd) }
                var noSig: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = proxyPort.bigEndian
                guard inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1 else {
                    cont.resume(returning: (false, "代理地址无效"))
                    return
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard rc == 0 else {
                    cont.resume(returning: (false, "连接 127.0.0.1:\(proxyPort) errno \(errno)"))
                    return
                }
                let greeting: [UInt8] = [0x05, 0x01, 0x00]
                let gSent = greeting.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
                guard gSent == 3 else {
                    cont.resume(returning: (false, "SOCKS5 问候发送失败 errno \(errno)"))
                    return
                }
                var gReply = [UInt8](repeating: 0, count: 2)
                guard recv(fd, &gReply, 2, MSG_WAITALL) == 2, gReply[0] == 0x05, gReply[1] == 0x00 else {
                    cont.resume(returning: (false, "SOCKS5 无认证协商失败 reply=\(gReply)"))
                    return
                }
                var req: [UInt8] = [0x05, 0x01, 0x00, 0x01]
                var ip = in_addr()
                guard inet_pton(AF_INET, "10.9.0.254", &ip) == 1 else {
                    cont.resume(returning: (false, "目标地址无效"))
                    return
                }
                withUnsafeBytes(of: &ip) { req.append(contentsOf: $0) }
                req.append(UInt8(49152 >> 8))
                req.append(UInt8(49152 & 0xff))
                let sSent = req.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
                guard sSent == req.count else {
                    cont.resume(returning: (false, "SOCKS5 CONNECT 发送失败 errno \(errno)"))
                    return
                }
                var head = [UInt8](repeating: 0, count: 4)
                guard recv(fd, &head, 4, MSG_WAITALL) == 4, head[0] == 0x05 else {
                    cont.resume(returning: (false, "SOCKS5 应答读取失败 errno \(errno)"))
                    return
                }
                guard head[1] == 0x00 else {
                    cont.resume(returning: (false, "SOCKS5 代理连 10.7.0.1:49152 被拒 reply=\(head[1])"))
                    return
                }
                // 吞掉绑定地址剩余字节
                var extra = 0
                switch head[3] {
                case 0x01: extra = 4 + 2
                case 0x04: extra = 16 + 2
                case 0x03:
                    var len: UInt8 = 0
                    _ = recv(fd, &len, 1, MSG_WAITALL)
                    extra = Int(len) + 2
                default: extra = 0
                }
                if extra > 0 {
                    var junk = [UInt8](repeating: 0, count: extra)
                    _ = recv(fd, &junk, extra, MSG_WAITALL)
                }
                cont.resume(returning: (true, "小火箭代理共享 \(proxyPort) 已连通 \(self.host):\(self.port)"))
            }
        }
    }

    // MARK: - Public actions

    /// 完整跑一遍：回环 → 配对 → DDI → 定位服务，返回每一步结果，供界面显示与排查。
    /// 已保持长连接时不再新建 TCP 探测，避免断 Wi‑Fi 后被 iOS 拒绝新连接而误报。
    func diagnose() async -> String {
        var lines: [String] = []
        if hasOpenLink {
            lines.append("✅ 复用已保持的本机通道（未重新建链）")
            do {
                lines.append(contentsOf: try await diagnoseSteps())
                return lines.joined(separator: "\n")
            } catch {
                // 旧 DVT 通道可能已失效；只有当前确实能新建回环连接（例如已切回 Wi‑Fi）时才重建整条隧道。
                // 5G 下新 TCP 本来就会被 iOS 拒绝，不能因此把还活着的 RPPairing 长连接关掉。
                let (ok, _) = await probeLoopback()
                if ok {
                    resetLink()
                    lines = ["✅ 旧通道已失效，已重新建立回环连接"]
                    do {
                        lines.append(contentsOf: try await diagnoseSteps())
                    } catch {
                        lines.append("❌ \(error.localizedDescription)")
                    }
                    return lines.joined(separator: "\n")
                }
                lines.append("❌ 本机通道已断开：\(error.localizedDescription)")
                lines.append("ℹ️ 请确认 Shadowrocket 已连接并开启「包含路由 10.7.0.1/32」")
                return lines.joined(separator: "\n")
            }
        }
        let (ok, msg) = await probeLoopback()
        lines.append(ok ? "✅ \(msg)" : "❌ \(msg)")
        guard ok else {
            lines.append("ℹ️ 请确认 Shadowrocket 已连接并开启「包含路由 10.7.0.1/32」")
            return lines.joined(separator: "\n")
        }
        do {
            lines.append(contentsOf: try await diagnoseSteps())
        } catch {
            lines.append("❌ \(error.localizedDescription)")
        }
        return lines.joined(separator: "\n")
    }

    private func diagnoseSteps() async throws -> [String] {
        var lines: [String] = []
        let pairing = try loadPairing()
        lines.append("✅ 配对文件已读取（\(pairing.count) 字节）")
        try await openTunnelIfNeeded(pairing: pairing)
        lines.append("✅ RPPairing 隧道已建立")
        let mounted = try await isDDIMounted()
        lines.append(mounted ? "✅ DDI 已挂载" : "ℹ️ DDI 未挂载，准备安装")
        if !mounted {
            let method = DDIMethod.current
            let dir = try await prepareDDI(method: method)
            lines.append("✅ DDI 文件就绪（\(method.rawValue)）")
            try await mountDDI(from: dir, method: method)
            lines.append("✅ DDI 安装完成")
        }
        // 真正重开一次 DVT 定位通道，不能只看 location != nil：
        // 切到蜂窝或 App 进过后台后，旧 DVT 通道可能已经没响应，但 RPPairing 主线仍然活着。
        try await reopenLocation()
        lines.append("✅ 定位服务已就绪")
        return lines
    }

    func setLocation(latitude: Double, longitude: Double) async throws {
        do {
            try await setLocationFlow(latitude: latitude, longitude: longitude)
        } catch {
            // 有 classic 配对记录时走免 VPN 的本机直连：失败后整条重建重试一次；
            // 没有 classic 记录才退回旧的回环 RPPairing 路线。
            if loadClassicPairing() != nil {
                resetLink()
                try await setLocationFlow(latitude: latitude, longitude: longitude)
                return
            }
            let (ok, _) = await probeLoopback()
            if ok {
                resetLink()
                try await setLocationFlow(latitude: latitude, longitude: longitude)
                return
            }
            throw error
        }
    }

    private func setLocationFlow(latitude: Double, longitude: Double) async throws {
        _ = try await ensureLoopbackLink()
        let mounted = try await isDDIMounted()
        if !mounted {
            let dev = try? await developerMode()
            if dev == false {
                throw LocalGPSError(step: "Developer Mode", message: "请在 iPhone 设置 > 隐私与安全性 中打开开发者模式")
            }
            let method = DDIMethod.current
            let dir = try await prepareDDI(method: method)
            try await mountDDI(from: dir, method: method)
        }
        try await reopenLocation()
        try await setLocationLocked(latitude: latitude, longitude: longitude)
    }

    func restoreRealLocation() async throws {
        // App 被划掉重开后内存里的连接为空，但系统定位仍是模拟态；必须重新走一遍
        // 回环 → 配对 → DDI → 定位服务，再 clear，不能因为 location == nil 就直接返回。
        do {
            try await restoreRealLocationFlow()
        } catch {
            if loadClassicPairing() != nil {
                resetLink()
                try await restoreRealLocationFlow()
                return
            }
            let (ok, _) = await probeLoopback()
            if ok {
                resetLink()
                try await restoreRealLocationFlow()
                return
            }
            throw error
        }
    }

    private func restoreRealLocationFlow() async throws {
        _ = try await ensureLoopbackLink()
        let mounted = try await isDDIMounted()
        if !mounted {
            let dev = try? await developerMode()
            if dev == false {
                throw LocalGPSError(step: "Developer Mode", message: "请在 iPhone 设置 > 隐私与安全性 中打开开发者模式")
            }
            let method = DDIMethod.current
            let dir = try await prepareDDI(method: method)
            try await mountDDI(from: dir, method: method)
        }
        try await reopenLocation()
        try await run(Timeout.send, "恢复真实定位") {
            guard let location = self.location else { return }
            try Self.check(location_simulation_clear(location), "恢复真实定位")
        }
        // 不关闭 RPPairing 长连接：恢复真实定位后通常还要继续改位置，断了就得重新找 Wi‑Fi 建链。
    }

    /// 优先用 classic 配对记录走免 VPN 的本机 lockdownd 直连（Wi‑Fi / 个人热点）；
    /// 没有 classic 记录时才退回旧的回环 RPPairing 路线。
    private func ensureLoopbackLink() async throws -> Data {
        if adapter != nil { return Data() }
        if let classic = loadClassicPairing() {
            let list = DirectLockdownTransport.candidates().map { "\($0.name)(\($0.ip))" }.joined(separator: ",")
            DiagLog.log("LINK classic pairing found; candidates=\(list)")
            do {
                try await run(Timeout.tunnel, "建立本机直连隧道") {
                    try self.openDirectTunnelLocked(classic, allowHotspotFallback: false)
                }
                DiagLog.log("LINK direct tunnel ready")
                return Data()
            } catch {
                DiagLog.log("LINK direct failed: \(error.localizedDescription)")
                closeLocked()
                // 5G / 小火箭场景：直连候选失败时先走 RPPairing 中继回环，不依赖会自动关闭的个人热点。
                if let pairing = try? loadPairing() {
                    _ = RPPairingRelay.shared.startIfNeeded()
                    let (ok, msg) = await probeLoopback()
                    DiagLog.log("LINK RPPairing probe ok=\(ok) msg=\(msg)")
                    if ok {
                        do {
                            try await run(Timeout.tunnel, "建立 RPPairing 本机中继隧道") {
                                try self.openTunnelLocked(pairing)
                            }
                            DiagLog.log("LINK RPPairing tunnel ready")
                            return pairing
                        } catch {
                            DiagLog.log("LINK RPPairing failed: \(error.localizedDescription)")
                            closeLocked()
                        }
                    }
                }
                // 最后才用热点快捷指令兜底（会打开个人热点，锁屏后可能被系统空闲关闭）。
                let hasWifi = DirectLockdownTransport.candidates().contains { $0.name.hasPrefix("en") }
                if !hasWifi {
                    DiagLog.log("LINK fallback hotspot shortcut")
                    try await run(Timeout.tunnel + 25, "建立本机直连隧道（热点兜底）") {
                        try self.openDirectTunnelLocked(classic, allowHotspotFallback: true)
                    }
                    DiagLog.log("LINK hotspot tunnel ready")
                    return Data()
                }
                throw error
            }
        }
        let pairing = try loadPairing()
        _ = RPPairingRelay.shared.startIfNeeded()
        let (ok, msg) = await probeLoopback()
        DiagLog.log("LINK no-classic RPPairing probe ok=\(ok) msg=\(msg)")
        guard ok else {
            throw LocalGPSError(
                step: "本机通道未建立",
                message: "本机中继 \(host):\(port) 失败：\(msg)。请确认已把 Windows 首次配对生成的 classic_pair.plist 推入 App，或 Shadowrocket 回环已就绪")
        }
        try await openTunnelIfNeeded(pairing: pairing)
        return pairing
    }

    private func openDirectTunnelLocked(_ classic: Data, allowHotspotFallback: Bool) throws {
        closeLocked()
        let handles = try DirectTunnel.open(classicPairing: classic, allowHotspotFallback: allowHotspotFallback) { message in
            NSLog("SONGGUO_DIRECT %@", message)
            DiagLog.log("DIRECT \(message)")
        }
        adapter = handles.adapter
        handshake = handles.handshake
        heartbeat = handles.heartbeat
        NSLog("SONGGUO_DIRECT tunnel ready heartbeat=\(handles.heartbeat != nil)")
        DiagLog.log("LINK direct handles ready heartbeat=\(handles.heartbeat != nil)")
    }

    // MARK: - Device link

    private func openTunnelIfNeeded(pairing: Data) async throws {
        if adapter != nil { return }
        try await run(Timeout.tunnel, "建立 RPPairing 隧道") { try self.openTunnelLocked(pairing) }
    }

    private func openTunnelLocked(_ pairing: Data) throws {
        closeLocked()

        // 直连 10.7.0.1:49152；小火箭 WG 子网 IP 设为 127.0.0.1/32 后源地址为 127.0.0.1，
// 经 WG→EMProxy 互换源目后回到 127.0.0.1:49152 的 remotepairingd。
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            throw LocalGPSError(step: "地址", message: "无效回环地址 \(host)")
        }

        var pairingHandle: OpaquePointer?
        try Self.check(pairing.withUnsafeBytes { raw in
            rp_pairing_file_from_bytes(raw.bindMemory(to: UInt8.self).baseAddress, UInt(raw.count), &pairingHandle)
        }, "读取配对文件")
        defer { rp_pairing_file_free(pairingHandle) }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        // iOS 27 的 createListener 只返回随机端口、不返回主机地址：老 tunnel_create_rppairing
        // 只拨 10.9.0.254，回环/小火箭未转发新端口时会直接 early eof。改为多候选（RSD 地址、
        // 127.0.0.1、本机各活动网卡地址）广度优先重试，并拿到失败分类用于诊断。
        _ = Self.initLogger
        let hosts = Self.tunnelHostCandidates()
        NSLog("SONGGUO_RP multihost candidates=\(hosts)")
        DiagLog.log("RP multihost candidates=\(hosts)")
        var allocated: [UnsafeMutablePointer<CChar>?] = []
        var cHosts: [UnsafePointer<CChar>?] = []
        for h in hosts {
            let p = strdup(h)
            allocated.append(p)
            cHosts.append(p.map { UnsafePointer($0) })
        }
        defer { for p in allocated { free(p) } }
        var failureKind: TunnelFailureKind = TunnelFailureNone
        let err = cHosts.withUnsafeBufferPointer { buf in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    tunnel_create_rppairing_multihost(
                        $0, socklen_t(MemoryLayout<sockaddr_in>.size), hostname, pairingHandle,
                        nil, nil, buf.baseAddress, UInt(cHosts.count), &failureKind,
                        &newAdapter, &newHandshake)
                }
            }
        }
        adapter = newAdapter
        handshake = newHandshake
        NSLog("SONGGUO_RP multihost result err=\(err != nil) failureKind=\(failureKind.rawValue)")
        DiagLog.log("RP multihost result err=\(err != nil) failureKind=\(failureKind.rawValue) adapter=\(newAdapter != nil) handshake=\(newHandshake != nil)")
        do {
            try Self.check(err, "建立本机 RPPairing 通道（分类 \(failureKind.rawValue)）")
        } catch {
            closeLocked()
            throw error
        }
    }

    /// 多候选隧道尝试时附带的本机活动 IPv4 地址（含 Wi‑Fi en0、蜂窝 pdp_ip*、utun 等），
    /// 去重并排除 127.0.0.1（底层库会自动加）和 RSD 地址 10.9.0.254。
    private static func tunnelHostCandidates() -> [String] {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var wifi: [String] = []
        var cellular: [String] = []
        var tunnel: [String] = []
        var other: [String] = []
        var seen = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            ptr = cur.pointee.ifa_next
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, let addr = cur.pointee.ifa_addr else { continue }
            guard Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let ip = numericAddress(addr)
            guard ip != "127.0.0.1", ip != "10.9.0.254", ip != "0.0.0.0", seen.insert(ip).inserted else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            if name == "en0" { wifi.append(ip) }
            else if name.hasPrefix("pdp_ip") { cellular.append(ip) }
            else if name.hasPrefix("utun") || name.hasPrefix("ipsec") { tunnel.append(ip) }
            else { other.append(ip) }
        }
        return wifi + cellular + tunnel + other
    }

    private func isDDIMounted() async throws -> Bool {
        try await run(Timeout.query, "查询 DDI") { try self.isDDIMountedLocked() }
    }

    private func isDDIMountedLocked() throws -> Bool {
        let (adapter, handshake) = try tunnel()
        var cryptexError: Error?
        var installed: UnsafeMutablePointer<InstalledCryptexC>?
        do {
            try Self.check(cryptexd_installed_ddi(adapter, handshake, &installed), "查询 DDI")
            if installed != nil {
                cryptexd_free_installed_cryptex(installed)
                return true
            }
        } catch {
            cryptexError = error
        }
        do {
            var mounter: OpaquePointer?
            try Self.check(image_mounter_connect_rsd(adapter, handshake, &mounter), "连接 Image Mounter")
            defer { image_mounter_free(mounter) }
            var devices: UnsafeMutablePointer<plist_t?>?
            var count = 0
            try Self.check(image_mounter_copy_devices(mounter, &devices, &count), "查询已挂载镜像")
            if let devices { idevice_plist_array_free(devices, UInt(count)) }
            return count > 0
        } catch {
            if let cryptexError { throw cryptexError }
            return false
        }
    }

    private func developerMode() async throws -> Bool? {
        try await run(Timeout.query, "读取开发者模式") {
            let (adapter, handshake) = try self.tunnel()
            var lockdown: OpaquePointer?
            try Self.check(lockdownd_connect_rsd(adapter, handshake, &lockdown), "连接 Lockdown")
            defer { lockdownd_client_free(lockdown) }
            var value: plist_t?
            try Self.check(
                lockdownd_get_value(lockdown, "DeveloperModeStatus", "com.apple.security.mac.amfi", &value),
                "读取 DeveloperModeStatus")
            defer { plist_free(value) }
            guard plist_get_node_type(value) == PLIST_BOOLEAN else { return nil }
            var on: UInt8 = 0
            plist_get_bool_val(value, &on)
            return on != 0
        }
    }

    private func mountDDI(from directory: URL, method: DDIMethod) async throws {
        try await run(Timeout.mount, "安装 DDI") { try self.mountDDILocked(directory, method: method) }
    }

    private func mountDDILocked(_ directory: URL, method: DDIMethod) throws {
        let (adapter, handshake) = try tunnel()
        switch method {
        case .cryptex:
            var assets: OpaquePointer?
            try Self.check(cryptex1_assets_load(directory.path, &assets), "读取 DDI 资源")
            defer { cryptex1_assets_free(assets) }
            try Self.check(cryptexd_install_ddi(adapter, handshake, assets, nil), "安装 DDI cryptex")
        case .personalized:
            func file(_ name: String) throws -> Data {
                let url = directory.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    throw LocalGPSError(step: "读取 DDI", message: "缺少 \(name)")
                }
                return data
            }
            let image = try file("Image.dmg")
            let trustcache = try file("Image.dmg.trustcache")
            let manifest = try file("BuildManifest.plist")

            var lockdown: OpaquePointer?
            try Self.check(lockdownd_connect_rsd(adapter, handshake, &lockdown), "连接 Lockdown")
            defer { lockdownd_client_free(lockdown) }
            var value: plist_t?
            try Self.check(lockdownd_get_value(lockdown, "UniqueChipID", nil, &value), "读取 UniqueChipID")
            defer { plist_free(value) }
            var chipID: UInt64 = 0
            plist_get_uint_val(value, &chipID)
            guard chipID != 0 else { throw LocalGPSError(step: "读取 DDI", message: "UniqueChipID 为空") }

            var mounter: OpaquePointer?
            try Self.check(image_mounter_connect_rsd(adapter, handshake, &mounter), "连接 Image Mounter")
            defer { image_mounter_free(mounter) }
            let err = image.withUnsafeBytes { img in
                trustcache.withUnsafeBytes { tc in
                    manifest.withUnsafeBytes { bm in
                        image_mounter_mount_personalized_rsd(
                            mounter, adapter, handshake,
                            img.bindMemory(to: UInt8.self).baseAddress, img.count,
                            tc.bindMemory(to: UInt8.self).baseAddress, tc.count,
                            bm.bindMemory(to: UInt8.self).baseAddress, bm.count,
                            nil, chipID)
                    }
                }
            }
            try Self.check(err, "挂载 DDI")
        }
    }

    private func reopenLocation() async throws {
        queue.sync { closeLocationLocked() }
        try await openLocationIfNeeded()
    }

    private func openLocationIfNeeded() async throws {
        if location != nil { return }
        try await run(Timeout.location, "打开定位服务") { try self.openLocationLocked() }
    }

    private func openLocationLocked() throws {
        closeLocationLocked()
        let (adapter, handshake) = try tunnel()
        do {
            var newServer: OpaquePointer?
            try Self.check(remote_server_connect_rsd(adapter, handshake, &newServer), "连接 DVT")
            server = newServer
            var newLocation: OpaquePointer?
            try Self.check(location_simulation_new(server, &newLocation), "打开定位通道")
            location = newLocation
        } catch {
            closeLocationLocked()
            throw error
        }
    }

    private func setLocationLocked(latitude: Double, longitude: Double) async throws {
        try await run(Timeout.send, "修改定位") {
            guard let location = self.location else {
                throw LocalGPSError(step: "修改定位", message: "定位通道未打开")
            }
            do {
                try Self.check(location_simulation_set(location, latitude, longitude), "修改定位")
            } catch {
                self.closeLocationLocked()
                throw error
            }
        }
    }

    private func tunnel() throws -> (OpaquePointer, OpaquePointer) {
        guard let adapter, let handshake else {
            throw LocalGPSError(step: "连接设备", message: "RPPairing 隧道未建立")
        }
        return (adapter, handshake)
    }

    private func closeLocationLocked() {
        if let location { location_simulation_free(location) }
        if let server { remote_server_free(server) }
        location = nil
        server = nil
    }

    private func closeLocked() {
        let (location, server, handshake, adapter, heartbeat) = (self.location, self.server, self.handshake, self.adapter, self.heartbeat)
        self.location = nil
        self.server = nil
        self.handshake = nil
        self.adapter = nil
        self.heartbeat = nil
        heartbeat?.stop()
        DispatchQueue.global(qos: .utility).async {
            if let location { location_simulation_free(location) }
            if let server { remote_server_free(server) }
            if let handshake { rsd_handshake_free(handshake) }
            if let adapter { adapter_free(adapter) }
        }
    }

    // MARK: - DDI files

    enum DDIMethod: String {
        case cryptex
        case personalized

        static var current: DDIMethod {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return (v.majorVersion > 26 || (v.majorVersion == 26 && v.minorVersion >= 4)) ? .cryptex : .personalized
        }

        var folder: String {
            switch self {
            case .cryptex: return "Xcode_iOS_DDI_Cryptex"
            case .personalized: return "Xcode_iOS_DDI_Personalized"
            }
        }

        var files: [(name: String, sha256: String)] {
            switch self {
            case .cryptex:
                return [
                    ("BuildManifest.plist", "27385d7582b03b36bb3104e22b520aee0c47d72fecb4e8ecfe12ef5d966c7012"),
                    ("Image.dmg", "873097f695a8b9734e2abc54f795a8874d40ff6fd11208ecb01ef29534c7c176"),
                    ("Image.dmg.trustcache", "f7f21986074eee03a215aca16ecfc78d6bf183600d8a0d2fb691f9896782e6f0"),
                    ("Image.dmg.cryptex_info", "edf49aef55aacc063d4d7be05b713bb545ce2993b3f62bcc15eccd75e610ee6c"),
                    ("Image.dmg.root_hash", "3543fad2805b88119695c417e12679380b3b5a2742994bbcc839c8e2de5d7302"),
                ]
            case .personalized:
                return [
                    ("BuildManifest.plist", "8edd4a2f4f4ef1fbd7bfe49785d8badc673d1395d1d94d85b132ca8ab5ecaf54"),
                    ("Image.dmg", "05fd807da5e19f030fa4941f24800c965c6c77982ab572dd5d1ef778fb69f9ca"),
                    ("Image.dmg.trustcache", "36af60889ff5a737874a26daeb8e1a0139ebfebec6ec2e4d8f6a3c1bf1dce35c"),
                ]
            }
        }
    }

    private var ddiRoot: URL { supportDir.appendingPathComponent("DDI", isDirectory: true) }

    private func prepareDDI(method: DDIMethod) async throws -> URL {
        let fm = FileManager.default
        let target = ddiRoot.appendingPathComponent(method.rawValue, isDirectory: true)
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        // Windows 首次配对时可以顺带把 DDI 放进 App 的 Documents/DDI/<folder>/，直接采用，省去手机下载。
        let dropped = documentsDir.appendingPathComponent("DDI/\(method.folder)", isDirectory: true)
        for file in method.files {
            let dest = target.appendingPathComponent(file.name)
            if Self.sha256(of: dest) == file.sha256 { continue }
            try? fm.removeItem(at: dest)
            let local = dropped.appendingPathComponent(file.name)
            if fm.fileExists(atPath: local.path) {
                try? fm.copyItem(at: local, to: dest)
                if Self.sha256(of: dest) == file.sha256 { continue }
                try? fm.removeItem(at: dest)
            }
            try await downloadDDIFile(method: method, name: file.name, sha256: file.sha256, to: dest)
        }
        return target
    }

    private func downloadDDIFile(method: DDIMethod, name: String, sha256: String, to dest: URL) async throws {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let urls: [URL] = [
            URL(string: "https://songguo.qd.je/cgbuild/ddi/\(method.folder)/\(encoded)"),
            URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/d2d3e18b695e0e0bec3051f13e7ca6e0a50241e9/PersonalizedImages/\(method.folder)/\(encoded)"),
            URL(string: "http://107.149.103.58/ddi/\(method.folder)/\(encoded)"),
        ].compactMap { $0 }
        var lastError = "没有可用下载源"
        for url in urls {
            do {
                var req = URLRequest(url: url)
                req.timeoutInterval = 60
                let (data, response) = try await URLSession.shared.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else { lastError = "\(url.host ?? "") HTTP \(code)"; continue }
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard digest == sha256 else { lastError = "\(url.host ?? "") 校验不一致"; continue }
                try data.write(to: dest, options: .atomic)
                return
            } catch {
                lastError = "\(url.host ?? "") \(error.localizedDescription)"
            }
        }
        throw LocalGPSError(step: "下载 DDI", message: "\(name) 失败：\(lastError)")
    }

    private static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Timeout wrapper

    private func run<T>(_ timeout: TimeInterval, _ step: String, _ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            let gate = ResumeGate()
            let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            deadline.schedule(deadline: .now() + timeout, leeway: .milliseconds(300))
            deadline.setEventHandler {
                deadline.cancel()
                guard gate.claim() else { return }
                cont.resume(throwing: LocalGPSError(step: step, message: "超时（\(Int(timeout)) 秒无响应）"))
            }
            deadline.resume()
            queue.async(qos: .utility) {
                guard gate.begin() else { return }
                let result = Result { try body() }
                if gate.claim() {
                    deadline.cancel()
                    cont.resume(with: result)
                }
            }
        }
    }

    private static func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ step: String) throws {
        guard let err else { return }
        let message = err.pointee.message.map { String(cString: $0) } ?? "unknown error"
        let code = err.pointee.code
        let subCode = err.pointee.sub_code
        let subCodeText = subCode != 0 ? "\(code)/\(subCode)" : "\(code)"
        NSLog("SONGGUO_ERR %@ failed: %@ (code %@)", step, message, subCodeText)
        idevice_error_free(err)
        let codes = subCode != 0 ? "\(code)/\(subCode)" : "\(code)"
        throw LocalGPSError(step: step, message: "\(message)（错误码 \(codes)）")
    }
}

private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var began = false

    func begin() -> Bool {
        lock.locked {
            began = !done
            return began
        }
    }

    func claim() -> Bool {
        lock.locked {
            defer { done = true }
            return !done
        }
    }
}
private extension NSLock {
    func locked<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}