import Foundation
import UIKit

/// 松果网络苹果版 · 小火箭定位通道（Reloc2 / CVE-2026-114015）
/// App 作为唯一入口：选点后把坐标下发到 VPS 定位网关，再自动把 Shadowrocket
/// 切到「配置」分流并确保连接开启。客户不需要手动填节点、规则或扫二维码。
@MainActor
final class Reloc2Controller {
    static let shared = Reloc2Controller()

    private let host = "107.149.103.58"
    private let token = "j1SiNsk2U869PHZvCoAexBWb"
    private let nodeName = "SONGGUO-RELOC"

    private var apiBase: String { "http://\(host)/s/\(token)/reloc-settings/save" }
    private var confURL: String { "http://\(host)/m/\(token)/songguo-reloc.conf" }
    private var moduleURL: String { "http://\(host)/m/\(token)/songguo-reloc.module" }

    private init() {}

    // MARK: - 坐标下发 / 清除

    /// 把目标坐标保存到 VPS 定位网关。成功返回后，小火箭分流通道即可读到新坐标。
    func save(lat: Double, lon: Double) async throws {
        var comps = URLComponents(string: apiBase)!
        comps.queryItems = [
            URLQueryItem(name: "lon", value: String(format: "%.6f", lon)),
            URLQueryItem(name: "lat", value: String(format: "%.6f", lat)),
            URLQueryItem(name: "acc", value: "25"),
            URLQueryItem(name: "randomRadius", value: "0"),
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000)))
        ]
        guard let url = comps.url else { throw Reloc2Error("坐标参数不合法") }
        let json = try await getJSON(url)
        if let ok = json["success"] as? Bool, ok == false {
            throw Reloc2Error((json["error"] as? String) ?? "服务端保存坐标失败")
        }
        if let e = json["error"] as? String, !e.isEmpty {
            throw Reloc2Error(e)
        }
    }

    /// 恢复真实定位：清掉 VPS 网关保存的坐标，Apple 定位请求回到真实位置。
    func clear() async throws {
        var comps = URLComponents(string: apiBase)!
        comps.queryItems = [
            URLQueryItem(name: "action", value: "clear"),
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000)))
        ]
        guard let url = comps.url else { throw Reloc2Error("参数不合法") }
        let json = try await getJSON(url)
        if let ok = json["success"] as? Bool, ok == false {
            throw Reloc2Error((json["error"] as? String) ?? "服务端清除坐标失败")
        }
    }

    /// 查询服务端当前保存的坐标。
    func query() async throws -> (lat: Double, lon: Double)? {
        var comps = URLComponents(string: apiBase)!
        comps.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970 * 1000)))
        ]
        guard let url = comps.url else { return nil }
        let json = try await getJSON(url)
        guard (json["success"] as? Bool) == true,
              let lat = json["latitude"] as? Double,
              let lon = json["longitude"] as? Double else { return nil }
        return (lat, lon)
    }

    // MARK: - 自动拉起 Shadowrocket

    /// 把 Shadowrocket 切到「配置」分流模式并保持 VPN 连接。
    /// 使用后台任务留出切换时间：App 跳走后的 ~2 秒内仍可继续发下一条深链。
    func activateShadowrocket() {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = UIApplication.shared.beginBackgroundTask(withName: "reloc2-activate") {
            UIApplication.shared.endBackgroundTask(taskId)
        }
        Task { @MainActor in
            self.open("shadowrocket://route/config?autoclose=true")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.open("shadowrocket://connect?autoclose=true")
            try? await Task.sleep(nanoseconds: 500_000_000)
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }

    /// 首次使用/修复：一键把节点配置、分流模块、路由模式全部导入 Shadowrocket。
    func installSetup() {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = UIApplication.shared.beginBackgroundTask(withName: "reloc2-setup") {
            UIApplication.shared.endBackgroundTask(taskId)
        }
        Task { @MainActor in
            self.open("shadowrocket://config/add/\(self.confURL)")
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            self.open("shadowrocket://install?module=\(self.moduleURL)")
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            self.open("shadowrocket://route/config")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.open("shadowrocket://connect")
            try? await Task.sleep(nanoseconds: 500_000_000)
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }

    private func open(_ raw: String) {
        guard let url = URL(string: raw) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    // MARK: - 自检

    func diagnose() async -> String {
        var lines: [String] = []
        if let u = URL(string: "shadowrocket://"), UIApplication.shared.canOpenURL(u) {
            lines.append("✅ 已安装 Shadowrocket（小火箭）")
        } else {
            lines.append("❌ 未检测到 Shadowrocket：请先安装小火箭")
        }
        do {
            if let p = try await query() {
                lines.append(String(format: "✅ 服务端已保存目标：%.5f, %.5f", p.lat, p.lon))
            } else {
                lines.append("❌ 服务端还没有目标坐标：选点后点「改到此处」")
            }
        } catch {
            lines.append("❌ 定位网关查询失败：\(error.localizedDescription)")
        }
        lines.append("✅ App 点「改到此处」会自动把小火箭切到「配置」分流并连接")
        return lines.joined(separator: "\n")
    }

    // MARK: - HTTP

    private func getJSON(_ url: URL) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw Reloc2Error("定位网关返回 HTTP \(code)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Reloc2Error("定位网关返回内容异常")
        }
        return obj
    }
}

struct Reloc2Error: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}