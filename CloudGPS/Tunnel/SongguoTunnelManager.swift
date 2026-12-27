import Foundation
import NetworkExtension

/// 管理松果 App 内嵌的 Packet Tunnel 扩展，把 sing-box 回环与代理能力装进本体。
final class SongguoTunnelManager {
    static let shared = SongguoTunnelManager()

    enum TunnelError: LocalizedError {
        case missingConfig
        case missingProvider
        case startTimeout
        case startFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingConfig:
                return "内置隧道配置缺失，请重新安装松果 App"
            case .missingProvider:
                return "内置隧道扩展未随 App 安装，请用 Sideloadly 重新安装完整 IPA"
            case .startTimeout:
                return "内置隧道启动超时，请确认已允许添加 VPN 配置"
            case .startFailed(let reason):
                return "内置隧道启动失败：\(reason)"
            }
        }
    }

    private var manager: NETunnelProviderManager?

    private init() {}

    /// 从已安装的 .appex 动态取隧道扩展 Bundle ID，兼容 Sideloadly 自动改 Bundle ID。
    private var providerBundleID: String? {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else {
            return nil
        }
        for item in items where item.pathExtension == "appex" {
            if let bundle = Bundle(url: item), let identifier = bundle.bundleIdentifier {
                return identifier
            }
        }
        return nil
    }

    private func configContent() throws -> String {
        guard let url = Bundle.main.url(forResource: "tunnel_config", withExtension: "json"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.isEmpty else {
            throw TunnelError.missingConfig
        }
        return text
    }

    private func loadAll() async throws -> [NETunnelProviderManager] {
        try await withCheckedThrowingContinuation { cont in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: managers ?? [])
                }
            }
        }
    }

    private func save(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            }
        }
    }

    private func isOurs(_ manager: NETunnelProviderManager, providerID: String) -> Bool {
        guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { return false }
        return proto.providerBundleIdentifier == providerID
    }

    /// 确保内置 VPN 隧道处于已连接状态。已连接时不重启，App 划掉后重新打开也能继续用。
    func ensureRunning() async throws {
        guard let providerID = providerBundleID else {
            throw TunnelError.missingProvider
        }
        let content = try configContent()
        let managers = try await loadAll()
        let manager = managers.first(where: { isOurs($0, providerID: providerID) }) ?? NETunnelProviderManager()
        let proto: NETunnelProviderProtocol
        if let existing = manager.protocolConfiguration as? NETunnelProviderProtocol {
            proto = existing
        } else {
            proto = NETunnelProviderProtocol()
            manager.protocolConfiguration = proto
        }
        proto.providerBundleIdentifier = providerID
        proto.serverAddress = "127.0.0.1"
        proto.providerConfiguration = ["configContent": content]
        manager.localizedDescription = "松果网络内置隧道"
        manager.isEnabled = true
        manager.isOnDemandEnabled = false
        try await save(manager)

        let fresh = try await loadAll()
        guard let active = fresh.first(where: { isOurs($0, providerID: providerID) }) else {
            throw TunnelError.missingProvider
        }
        self.manager = active
        guard let session = active.connection as? NETunnelProviderSession else {
            throw TunnelError.missingProvider
        }
        if session.status == .connected {
            return
        }
        if session.status == .disconnected || session.status == .invalid {
            let options: [String: NSObject] = ["configContent": content as NSString]
            do {
                try session.startVPNTunnel(options: options)
            } catch {
                throw TunnelError.startFailed(error.localizedDescription)
            }
        }
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 200_000_000)
            switch session.status {
            case .connected:
                return
            case .disconnected, .invalid:
                let detail = session.status == .invalid ? "VPN 配置无效" : "系统未保持隧道连接"
                throw TunnelError.startFailed(detail)
            default:
                continue
            }
        }
        throw TunnelError.startTimeout
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }
}