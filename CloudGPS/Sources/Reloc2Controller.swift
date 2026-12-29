import Foundation
import UIKit

/// 松果网络苹果版 · 定位下发通道（Reloc2 定位网关）
/// App 是唯一入口：选点后把坐标写到云端定位网关，Windows 桌面端通过 USB
/// 的 DVT 定位通道把目标位置落到 iPhone。手机保持正常联网、可锁屏，不改网络。
@MainActor
final class Reloc2Controller {
    static let shared = Reloc2Controller()

    private let host = "107.149.103.58"
    private let token = "j1SiNsk2U869PHZvCoAexBWb"

    private var apiBase: String { "http://\(host)/s/\(token)/reloc-settings/save" }

    private init() {}

    // MARK: - 坐标下发 / 恢复

    /// 把目标坐标保存到云端定位网关。桌面端定位桥会读取并落到 USB 连接的 iPhone。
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
        if let e = json["error"] as? String, !e.isEmpty {
            throw Reloc2Error(e)
        }
        if let ok = json["success"] as? Bool, ok == false {
            throw Reloc2Error("服务端保存坐标失败")
        }
    }

    /// 恢复真实定位：清掉云端保存的目标坐标，桌面端定位桥会恢复 iPhone 真定位。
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

    /// 查询云端当前保存的坐标；没有保存时返回 nil。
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

    // MARK: - 自检

    func diagnose() async -> String {
        var lines: [String] = []
        do {
            if let p = try await query() {
                lines.append(String(format: "✅ 云端已保存目标：%.5f, %.5f", p.lat, p.lon))
            } else {
                lines.append("ℹ️ 云端还没有目标坐标：选好地点后点「改到此处」")
            }
        } catch {
            lines.append("❌ 定位网关连接失败：\(error.localizedDescription)")
        }
        lines.append("✅ 点「改到此处」会把坐标发给电脑端；电脑端通过 USB 自动落位，无需小火箭")
        lines.append("ℹ️ 改点时请保持 iPhone 通过 USB 连着运行松果网络苹果版的电脑")
        return lines.joined(separator: "\n")
    }

    // MARK: - HTTP

    private func getJSON(_ url: URL) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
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