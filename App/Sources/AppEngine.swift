import Foundation
import Network
import NetworkExtension
import Security
import UIKit

@MainActor
final class AppEngine: ObservableObject {
    static let shared = AppEngine()

    private let appGroup = "group.com.songguo.chuhai"
    private let tunnelBundleId: String = {
        if let pluginsURL = Bundle.main.builtInPlugInsURL {
            let appexURL = pluginsURL.appendingPathComponent("PacketTunnel.appex")
            if let bundle = Bundle(url: appexURL), let bid = bundle.bundleIdentifier, !bid.isEmpty {
                return bid
            }
        }
        return (Bundle.main.bundleIdentifier ?? "com.songguo.chuhai") + ".tunnel"
    }()
    private let stateURL: URL

    private var nodes: [[String: Any]] = []
    private var rawProxies: [[String: Any]] = []
    private var selected: String = ""
    private var mode: String = "smart"
    private var connected: Bool = false
    private var testing: Bool = false
    private var lastError: String = ""
    private var keepAlive: Bool = true
    private var lastPage: String = "home"
    private var externalSyncedKey: String = ""
    private var history: [[String: Any]] = []
    private var vpnManager: NETunnelProviderManager?

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("SongguoChuhai", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        self.stateURL = dir.appendingPathComponent("state.json")
        loadState()
    }

    // MARK: - Persistence

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        nodes = obj["nodes"] as? [[String: Any]] ?? []
        rawProxies = obj["raw_proxies"] as? [[String: Any]] ?? []
        selected = obj["selected"] as? String ?? ""
        mode = (obj["mode"] as? String) == "global" ? "global" : "smart"
        keepAlive = obj["keep_alive"] as? Bool ?? true
        lastPage = (obj["last_page"] as? String) == "panel" ? "panel" : "home"
        externalSyncedKey = obj["external_synced_key"] as? String ?? ""
        history = obj["history"] as? [[String: Any]] ?? []
    }

    private func saveState() {
        let obj: [String: Any] = [
            "nodes": nodes,
            "raw_proxies": rawProxies,
            "selected": selected,
            "mode": mode,
            "keep_alive": keepAlive,
            "last_page": lastPage,
            "external_synced_key": externalSyncedKey,
            "history": history
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: - Bridge

    func handle(method: String, args: [Any]) async -> [String: Any] {
        switch method {
        case "bootstrap", "get_state":
            await refreshVPNStatus()
            return stateJson(ok: true)
        case "parse_all":
            let text = args.count > 0 ? (args[0] as? String ?? "") : ""
            let dataUrl = args.count > 1 ? (args[1] as? String ?? "") : ""
            let filename = args.count > 2 ? (args[2] as? String ?? "") : ""
            return await parseAll(text: text, dataUrl: dataUrl, filename: filename)
        case "select_node":
            let name = args.count > 0 ? (args[0] as? String ?? "") : ""
            if nodes.contains(where: { ($0["name"] as? String) == name }) {
                selected = name
                lastError = ""
                saveState()
                return stateJson(ok: true)
            }
            return stateJson(ok: false, error: "节点不存在")
        case "set_mode":
            let m = args.count > 0 ? (args[0] as? String ?? "smart") : "smart"
            mode = (m == "global") ? "global" : "smart"
            saveState()
            return stateJson(ok: true)
        case "refresh_latency":
            return await refreshLatency()
        case "connect":
            return await connectCurrent()
        case "disconnect", "back_home":
            stopVPN()
            return stateJson(ok: true)
        case "traffic":
            return ["ok": true, "download": 0, "upload": 0]
        case "set_page":
            let page = args.count > 0 ? (args[0] as? String ?? "home") : "home"
            let normalized = page == "panel" ? "panel" : "home"
            if lastPage != normalized {
                lastPage = normalized
                saveState()
            }
            return ["ok": true, "page": normalized]
        case "set_keep_alive":
            keepAlive = args.count > 0 ? (args[0] as? Bool ?? true) : true
            saveState()
            if let m = vpnManager {
                m.isOnDemandEnabled = keepAlive
                if keepAlive {
                    let rule = NEOnDemandRuleConnect()
                    rule.interfaceTypeMatch = .any
                    m.onDemandRules = [rule]
                } else {
                    m.onDemandRules = []
                }
                try? await saveManager(m)
            }
            return stateJson(ok: true)
        case "read_clipboard":
            return ["ok": true, "text": UIPasteboard.general.string ?? ""]
        case "scan_qr":
            return ["ok": false, "error": "iOS 版请使用图片识别或粘贴链接"]
        case "get_history":
            return ["ok": true, "history": publicHistory()]
        case "connect_history":
            let id = args.count > 0 ? (args[0] as? String ?? "") : ""
            return await connectHistory(id: id)
        case "delete_history":
            let id = args.count > 0 ? (args[0] as? String ?? "") : ""
            history.removeAll { ($0["id"] as? String) == id }
            saveState()
            return ["ok": true, "history": publicHistory()]
        case "clear_history":
            history.removeAll()
            saveState()
            return ["ok": true, "history": publicHistory()]
        case "open_external":
            let name = args.count > 0 ? (args[0] as? String ?? "") : selected
            let target = name.isEmpty ? selected : name
            return await externalConnectResult(proxies: rawProxies, selectedName: target)
        default:
            return stateJson(ok: false, error: "未知接口")
        }
    }

    // MARK: - State

    private func nodePublic(_ n: [String: Any]) -> [String: Any] {
        [
            "name": n["name"] as? String ?? "",
            "type": n["type"] as? String ?? "",
            "server": n["server"] as? String ?? "",
            "port": n["port"] as? Int ?? 0,
            "latency": n["latency"] as? Int ?? 0,
            "country_code": n["country_code"] as? String ?? "",
            "country_name": n["country_name"] as? String ?? "海外地区",
            "network_type": n["network_type"] as? String ?? "加密节点"
        ]
    }

    private func selectedInfo() -> [String: Any] {
        guard let n = nodes.first(where: { ($0["name"] as? String) == selected }) else { return [:] }
        var o = nodePublic(n)
        o["total"] = nodes.count
        return o
    }

    private func stateJson(ok: Bool, error: String? = nil) -> [String: Any] {
        var res: [String: Any] = [
            "ok": ok,
            "nodes": nodes.map { nodePublic($0) },
            "selected": selected,
            "selected_info": selectedInfo(),
            "mode": mode,
            "connected": connected,
            "core_running": connected,
            "testing": testing,
            "last_error": lastError,
            "keep_alive": keepAlive,
            "last_page": lastPage,
            "external_mode": !hasPacketTunnelEntitlement(),
            "total": nodes.count,
            "reachable": nodes.filter { ($0["latency"] as? Int ?? 0) > 0 }.count
        ]
        if let error { res["error"] = error }
        return res
    }

    private func publicHistory() -> [[String: Any]] {
        history.map { h in
            h.filter { !$0.key.hasPrefix("_") }
        }
    }

    // MARK: - Parse & latency

    private func parseAll(text: String, dataUrl: String, filename: String) async -> [String: Any] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !dataUrl.isEmpty else {
            return stateJson(ok: false, error: "请粘贴节点链接或选择二维码图片")
        }
        if connected { stopVPN() }
        lastError = ""
        do {
            let proxies = try await CloudApi.parse(text: text, dataUrl: dataUrl, filename: filename)
            guard !proxies.isEmpty else { return stateJson(ok: false, error: "没有解析到可用节点") }
            var cleaned = dedupeProxies(proxies)
            cleaned = await measureAllLatency(cleaned)
            rawProxies = cleaned
            nodes = cleaned.map { metaNode($0) }
            if let best = nodes.min(by: { ($0["latency"] as? Int ?? 99999) < ($1["latency"] as? Int ?? 99999) }),
               (best["latency"] as? Int ?? 0) > 0 {
                selected = best["name"] as? String ?? ""
            } else {
                selected = nodes.first?["name"] as? String ?? ""
            }
            lastPage = "panel"
            externalSyncedKey = ""
            saveState()
            return stateJson(ok: true)
        } catch {
            lastError = error.localizedDescription
            return stateJson(ok: false, error: error.localizedDescription)
        }
    }

    private func refreshLatency() async -> [String: Any] {
        guard !nodes.isEmpty else { return stateJson(ok: false, error: "还没有节点") }
        testing = true
        defer { testing = false }
        var updated = rawProxies
        await withTaskGroup(of: (Int, Int).self) { group in
            for (i, n) in updated.enumerated() {
                let host = n["server"] as? String ?? ""
                let port = n["port"] as? Int ?? 0
                group.addTask { (i, await tcpLatency(host: host, port: port)) }
            }
            for await (i, latency) in group {
                if i < updated.count { updated[i]["latency"] = latency }
            }
        }
        rawProxies = updated
        nodes = updated.map { metaNode($0) }
        saveState()
        return stateJson(ok: true)
    }

    private func measureAllLatency(_ proxies: [[String: Any]]) async -> [[String: Any]] {
        var out = proxies
        await withTaskGroup(of: (Int, Int).self) { group in
            for (i, n) in out.enumerated() {
                let host = n["server"] as? String ?? ""
                let port = n["port"] as? Int ?? 0
                group.addTask { (i, await tcpLatency(host: host, port: port)) }
            }
            for await (i, latency) in group {
                if i < out.count { out[i]["latency"] = latency }
            }
        }
        return out
    }

    private func stripMeta(_ p: [String: Any]) -> [String: Any] {
        p.filter { $0.key != "latency" && $0.key != "country_code" && $0.key != "country_name" && $0.key != "network_type" }
    }

    private func metaNode(_ n: [String: Any]) -> [String: Any] {
        [
            "name": n["name"] as? String ?? "节点",
            "type": (n["type"] as? String ?? "").lowercased(),
            "server": n["server"] as? String ?? "",
            "port": n["port"] as? Int ?? 0,
            "latency": n["latency"] as? Int ?? 0,
            "country_code": n["country_code"] as? String ?? "",
            "country_name": n["country_name"] as? String ?? "海外地区",
            "network_type": n["network_type"] as? String ?? "加密节点"
        ]
    }

    private func dedupeProxies(_ input: [[String: Any]]) -> [[String: Any]] {
        var used: [String: Int] = [:]
        var out: [[String: Any]] = []
        for (idx, raw) in input.enumerated() {
            guard let server = raw["server"] as? String, !server.isEmpty else { continue }
            guard let port = raw["port"] as? Int ?? (raw["port"] as? NSNumber)?.intValue, port > 0 else { continue }
            let type = (raw["type"] as? String ?? "").lowercased()
            if type.isEmpty { continue }
            var p = raw
            p["type"] = type
            p["port"] = port
            var base = (raw["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty { base = "节点 \(idx + 1)" }
            let count = used[base, default: 0]
            used[base] = count + 1
            p["name"] = count == 0 ? base : "\(base) \(count + 1)"
            let (code, country) = inferCountry(from: base)
            p["country_code"] = code
            p["country_name"] = country
            p["network_type"] = networkLabel(type)
            p["latency"] = raw["latency"] as? Int ?? 0
            out.append(p)
        }
        return out
    }

    private func inferCountry(from name: String) -> (String, String) {
        let map: [(String, String, String)] = [
            ("马来", "MY", "马来西亚"), ("吉隆坡", "MY", "马来西亚"),
            ("香港", "HK", "中国香港"), ("台湾", "TW", "中国台湾"), ("台北", "TW", "中国台湾"),
            ("日本", "JP", "日本"), ("东京", "JP", "日本"), ("大阪", "JP", "日本"),
            ("新加坡", "SG", "新加坡"), ("狮城", "SG", "新加坡"),
            ("美国", "US", "美国"), ("洛杉矶", "US", "美国"), ("圣何塞", "US", "美国"),
            ("韩国", "KR", "韩国"), ("首尔", "KR", "韩国"), ("泰国", "TH", "泰国"),
            ("英国", "GB", "英国"), ("伦敦", "GB", "英国"), ("德国", "DE", "德国"),
            ("越南", "VN", "越南"), ("印度", "IN", "印度"), ("土耳其", "TR", "土耳其"),
            ("阿根廷", "AR", "阿根廷"), ("法国", "FR", "法国"), ("荷兰", "NL", "荷兰")
        ]
        for (k, code, country) in map {
            if name.localizedCaseInsensitiveContains(k) { return (code, country) }
        }
        return ("", "海外地区")
    }

    private func networkLabel(_ type: String) -> String {
        switch type {
        case "vmess": return "VMess"
        case "vless": return "VLESS"
        case "trojan": return "Trojan"
        case "ss", "shadowsocks": return "SS"
        case "hysteria2", "hy2": return "Hysteria2"
        case "tuic": return "TUIC"
        case "wireguard": return "WireGuard"
        default: return "加密节点"
        }
    }

    // MARK: - Connect

    private func hasPacketTunnelEntitlement() -> Bool {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1) else {
            return false
        }
        return text.contains("com.apple.developer.networking.networkextension")
    }

    private func openURL(_ url: URL) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            UIApplication.shared.open(url, options: [:]) { ok in cont.resume(returning: ok) }
        }
    }

    private func scheduleShadowrocketAutoConnect() {
        let app = UIApplication.shared
        let task = app.beginBackgroundTask(withName: "ShadowrocketAutoConnect") { }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            Task { @MainActor in
                if let connect = URL(string: "shadowrocket://connect") {
                    _ = await self.openURL(connect)
                }
                if task != .invalid {
                    UIApplication.shared.endBackgroundTask(task)
                }
            }
        }
    }

    private func externalConnectResult(proxies: [[String: Any]], selectedName: String) async -> [String: Any] {
        guard let raw = proxies.first(where: { ($0["name"] as? String) == selectedName }),
              let link = ProxyShareLink.build(raw),
              let url = URL(string: link) else {
            return stateJson(ok: false, error: "请先在松果云出海选好节点")
        }
        let key = selectedName + "|" + link
        // 已经把这个节点交给 Shadowrocket 过：直接唤起 Shadowrocket 连接当前节点
        if externalSyncedKey == key, let connectURL = URL(string: "shadowrocket://connect") {
            if await openURL(connectURL) {
                recordHistory()
                saveState()
                var res = stateJson(ok: false, error: "已交给 Shadowrocket 连接")
                res["need_external"] = true
                res["external_opened"] = true
                return res
            }
        }
        var opened = await openURL(url)
        if !opened,
           let rocket = URL(string: "shadowrocket://add/\(link.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? link)") {
            opened = await openURL(rocket)
        }
        if opened {
            externalSyncedKey = key
            recordHistory()
            saveState()
            scheduleShadowrocketAutoConnect()
            var res = stateJson(ok: false, error: "节点已导入 Shadowrocket，正在连接")
            res["need_external"] = true
            res["external_opened"] = true
            return res
        }
        return stateJson(ok: false, error: "当前自签证书不支持系统 VPN，请安装 Shadowrocket 后再试")
    }

    private func connectCurrent() async -> [String: Any] {
        guard let raw = rawProxies.first(where: { ($0["name"] as? String) == selected }) else {
            return stateJson(ok: false, error: "请先选择节点")
        }
        if !hasPacketTunnelEntitlement() {
            return await externalConnectResult(proxies: rawProxies, selectedName: selected)
        }
        do {
            let config = try ConfigBuilder.build(proxies: rawProxies, selected: raw, mode: mode)
            try await startVPN(config: config)
            connected = true
            lastError = ""
            recordHistory()
            saveState()
            return stateJson(ok: true)
        } catch {
            connected = false
            lastError = error.localizedDescription
            return stateJson(ok: false, error: "连接失败：" + error.localizedDescription)
        }
    }

    private func connectHistory(id: String) async -> [String: Any] {
        guard let rec = history.first(where: { ($0["id"] as? String) == id }),
              let savedNodes = rec["_nodes"] as? [[String: Any]],
              let savedProxies = rec["_raw"] as? [[String: Any]],
              let savedSelected = rec["_selected"] as? String else {
            return stateJson(ok: false, error: "连接失败：记录不存在")
        }
        guard let raw = savedProxies.first(where: { ($0["name"] as? String) == savedSelected }) else {
            return stateJson(ok: false, error: "连接失败：节点数据缺失")
        }
        nodes = savedNodes
        rawProxies = savedProxies
        selected = savedSelected
        mode = (rec["_mode"] as? String) == "global" ? "global" : "smart"
        if !hasPacketTunnelEntitlement() {
            var res = await externalConnectResult(proxies: savedProxies, selectedName: savedSelected)
            res["history"] = publicHistory()
            return res
        }
        do {
            let config = try ConfigBuilder.build(proxies: savedProxies, selected: raw, mode: mode)
            try await startVPN(config: config)
            connected = true
            lastError = ""
            recordHistory()
            saveState()
            var res = stateJson(ok: true)
            res["history"] = publicHistory()
            return res
        } catch {
            connected = false
            lastError = error.localizedDescription
            saveState()
            var res = stateJson(ok: false, error: "连接失败：" + error.localizedDescription)
            res["history"] = publicHistory()
            return res
        }
    }

    private func recordHistory() {
        guard let si = nodes.first(where: { ($0["name"] as? String) == selected }) else { return }
        let name = si["name"] as? String ?? ""
        let ptype = si["type"] as? String ?? ""
        let server = si["server"] as? String ?? ""
        let port = si["port"] as? Int ?? 0
        let id = "\(ptype)|\(server)|\(port)|\(name)"
        var item: [String: Any] = [
            "id": id,
            "name": name,
            "server": server,
            "port": port,
            "type": ptype,
            "mode": mode,
            "mode_label": mode == "global" ? "全局上网" : "智能上网",
            "node_count": nodes.count,
            "country_code": si["country_code"] as? String ?? "",
            "country_name": si["country_name"] as? String ?? "",
            "updated_at": Int(Date().timeIntervalSince1970 * 1000),
            "selected": selected,
            "_nodes": nodes,
            "_raw": rawProxies,
            "_selected": selected,
            "_mode": mode
        ]
        item["selected"] = selected
        history.removeAll { ($0["id"] as? String) == id }
        history.insert(item, at: 0)
        if history.count > 30 { history = Array(history.prefix(30)) }
    }

    // MARK: - VPN

    private func startVPN(config: String) async throws {
        let manager = try await loadManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = tunnelBundleId
        proto.serverAddress = "松果云出海"
        proto.providerConfiguration = ["AppGroupIdentifier": appGroup]
        manager.protocolConfiguration = proto
        manager.localizedDescription = "松果云出海"
        manager.isEnabled = true
        manager.isOnDemandEnabled = keepAlive
        if keepAlive {
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .any
            manager.onDemandRules = [rule]
        } else {
            manager.onDemandRules = []
        }
        try await saveManager(manager)
        vpnManager = manager
        try await startTunnel(manager: manager, options: ["configContent": config])
    }

    private func loadManager() async throws -> NETunnelProviderManager {
        let managers = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[NETunnelProviderManager], Error>) in
            NETunnelProviderManager.loadAllFromPreferences { list, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: list ?? []) }
            }
        }
        if let existing = managers.first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelBundleId
        }) {
            return existing
        }
        return NETunnelProviderManager()
    }

    private func saveManager(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
    }

    private func startTunnel(manager: NETunnelProviderManager, options: [String: Any]) async throws {
        let nsOptions = options.reduce(into: [String: NSObject]()) { partial, item in
            partial[item.key] = item.value as? NSObject
        }
        try await manager.connection.startVPNTunnel(options: nsOptions)
        try? await Task.sleep(nanoseconds: 500_000_000)
        if manager.connection.status == .disconnected {
            throw NSError(domain: "SongguoChuhai", code: -1, userInfo: [NSLocalizedDescriptionKey: "VPN 未能启动，请检查签名与网络扩展权限"])
        }
    }

    private func stopVPN() {
        connected = false
        if let m = vpnManager {
            m.isOnDemandEnabled = false
            m.onDemandRules = []
            m.saveToPreferences { _ in }
            m.connection.stopVPNTunnel()
        } else {
            NETunnelProviderManager.loadAllFromPreferences { list, _ in
                for m in list ?? [] {
                    if (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == self.tunnelBundleId {
                        m.isOnDemandEnabled = false
                        m.onDemandRules = []
                        m.saveToPreferences { _ in }
                        m.connection.stopVPNTunnel()
                    }
                }
            }
        }
    }

    private func refreshVPNStatus() async {
        let loaded: [NETunnelProviderManager]? = try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<[NETunnelProviderManager], Error>) in
            NETunnelProviderManager.loadAllFromPreferences { list, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: list ?? []) }
            }
        }
        guard let managers = loaded else { return }
        if let m = managers.first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelBundleId
        }) {
            vpnManager = m
            let st = m.connection.status
            connected = (st == .connected || st == .connecting || st == .reasserting)
        } else {
            connected = false
        }
    }
}

// MARK: - TCP latency

func tcpLatency(host: String, port: Int, timeout: Double = 3.5) async -> Int {
    guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return 0 }
    return await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
        let lock = NSLock()
        var done = false
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let start = DispatchTime.now().uptimeNanoseconds
        func finish(_ v: Int) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            connection.cancel()
            cont.resume(returning: v)
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let ms = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                finish(max(1, ms))
            case .failed, .cancelled:
                finish(0)
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .utility))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { finish(0) }
    }
}

// MARK: - Cloud API

enum CloudApiError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

struct CloudApi {
    static let base = "https://songguo.qd.je/chuhai-api"
    static let token = "sgchuhai_free_7f3a9c2e8b1d4f60a5c9e2d7b3f1a6c8"

    static func deviceId() -> String {
        let key = "songguo_device_id"
        if let d = UserDefaults.standard.string(forKey: key), !d.isEmpty { return d }
        let d = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(d, forKey: key)
        return d
    }

    static func parse(text: String, dataUrl: String, filename: String) async throws -> [[String: Any]] {
        var payload: [String: Any] = [:]
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { payload["text"] = t }
        if !dataUrl.isEmpty {
            if let comma = dataUrl.firstIndex(of: ",") {
                payload["image_base64"] = String(dataUrl[dataUrl.index(after: comma)...])
            } else {
                payload["image_base64"] = dataUrl
            }
            if !filename.isEmpty { payload["filename"] = filename }
        }
        guard let url = URL(string: base + "/parse") else {
            throw CloudApiError.message("云端解析地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue(deviceId(), forHTTPHeaderField: "X-Device-Id")
        req.setValue("SongguoCloudChuhai/1.2.6 IOS", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CloudApiError.message("云端解析返回异常（HTTP \(code)）")
        }
        if let ok = obj["ok"] as? Bool, !ok {
            let err = obj["error"] as? [String: Any]
            throw CloudApiError.message(err?["message"] as? String ?? "云端解析失败")
        }
        let dataObj = obj["data"] as? [String: Any]
        if let arr = dataObj?["proxies"] as? [[String: Any]] { return arr }
        if let arr = obj["proxies"] as? [[String: Any]] { return arr }
        if let arr = obj["data"] as? [[String: Any]] { return arr }
        throw CloudApiError.message("云端未返回可用节点")
    }
}

// MARK: - Config builder

enum ConfigBuilder {
    enum BuildError: LocalizedError {
        case unsupported(String)
        var errorDescription: String? {
            switch self { case .unsupported(let t): return "暂不支持该节点类型：\(t)" }
        }
    }

    static func build(proxies: [[String: Any]], selected: [String: Any], mode: String) throws -> String {
        guard let chosen = outbound(from: selected) else {
            throw BuildError.unsupported(selected["type"] as? String ?? "unknown")
        }
        let selectedTag = chosen["tag"] as? String ?? "proxy"
        let outbounds: [[String: Any]] = [chosen, ["type": "direct", "tag": "direct"]]
        let config: [String: Any] = [
            "log": ["level": "warn", "timestamp": true],
            "dns": [
                "servers": [
                    ["tag": "dns-remote", "address": "https://1.1.1.1/dns-query", "detour": selectedTag],
                    ["tag": "dns-local", "address": "223.5.5.5", "detour": "direct"]
                ],
                "final": "dns-remote"
            ],
            "inbounds": [
                [
                    "type": "tun",
                    "tag": "tun-in",
                    "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
                    "auto_route": true,
                    "strict_route": true,
                    "stack": "system"
                ]
            ],
            "outbounds": outbounds,
            "route": [
                "auto_detect_interface": true,
                "final": selectedTag
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        guard let s = String(data: data, encoding: .utf8) else {
            throw BuildError.unsupported("配置生成失败")
        }
        return s
    }

    private static func outbound(from p: [String: Any]) -> [String: Any]? {
        let rawType = (p["type"] as? String ?? "").lowercased()
        let server = p["server"] as? String ?? ""
        let port = p["port"] as? Int ?? (p["port"] as? NSNumber)?.intValue ?? 0
        guard !server.isEmpty, port > 0 else { return nil }
        let tag = "proxy"
        var o: [String: Any] = ["tag": tag, "server": server, "server_port": port]
        switch rawType {
        case "ss", "shadowsocks":
            o["type"] = "shadowsocks"
            o["method"] = p["cipher"] as? String ?? "aes-128-gcm"
            o["password"] = p["password"] as? String ?? ""
        case "vmess":
            o["type"] = "vmess"
            o["uuid"] = p["uuid"] as? String ?? ""
            o["security"] = p["cipher"] as? String ?? "auto"
            if let a = p["alterId"] as? Int { o["alter_id"] = a }
            else if let a = p["alterId"] as? NSNumber { o["alter_id"] = a.intValue }
            if let tls = tlsOptions(p) { o["tls"] = tls }
            if let tr = transport(p) { o["transport"] = tr }
        case "vless":
            o["type"] = "vless"
            o["uuid"] = p["uuid"] as? String ?? ""
            if let flow = p["flow"] as? String, !flow.isEmpty { o["flow"] = flow }
            if let tls = tlsOptions(p, allowReality: true) { o["tls"] = tls }
            if let tr = transport(p) { o["transport"] = tr }
        case "trojan":
            o["type"] = "trojan"
            o["password"] = p["password"] as? String ?? ""
            if let tls = tlsOptions(p) { o["tls"] = tls }
            if let tr = transport(p) { o["transport"] = tr }
        case "hysteria2", "hy2":
            o["type"] = "hysteria2"
            o["password"] = p["password"] as? String ?? p["auth"] as? String ?? ""
            if let tls = tlsOptions(p) { o["tls"] = tls }
        case "tuic":
            o["type"] = "tuic"
            o["uuid"] = p["uuid"] as? String ?? ""
            o["password"] = p["password"] as? String ?? ""
            if let tls = tlsOptions(p) { o["tls"] = tls }
        case "socks", "socks5":
            o["type"] = "socks"
            if let u = p["username"] as? String, !u.isEmpty { o["username"] = u }
            if let pw = p["password"] as? String, !pw.isEmpty { o["password"] = pw }
        case "http":
            o["type"] = "http"
            if let u = p["username"] as? String, !u.isEmpty { o["username"] = u }
            if let pw = p["password"] as? String, !pw.isEmpty { o["password"] = pw }
        default:
            return nil
        }
        return o
    }

    private static func tlsOptions(_ p: [String: Any], allowReality: Bool = false) -> [String: Any]? {
        let tlsOn = p["tls"] as? Bool ?? false
        let sni = p["sni"] as? String ?? p["servername"] as? String ?? ""
        let reality = p["reality-opts"] as? [String: Any]
        if !tlsOn && sni.isEmpty && reality == nil { return nil }
        var tls: [String: Any] = [
            "enabled": true,
            "server_name": sni.isEmpty ? (p["server"] as? String ?? "") : sni,
            "insecure": p["skip-cert-verify"] as? Bool ?? false
        ]
        if let alpn = p["alpn"] as? [String], !alpn.isEmpty { tls["alpn"] = alpn }
        if let fp = p["client-fingerprint"] as? String, !fp.isEmpty {
            tls["utls"] = ["enabled": true, "fingerprint": fp]
        }
        if allowReality, let r = reality,
           let pb = r["public-key"] as? String, let sid = r["short-id"] as? String {
            tls["reality"] = ["enabled": true, "public_key": pb, "short_id": sid]
            if tls["utls"] == nil {
                let fp = p["client-fingerprint"] as? String ?? "chrome"
                tls["utls"] = ["enabled": true, "fingerprint": fp]
            }
        }
        return tls
    }

    private static func transport(_ p: [String: Any]) -> [String: Any]? {
        let network = (p["network"] as? String ?? "").lowercased()
        if network.isEmpty || network == "tcp" { return nil }
        if network == "ws" {
            var t: [String: Any] = ["type": "ws"]
            let opts = p["ws-opts"] as? [String: Any] ?? [:]
            if let path = opts["path"] as? String, !path.isEmpty { t["path"] = path }
            if let headers = opts["headers"] as? [String: String] {
                t["headers"] = headers
            } else if let host = opts["headers"] as? [String: Any], let h = host["Host"] as? String {
                t["headers"] = ["Host": h]
            }
            return t
        }
        if network == "grpc" {
            let opts = p["grpc-opts"] as? [String: Any] ?? [:]
            return ["type": "grpc", "service_name": opts["grpc-service-name"] as? String ?? ""]
        }
        if network == "http" || network == "h2" {
            let opts = p["h2-opts"] as? [String: Any] ?? p["http-opts"] as? [String: Any] ?? [:]
            var t: [String: Any] = ["type": "http"]
            if let path = opts["path"] as? String { t["path"] = path }
            if let host = opts["host"] as? [String] { t["host"] = host }
            return t
        }
        return nil
    }
}
// MARK: - Share link builder (handoff to Shadowrocket)

enum ProxyShareLink {
    private static func enc(_ s: String) -> String {
        var cs = CharacterSet.urlQueryAllowed
        cs.remove(charactersIn: "&=+?#;/")
        return s.addingPercentEncoding(withAllowedCharacters: cs) ?? s
    }

    private static func str(_ p: [String: Any], _ keys: String...) -> String {
        for k in keys {
            if let v = p[k] as? String, !v.isEmpty { return v }
        }
        return ""
    }

    private static func int(_ p: [String: Any], _ keys: String...) -> Int {
        for k in keys {
            if let v = p[k] as? Int { return v }
            if let v = p[k] as? NSNumber { return v.intValue }
            if let s = p[k] as? String, let v = Int(s) { return v }
        }
        return 0
    }

    private static func bool(_ p: [String: Any], _ key: String) -> Bool {
        if let v = p[key] as? Bool { return v }
        if let n = p[key] as? NSNumber { return n.boolValue }
        return false
    }

    static func build(_ p: [String: Any]) -> String? {
        let type = str(p, "type").lowercased()
        let server = str(p, "server")
        let port = int(p, "port")
        guard !server.isEmpty, port > 0 else { return nil }
        let name = enc(str(p, "name"))
        let sni = str(p, "sni", "servername")
        let network = str(p, "network").lowercased()
        let insecure = bool(p, "skip-cert-verify")
        let wsOpts = p["ws-opts"] as? [String: Any] ?? [:]
        let wsHeaders = wsOpts["headers"] as? [String: Any] ?? [:]
        let host = (wsHeaders["Host"] as? String) ?? (p["host"] as? String) ?? ""
        let path = (wsOpts["path"] as? String) ?? ""
        let grpcOpts = p["grpc-opts"] as? [String: Any] ?? [:]
        let serviceName = grpcOpts["grpc-service-name"] as? String ?? ""
        let fp = str(p, "client-fingerprint")

        switch type {
        case "vmess":
            let net = network.isEmpty ? "tcp" : network
            var obj: [String: Any] = [
                "v": "2", "ps": str(p, "name"), "add": server, "port": String(port),
                "id": str(p, "uuid"), "aid": String(int(p, "alterId", "alterid")),
                "scy": str(p, "cipher").isEmpty ? "auto" : str(p, "cipher"),
                "net": net, "type": "none",
                "host": host, "path": net == "grpc" ? serviceName : path,
                "tls": bool(p, "tls") ? "tls" : "",
                "sni": sni, "alpn": "", "fp": fp
            ]
            if net == "grpc" { obj["type"] = "gun" }
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
            return "vmess://" + data.base64EncodedString()
        case "vless":
            var q = ["encryption": "none", "security": bool(p, "tls") ? "tls" : "none"]
            if !sni.isEmpty { q["sni"] = sni }
            if !fp.isEmpty { q["fp"] = fp }
            if insecure { q["allowInsecure"] = "1" }
            if network == "ws" { q["type"] = "ws"; if !path.isEmpty { q["path"] = path }; if !host.isEmpty { q["host"] = host } }
            if network == "grpc" { q["type"] = "grpc"; q["serviceName"] = serviceName }
            if let flow = p["flow"] as? String, !flow.isEmpty { q["flow"] = flow }
            if let reality = p["reality-opts"] as? [String: Any] {
                q["security"] = "reality"
                if let pbk = reality["public-key"] as? String { q["pbk"] = pbk }
                if let sid = reality["short-id"] as? String { q["sid"] = sid }
            }
            let query = q.map { "\($0.key)=\(enc($0.value))" }.joined(separator: "&")
            return "vless://\(enc(str(p, "uuid")))@\(server):\(port)?\(query)#\(name)"
        case "trojan":
            var q = ["security": "tls"]
            if !sni.isEmpty { q["sni"] = sni }
            if insecure { q["allowInsecure"] = "1" }
            if !fp.isEmpty { q["fp"] = fp }
            if network == "ws" { q["type"] = "ws"; if !path.isEmpty { q["path"] = path }; if !host.isEmpty { q["host"] = host } }
            if network == "grpc" { q["type"] = "grpc"; q["serviceName"] = serviceName }
            let query = q.map { "\($0.key)=\(enc($0.value))" }.joined(separator: "&")
            return "trojan://\(enc(str(p, "password")))@\(server):\(port)?\(query)#\(name)"
        case "ss", "shadowsocks":
            let raw = str(p, "cipher", "method") + ":" + str(p, "password")
            let userinfo = Data(raw.utf8).base64EncodedString()
            return "ss://\(userinfo)@\(server):\(port)#\(name)"
        case "hysteria2", "hy2":
            var q: [String: String] = [:]
            if !sni.isEmpty { q["sni"] = sni }
            if insecure { q["insecure"] = "1" }
            let query = q.isEmpty ? "" : "?" + q.map { "\($0.key)=\(enc($0.value))" }.joined(separator: "&")
            return "hysteria2://\(enc(str(p, "password", "auth")))@\(server):\(port)\(query)#\(name)"
        case "tuic":
            var q: [String: String] = [:]
            if !sni.isEmpty { q["sni"] = sni }
            if insecure { q["allow_insecure"] = "1" }
            if let alpn = p["alpn"] as? [String], !alpn.isEmpty { q["alpn"] = alpn.joined(separator: ",") }
            let query = q.isEmpty ? "" : "?" + q.map { "\($0.key)=\(enc($0.value))" }.joined(separator: "&")
            return "tuic://\(enc(str(p, "uuid"))):\(enc(str(p, "password")))@\(server):\(port)\(query)#\(name)"
        default:
            return nil
        }
    }
}
